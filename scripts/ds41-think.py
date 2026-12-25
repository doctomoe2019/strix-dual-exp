#!/usr/bin/env python3
"""Thinking-on and streaming checks for a candidate server.

The smoke suite and the battery turn thinking off. A thinking model's default
is thinking on, and a multi-token first step publishes a previewed first token
that the scheduler later compares with the decoded one. These checks exercise
that path. Each prints PASS or FAIL with its evidence; every exchange is kept
as a JSONL row under --out.

  chat-on       chat completions, thinking on, greedy
  chat-on-t1    the same at the model's recommended sampling (temperature 1)
  chat-stream   chat completions, thinking on, streamed
  chat-low      chat completions, reasoning_effort low
  messages-on   /v1/messages, thinking on
  messages-off  /v1/messages, thinking disabled

Usage: ds41-think.py --port 15005 --out FILE.jsonl
  DS41_MODEL   served model name (default DeepSeek-V4.1-Flash-1214)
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

QUESTIONS = [
    ("bat-and-ball",
     "A bat and a ball cost $1.10 in total. The bat costs $1.00 more than "
     "the ball. How much does the ball cost? Reply with only the amount in "
     "dollars.", "0.05"),
    ("arrow", "Which word does not belong: root, trunk, branch, leaf, bark, "
              "grass? Reply with only that word.", "grass"),
]


def user(text):
    return {"role": "user", "content": text}


class Out:
    def __init__(self, path):
        self.path = path

    def __call__(self, row):
        with open(self.path, "a") as file:
            file.write(json.dumps(row, sort_keys=True) + "\n")


def chat(question, **extra):
    body = {"model": MODEL, "messages": [user(question)], "max_tokens": 600,
            "temperature": 0, **extra}
    return body


def post(port, path, body, timeout=900):
    """One JSON exchange. Returns (status, parsed body or error text, ms)."""
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}{path}", data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json"})
    started = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.load(resp), (time.time() - started) * 1000
    except urllib.error.HTTPError as error:
        try:
            detail = error.read().decode()[:400]
        except Exception:  # noqa: BLE001
            detail = ""
        return error.code, {"error": detail}, (time.time() - started) * 1000
    except Exception as error:  # noqa: BLE001
        return 0, {"error": f"{type(error).__name__}: {error}"}, (time.time() - started) * 1000


def post_stream(port, body, timeout=900):
    """A streamed chat exchange, read to its end. Returns (status, summary)."""
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/chat/completions",
        data=json.dumps(dict(body, stream=True)).encode(),
        headers={"Content-Type": "application/json"})
    started, first_ms = time.time(), None
    summary = {"chunks": 0, "first_delta_keys": None, "reasoning": "", "content": "",
               "error": None, "done": False, "finish_reason": None}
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
                if not choices:
                    continue
                delta = choices[0].get("delta") or {}
                if first_ms is None and any(delta.values()):
                    first_ms = (time.time() - started) * 1000
                    summary["first_delta_keys"] = sorted(k for k, v in delta.items() if v)
                summary["chunks"] += 1
                summary["reasoning"] += delta.get("reasoning_content") or delta.get("reasoning") or ""
                summary["content"] += delta.get("content") or ""
                summary["finish_reason"] = choices[0].get("finish_reason") or summary["finish_reason"]
            return resp.status, dict(summary, first_token_ms=first_ms,
                                     ms=(time.time() - started) * 1000)
    except urllib.error.HTTPError as error:
        try:
            detail = error.read().decode()[:400]
        except Exception:  # noqa: BLE001
            detail = ""
        return error.code, dict(summary, error=detail, ms=(time.time() - started) * 1000)
    except Exception as error:  # noqa: BLE001
        return 0, dict(summary, error=f"{type(error).__name__}: {error}",
                       ms=(time.time() - started) * 1000)


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def verdict(name, ok, detail, out, row):
    row = dict(row, check=name, ok=bool(ok), detail=detail)
    out(row)
    print(f"  {'PASS' if ok else 'FAIL'}  {name}: {detail}", flush=True)
    return ok


def chat_text(response):
    """(answer, reasoning, finish) of a chat completion response."""
    try:
        choice = response["choices"][0]
        message = choice["message"]
    except (KeyError, IndexError, TypeError):
        return "", "", None
    content = message.get("content")
    if isinstance(content, list):
        content = "".join(part.get("text", "") for part in content if isinstance(part, dict))
    return content or "", message.get("reasoning_content") or message.get("reasoning") or "", \
        choice.get("finish_reason")


def run_chat(port, out, name, question, expected, **extra):
    body = chat(question, **extra)
    status, response, ms = post(port, "/v1/chat/completions", body)
    answer, reasoning, finish = chat_text(response) if status == 200 else ("", "", None)
    usage = response.get("usage") or {} if status == 200 else {}
    ok = (status == 200 and not response.get("error") and finish in ("stop", "length")
          and bool(answer or reasoning))
    detail = (f"status={status} finish={finish} answer={answer.strip()[:60]!r} "
              f"reasoning_tokens={(usage.get('completion_tokens_details') or {}).get('reasoning_tokens')} "
              f"completion_tokens={usage.get('completion_tokens')} ms={ms:.0f}")
    if ok and expected not in answer.replace("$", "").replace(",", ""):
        detail += f" (expected {expected!r} in the answer)"
    return verdict(name, ok, detail, out, {
        "id": name, "ts": time.strftime("%FT%T%z"), "request": body, "status": status,
        "response_error": response.get("error"), "finish_reason": finish,
        "answer_sha256": sha(answer), "answer_head": answer.strip()[:200],
        "reasoning_chars": len(reasoning), "usage": usage, "ms": round(ms, 1)})


def run_messages(port, out, name, extra):
    body = {"model": MODEL, "max_tokens": 600,
            "messages": [user("Reply with the single word: pong")], **extra}
    status, response, ms = post(port, "/v1/messages", body)
    text = ""
    try:
        text = "".join(part.get("text") or "" for part in response["content"]
                       if part.get("type") == "text").strip()
    except (KeyError, TypeError):
        text = ""
    types = [part.get("type") for part in response.get("content", [])] \
        if isinstance(response.get("content"), list) else []
    ok = status == 200 and "pong" in text.lower()
    return verdict(name, ok, f"status={status} blocks={types} text={text[:40]!r} "
                   f"error={response.get('error')} ms={ms:.0f}", out, {
        "id": name, "ts": time.strftime("%FT%T%z"), "request": body, "status": status,
        "response": response, "ms": round(ms, 1)})


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=15005)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    out, passed, total = Out(args.out), 0, 0
    name, question, expected = QUESTIONS[0]

    for check in ("chat-on", "chat-on-t1", "chat-low"):
        extra = {"chat-on-t1": {"temperature": 1.0, "top_p": 1.0},
                 "chat-low": {"reasoning_effort": "low"}}.get(check, {})
        total += 1
        passed += run_chat(args.port, out, check, question, expected, **extra)

    total += 1
    body = chat(question)
    status, summary = post_stream(args.port, body)
    answer = summary["content"].strip()
    ok = (status == 200 and summary["done"] and not summary["error"] and summary["chunks"] > 0
          and bool(answer or summary["reasoning"]))
    detail = (f"status={status} chunks={summary['chunks']} first_delta={summary['first_delta_keys']} "
              f"done={summary['done']} finish={summary['finish_reason']} answer={answer[:50]!r} "
              f"reasoning_chars={len(summary['reasoning'])} first_token_ms="
              f"{summary['first_token_ms'] and round(summary['first_token_ms'])} ms={summary['ms']:.0f}"
              + (f" error={summary['error']}" if summary["error"] else ""))
    verdict("chat-stream", ok, detail, out, {
        "id": "chat-stream", "ts": time.strftime("%FT%T%z"), "request": body, "status": status,
        "answer_sha256": sha(summary["content"]), "reasoning_sha256": sha(summary["reasoning"]),
        "summary": {k: v for k, v in summary.items() if k not in ("reasoning", "content")}})
    passed += ok

    total += 1
    passed += run_messages(args.port, out, "messages-on", {})
    total += 1
    passed += run_messages(args.port, out, "messages-off", {"thinking": {"type": "disabled"}})

    name, question, expected = QUESTIONS[1]
    total += 1
    passed += run_chat(args.port, out, "chat-on-arrow", question, expected)

    print(f"think: {passed}/{total} passed", flush=True)
    return 0 if passed == total else 1


if __name__ == "__main__":
    raise SystemExit(main())
