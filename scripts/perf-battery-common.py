#!/usr/bin/env python3
"""Run the phase-4 perf battery with request bodies both serve lines accept.

The battery (notes/ple-native/scripts/ple_native_perf.py) turns thinking off
with the Responses spelling, "thinking": {"type": "disabled"}, which our
fork's chat route honours. gufo-org main documents `reasoning_effort: "none"`
for Chat Completions, and so does our fork (docs/SERVER.md). This wrapper
swaps only that field and leaves every prompt, budget and section as they
are, so the two lines can be compared on identical requests. Every other
command-line option is the battery's.

Usage: perf-battery-common.py --arm BF16 --replicate 1 --port 15005 \
          --sections canary,d1 --out FILE.jsonl
"""
import sys

sys.path.insert(0, "/root/gufo/notes/ple-native/scripts")
import ple_native_perf as battery  # noqa: E402

_battery_body = battery.chat_body


def chat_body(prompt, max_tokens):
    body = _battery_body(prompt, max_tokens)
    body.pop("thinking", None)
    body["reasoning_effort"] = "none"
    return body


battery.chat_body = chat_body

if __name__ == "__main__":
    sys.argv[0] = "ple_native_perf.py"
    raise SystemExit(battery.main())
