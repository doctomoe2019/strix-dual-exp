#!/usr/bin/env python3
"""Follow-up to ds41-long-context.py: were the codes the model left out
retrieved or not?

It rebuilds one of that script's prompts exactly (same corpus, seed and
sizing) and asks about the same text in several ways while the text stays in
the cache: the original question again, each code on its own, how many
records there are, and the original question with thinking on. The first
request prefills the text (about 95 s at 128K); the rest restore it and
re-prefill only its tail.

Usage: ds41-needle-probe.py --port 15005 --out FILE.jsonl [--size 131072]
  --port   the unit's own port; the requests go to it directly
Exit status is 1 when a request fails.
"""
import argparse
import importlib.util
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))


def load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, default=15005)
    parser.add_argument("--out", required=True)
    parser.add_argument("--size", type=int, default=131072)
    parser.add_argument("--seed", type=int, default=20261225)
    parser.add_argument("--index", type=int, default=0,
                        help="the prompt's position in the original run's sizes")
    args = parser.parse_args()
    lc = load("ds41-long-context")
    pieces = lc.paragraphs(args.seed)
    chunk, needles, _ = lc.build(args.size, pieces, 0, args.seed, args.index)
    text, count, _ = lc.sized_text(args.port, chunk, needles, args.size)
    print(f"prompt of {count} tokens; needles "
          + ", ".join(f"{n['label']}={n['code']} at {n['fraction']:.0%}" for n in needles), flush=True)
    tail = text[int(len(text) * 0.85):]
    print("  needles present in the text sent: "
          + ", ".join(f"{n['label']}={'yes' if n['code'] in text else 'NO'}"
                      f" (last 15%: {'yes' if n['code'] in tail else 'no'})" for n in needles), flush=True)
    out = open(args.out, "a")
    failed = 0
    original = ("The text above contains three ACCESS RECORD lines. Reply with exactly "
                "three lines, each of the form 'LABEL: CODE', and nothing else.")
    questions = [
        ("original, thinking off", original, "none", 60),
        ("original, 200 tokens", original, "none", 200),
    ] + [
        (f"{n['label']} alone, thinking off",
         f"What is the access code for the {n['label']} in the text above? "
         "Reply with the code only.", "none", 30)
        for n in needles
    ] + [
        ("how many records, thinking off",
         "How many ACCESS RECORD lines does the text above contain? Reply with the number only.",
         "none", 20),
        ("original, thinking on (low effort)", original, "low", 2000),
        (f"{needles[-1]['label']} alone, thinking on (low effort)",
         f"What is the access code for the {needles[-1]['label']} in the text above? "
         "Reply with the code only.", "low", 2000),
    ]
    for name, instruction, effort, max_tokens in questions:
        body = lc.chat(text, instruction, max_tokens)
        body["reasoning_effort"] = effort
        started = time.time()
        row = lc.request(args.port, body, 1800, None, {"id": name, "size": args.size,
                                                       "ts": time.strftime("%FT%T%z"),
                                                       "reasoning_effort": effort})
        answer = (row.get("answer") or "").lower()
        row["codes_in_answer"] = [n["code"].lower() in answer for n in needles]
        row["wall_s"] = round(time.time() - started, 1)
        out.write(json.dumps(row, sort_keys=True) + "\n"); out.flush()
        failed += row["status"] != 200
        print(f"  {name}: status={row['status']} restored={row.get('cached_tokens')} "
              f"+{row.get('prefill_tokens')} new; {row.get('completion_tokens')} tokens "
              f"({row.get('reasoning_chars')} reasoning chars) in {row['wall_s']} s; "
              f"codes {'/'.join('Y' if c else 'n' for c in row['codes_in_answer'])}; "
              f"answer={str(row.get('answer'))[:150]!r}"
              + (f"; {row['error']}" if row.get("error") else ""), flush=True)
    out.close()
    print(f"needle probe: {'PASS' if not failed else 'FAIL'} ({failed} failed requests)")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
