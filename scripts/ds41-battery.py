#!/usr/bin/env python3
"""Run the perf battery against a model served under another name.

perf-battery-common.py sends the battery's requests with reasoning_effort
"none", but the battery names the model in a module constant
(Qwen3.8-Flash-Next). This wrapper changes only that name, so the same
sections and prompts run unchanged against the DeepSeek V4.1 Flash candidate.

Usage: ds41-battery.py [--model NAME] <perf-battery-common.py options>
  DS41_MODEL   served model name (default DeepSeek-V4.1-Flash-1214)
"""
import importlib.util
import os
import sys

_COMMON = "/root/strix-dual-exp/scripts/perf-battery-common.py"


def main() -> int:
    argv = sys.argv[1:]
    if len(argv) >= 2 and argv[0] == "--model":
        os.environ["DS41_MODEL"] = argv[1]
        del argv[:2]
    spec = importlib.util.spec_from_file_location("perf_battery_common", _COMMON)
    common = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(common)
    common.battery.MODEL = os.environ.get("DS41_MODEL", "DeepSeek-V4.1-Flash-1214")
    sys.argv = [sys.argv[0]] + argv
    sys.argv[0] = "ple_native_perf.py"
    return common.battery.main()


if __name__ == "__main__":
    raise SystemExit(main())
