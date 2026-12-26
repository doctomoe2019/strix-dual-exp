#!/usr/bin/env python3
"""Disk-cache acceptance for the DeepSeek unit on one port: a session of about
38,000 tokens, both ranks restarted, then the same request again.

  cold   send the session once; record its wall time, cache usage and answer
  warm   after both ranks restarted: the same request must give the same
         answer, read nearly every prompt token from the cache and answer far
         faster than cold; then a follow-up turn continues the session

The prompt is the perf battery's high-entropy soup (a fixed seed), so both
phases send byte-identical requests. Thinking is off, as the smoke sends it.

Usage: ds41-cache-accept.py cold|warm [--port 15005] [--state DIR]
                               [--prompt-tokens 38000] [--max-warm-ms 5000]
"""

import argparse
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.request

sys.path.insert(0, "/root/gufo/notes/ple-native/scripts")
from ple_native_perf import soup_prompt  # noqa: E402

MODEL = "DeepSeek-V4.1-Flash-1214"
SEED = 770038


def post(port, body, timeout=1800):
    request = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/chat/completions",
        data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    started = time.time()
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return json.load(response), round((time.time() - started) * 1000), ""
    except urllib.error.HTTPError as error:
        return {}, round((time.time() - started) * 1000), f"HTTP {error.code}: {error.read()[:300]!r}"
    except Exception as error:  # noqa: BLE001
        return {}, round((time.time() - started) * 1000), f"{type(error).__name__}: {error}"


def content_of(response):
    try:
        return response["choices"][0]["message"].get("content") or ""
    except (KeyError, IndexError, TypeError, AttributeError):
        return ""


def cached_tokens(usage):
    """The cached prompt count under either line's spelling."""
    details = usage.get("prompt_tokens_details") or {}
    for value in (details.get("cached_tokens"), usage.get("cached_tokens")):
        if isinstance(value, int):
            return value
    return None


def report(name, ok, detail):
    print(f"  {'PASS' if ok else 'FAIL'}  {name}: {detail}", flush=True)
    return bool(ok)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("phase", choices=("cold", "warm"))
    parser.add_argument("--port", type=int, default=15005)
    parser.add_argument("--state", default="/root/strix-dual-exp/evidence/ds41-probe/cache")
    parser.add_argument("--prompt-tokens", type=int, default=38000)
    parser.add_argument("--max-warm-ms", type=int, default=5000)
    args = parser.parse_args()
    os.makedirs(args.state, exist_ok=True)
    path = os.path.join(args.state, "session.json")
    prompt = soup_prompt(SEED, args.prompt_tokens) + " Reply with the single word: received."
    session = {"model": MODEL, "temperature": 0, "max_tokens": 8,
               "reasoning_effort": "none",
               "messages": [{"role": "user", "content": prompt}]}

    response, wall_ms, error = post(args.port, session)
    usage = response.get("usage") or {}
    row = {"wall_ms": wall_ms, "error": error,
           "prompt_tokens": usage.get("prompt_tokens"),
           "cached_tokens": cached_tokens(usage),
           "completion_tokens": usage.get("completion_tokens"),
           "answer_sha256": hashlib.sha256(content_of(response).encode()).hexdigest(),
           "answer": content_of(response)[:80], "usage": usage}
    print(f"[{time.strftime('%T')}] {args.phase}: {row['prompt_tokens']} prompt tokens, "
          f"{row['cached_tokens']} cached, {wall_ms} ms, answer {row['answer']!r}"
          + (f" ERROR {error}" if error else ""), flush=True)

    if args.phase == "cold":
        json.dump(row, open(path, "w"), indent=1, sort_keys=True)
        return 0 if not error else 1

    cold = json.load(open(path))
    results = [
        report("same answer after both ranks restarted",
               row["answer_sha256"] == cold["answer_sha256"] and not row["error"],
               f"warm {row['answer']!r} vs cold {cold['answer']!r}"),
        report("nearly every prompt token from the cache",
               row["cached_tokens"] is not None and row["prompt_tokens"] and
               row["cached_tokens"] >= 0.99 * row["prompt_tokens"],
               f"{row['cached_tokens']} of {row['prompt_tokens']} (cold had {cold['cached_tokens']})"),
        report("restore is far faster than the cold prefill",
               cold["wall_ms"] > 0 and row["wall_ms"] <= 0.25 * cold["wall_ms"]
               and row["wall_ms"] < args.max_warm_ms,
               f"warm {row['wall_ms']} ms vs cold {cold['wall_ms']} ms"),
    ]
    follow_up = dict(session, max_tokens=48, messages=session["messages"] + [
        {"role": "assistant", "content": content_of(response)},
        {"role": "user", "content": "Without repeating them, roughly how many words did I just send? Answer in one short sentence."}])
    second, second_ms, second_error = post(args.port, follow_up)
    second_usage = second.get("usage") or {}
    second_row = {"wall_ms": second_ms, "error": second_error,
                  "prompt_tokens": second_usage.get("prompt_tokens"),
                  "cached_tokens": cached_tokens(second_usage),
                  "answer": content_of(second)[:160], "usage": second_usage}
    results.append(report(
        "follow-up turn continues the restored session",
        not second_error and second_row["cached_tokens"] is not None and
        second_row["cached_tokens"] >= 0.95 * (row["prompt_tokens"] or 0),
        f"{second_row['cached_tokens']} of {second_row['prompt_tokens']} cached, {second_ms} ms, answer {second_row['answer'][:70]!r}"))
    json.dump({"cold": cold, "warm": row, "follow_up": second_row,
               "passed": sum(results), "total": len(results)},
              open(os.path.join(args.state, "result.json"), "w"), indent=1, sort_keys=True)
    print(f"cache acceptance: {sum(results)}/{len(results)} passed", flush=True)
    return 0 if all(results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
