#!/usr/bin/env python3
"""Sampled-request matrix for a DSpark pair: does the first token survive?

The scheduler publishes a first-token preview before the first decode step
and fails the request ("first-token preview disagrees with decoding", HTTP
500) when the decoded first token differs. On one machine both are the
device's keyed draw. On a pair the first DSpark cycle draws its anchor with
the host sampler, so a plain-softmax request (temperature above 0, top_p 1,
the DeepSeek model's default) gets two different samples. This matrix runs
routes x sampling settings x prompts x seeds and counts the failures per cell.

Cells (each on /v1/chat/completions and /v1/messages):
  default              no sampling fields: the model's default, temperature 1
  temperature-0.7      still plain softmax sampling
  top-p-0.95           sampled, but not plain softmax: both draws host-side
  temperature-0        greedy
  default-reasoning-off / default-thinking-off   sampled, thinking disabled
  default-stream       chat, streamed, default sampling (informational)
  default-repeat       chat, the first two prompts at seed 1 again; with
                       --expect patched the text must repeat exactly

Usage: ds41-sample-matrix.py --port 15005 --out FILE.jsonl
                             [--expect unpatched|patched|report] [--seeds 1,2,3]
  DS41_MODEL   served model name (default DeepSeek-V4.1-Flash-1214)

Exit status: 0 when --expect patched sees no failure, when --expect unpatched
sees the predicted pattern, or with --expect report (always); else 1.
"""
import argparse
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.request

MODEL = os.environ.get("DS41_MODEL", "DeepSeek-V4.1-Flash-1214")
PREVIEW_ERROR = "first-token preview disagrees with decoding"

PROMPTS = [
    ("pong", "Reply with the single word: pong"),
    ("sea", "Describe the sea in one sentence."),
    ("color", "Name a color and say in a few words why you chose it."),
    ("math", "What is 12 times 11? Think briefly, then answer."),
]

# id -> extra request fields
VARIANTS = {
    "default": {},
    "temperature-0.7": {"temperature": 0.7},
    "top-p-0.95": {"top_p": 0.95},
    "temperature-0": {"temperature": 0},
    "default-reasoning-off": {"reasoning_effort": "none"},
    "default-thinking-off": {"thinking": {"type": "disabled"}},
}

# Cells predicted to fail (sampled, plain softmax) and to pass.
PREDICTED_FAIL = {"default", "temperature-0.7"}
# Whether a failure counts for a cell (the reasoning/thinking-off cells count
# on their own route only, and the stream cell is informational).
COUNTS = {
    "chat": PREDICTED_FAIL | {"default-reasoning-off"},
    "messages": PREDICTED_FAIL | {"default-thinking-off"},
}


def user(text):
    return {"role": "user", "content": text}


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def post(port, path, body, timeout):
    """One JSON exchange: (status, parsed body or error text, ms)."""
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}{path}", data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json"})
    started = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.load(resp), (time.time() - started) * 1000
    except urllib.error.HTTPError as error:
        try:
            detail = error.read().decode(errors="replace")[:500]
        except Exception:  # noqa: BLE001
            detail = ""
        return error.code, {"error": detail}, (time.time() - started) * 1000
    except Exception as error:  # noqa: BLE001
        return 0, {"error": f"{type(error).__name__}: {error}"}, \
            (time.time() - started) * 1000


def post_stream(port, body, timeout):
    """A streamed chat exchange read to its end: (status, summary)."""
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/chat/completions",
        data=json.dumps(dict(body, stream=True)).encode(),
        headers={"Content-Type": "application/json"})
    started = time.time()
    summary = {"chunks": 0, "content": "", "reasoning": "", "error": None,
               "done": False, "finish_reason": None, "http_error": None}
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            for raw in resp:
                line = raw.decode(errors="replace").strip()
                if not line.startswith("data:"):
                    continue
                data = line[5:].strip()
                if data == "[DONE]":
                    summary["done"] = True
                    break
                try:
                    event = json.loads(data)
                except ValueError:
                    continue
                if isinstance(event, dict) and event.get("error"):
                    summary["error"] = event["error"]
                    continue
                choices = (event.get("choices") or []) if isinstance(event, dict) else []
                if choices:
                    delta = choices[0].get("delta") or {}
                    summary["content"] += delta.get("content") or ""
                    summary["reasoning"] += delta.get("reasoning_content") or \
                        delta.get("reasoning") or ""
                    summary["finish_reason"] = choices[0].get("finish_reason") or \
                        summary["finish_reason"]
                summary["chunks"] += 1
            return resp.status, summary, (time.time() - started) * 1000
    except urllib.error.HTTPError as error:
        try:
            summary["http_error"] = error.read().decode(errors="replace")[:500]
        except Exception:  # noqa: BLE001
            summary["http_error"] = ""
        return error.code, summary, (time.time() - started) * 1000
    except Exception as error:  # noqa: BLE001
        summary["http_error"] = f"{type(error).__name__}: {error}"
        return 0, summary, (time.time() - started) * 1000


def texts(route, response):
    """(answer, reasoning) of a non-streamed reply."""
    try:
        if route == "chat":
            message = response["choices"][0]["message"]
            content = message.get("content")
            if isinstance(content, list):
                content = "".join(p.get("text", "") for p in content if isinstance(p, dict))
            return content or "", message.get("reasoning_content") or message.get("reasoning") or ""
        blocks = response["content"]
        return ("".join(b.get("text") or "" for b in blocks if b.get("type") == "text"),
                "".join(b.get("text") or "" for b in blocks if b.get("type") == "thinking"))
    except (KeyError, IndexError, TypeError, AttributeError):
        return "", ""


def error_text(response):
    error = response.get("error")
    if isinstance(error, dict):
        return str(error.get("message") or error)
    return str(error or "")


def classify(status, detail):
    if status == 200 and not detail:
        return "ok"
    if status == 500 and PREVIEW_ERROR in detail:
        return "preview-mismatch"
    return "other-error"


class Out:
    def __init__(self, path):
        self.path = path

    def __call__(self, row):
        with open(self.path, "a") as file:
            file.write(json.dumps(row, sort_keys=True) + "\n")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, default=15005)
    parser.add_argument("--out", required=True)
    parser.add_argument("--expect", choices=("report", "unpatched", "patched"),
                        default="report")
    parser.add_argument("--seeds", default="1,2,3")
    parser.add_argument("--max-tokens", type=int, default=48)
    parser.add_argument("--timeout", type=int, default=180)
    args = parser.parse_args()
    seeds = [int(s) for s in args.seeds.split(",") if s.strip()]
    out = Out(args.out)
    cells = {}      # (route, variant) -> {verdict: count}
    rows_by_key = {}
    failed_warmups = 0
    started = time.time()

    def run(route, variant, prompt_id, seed, stream=False, label=None):
        prompt = dict(PROMPTS)[prompt_id]
        body = {"model": MODEL, "messages": [user(prompt)],
                "max_tokens": args.max_tokens, "seed": seed, **VARIANTS[variant]}
        path = "/v1/chat/completions" if route == "chat" else "/v1/messages"
        if stream:
            status, answer, ms = post_stream(args.port, body, args.timeout)
            # A failed stream answers 200 and then carries the error object.
            raw = answer["error"] or answer["http_error"]
            detail = error_text({"error": raw}) if raw else None
            content, reasoning = answer["content"], answer["reasoning"]
            finish = answer["finish_reason"]
        else:
            status, response, ms = post(args.port, path, body, args.timeout)
            detail = error_text(response) if status != 200 else None
            content, reasoning = texts(route, response) if status == 200 else ("", "")
            finish = None
            if status == 200 and route == "chat":
                try:
                    finish = response["choices"][0].get("finish_reason")
                except (KeyError, IndexError, TypeError):
                    finish = None
        verdict = classify(status, detail)
        row = {"route": route, "variant": label or variant, "stream": stream,
               "prompt": prompt_id, "seed": seed, "status": status, "ms": round(ms),
               "verdict": verdict, "finish_reason": finish,
               "error": (detail or "")[:200] or None,
               "content_sha256": sha(content), "reasoning_sha256": sha(reasoning),
               "content_head": content.strip()[:80], "reasoning_head": reasoning[:80],
               "ts": time.strftime("%FT%T%z")}
        out(row)
        key = (route, label or variant)
        if label is None:
            cells.setdefault(key, {}).setdefault(verdict, 0)
            cells[key][verdict] += 1
            rows_by_key[(route, variant, prompt_id, seed)] = row
        if verdict != "ok":
            print(f"    FAIL {route:8s} {label or variant:22s} {prompt_id:5s} seed={seed} "
                  f"{verdict} status={status} {str(detail)[:90]}", flush=True)
        return row

    # Warm the routes with a seed on the body, so a rejected field shows as
    # its own error rather than as a defect.
    for route in ("chat", "messages"):
        if run(route, "temperature-0", "math", seeds[0], label="warmup")["verdict"] != "ok":
            failed_warmups += 1

    for route in ("chat", "messages"):
        for variant in ("default", "temperature-0.7", "top-p-0.95", "temperature-0"):
            used = seeds[:1] if variant == "temperature-0" else seeds
            for prompt_id, _ in PROMPTS:
                for seed in used:
                    run(route, variant, prompt_id, seed)
        off = "default-reasoning-off" if route == "chat" else "default-thinking-off"
        for prompt_id in ("sea", "color"):
            for seed in seeds[:2]:
                run(route, off, prompt_id, seed)
    for prompt_id in ("sea", "color"):
        run("chat", "default", prompt_id, seeds[0], stream=True, label="default-stream")

    repeated = []
    for prompt_id in ("pong", "sea"):
        again = run("chat", "default", prompt_id, seeds[0], label="default-repeat")
        first = rows_by_key[("chat", "default", prompt_id, seeds[0])]
        same = (again["verdict"] == "ok" and first["verdict"] == "ok"
                and again["content_sha256"] == first["content_sha256"]
                and again["reasoning_sha256"] == first["reasoning_sha256"])
        repeated.append(same)
        print(f"    repeat chat default {prompt_id} seed={seeds[0]}: "
              f"{'same text' if same else 'DIFFERENT or failed'}")

    print(f"matrix on port {args.port} for {MODEL}, {round(time.time() - started)} s:")
    print("  route     variant                  ok  preview-mismatch  other-error")
    for (route, variant), counts in cells.items():
        print(f"  {route:8s}  {variant:24s} {counts.get('ok', 0):>3}  "
              f"{counts.get('preview-mismatch', 0):>16}  {counts.get('other-error', 0):>12}")
    summary = {"summary": True, "model": MODEL, "port": args.port, "seeds": seeds,
               "max_tokens": args.max_tokens, "expect": args.expect,
               "cells": {f"{r}/{v}": c for (r, v), c in cells.items()},
               "repeat_same": repeated, "seconds": round(time.time() - started)}
    out(summary)

    def total(route, variants, verdict):
        return sum(cells.get((route, v), {}).get(verdict, 0)
                   for v in variants)

    predicted_fail = PREDICTED_FAIL
    predicted_pass = {"top-p-0.95", "temperature-0"}
    off_fail = {"chat": "default-reasoning-off", "messages": "default-thinking-off"}
    if args.expect == "patched":
        bad = sum(c.get("preview-mismatch", 0) + c.get("other-error", 0)
                  for c in cells.values()) + failed_warmups
        ok = bad == 0 and all(repeated)
        print(f"matrix patched: {'PASS' if ok else 'FAIL'} "
              f"({bad} failed requests, seeded text {'repeats' if all(repeated) else 'does not repeat'})")
        return 0 if ok else 1
    if args.expect == "unpatched":
        fail_seen = all(total(r, predicted_fail, "preview-mismatch") > 0 for r in COUNTS)
        off_seen = all(cells.get((r, off_fail[r]), {}).get("preview-mismatch", 0) > 0
                       for r in off_fail)
        clean = all(total(r, predicted_pass, "preview-mismatch") == 0 and
                    total(r, predicted_pass, "other-error") == 0 for r in COUNTS)
        ok = fail_seen and off_seen and clean
        print(f"matrix unpatched: prediction {'CONFIRMED' if ok else 'NOT confirmed'} "
              f"(sampled plain-softmax cells fail with and without thinking; "
              f"top-p and greedy cells pass)")
        return 0 if ok else 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
