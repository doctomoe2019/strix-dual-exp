#!/usr/bin/env python3
"""Measurements for a candidate the Qwen battery does not make.

Every request is greedy with thinking off, as in perf-battery-common.py, and
is kept as a JSONL row under --out, with the bytes both ranks read from disk
around it and the scheduler's prefill fields. Sections (--sections, comma
separated; a section may carry a salt, `pp:2`, for other prompts of the same
shape):

  warm    one short request to warm a fresh server; discarded
  tg      the battery's eight d1 chat prompts, 400 new tokens each: decode
  tg-rep  one prompt whose answer repeats a pasted passage: drafter best case
  pp      new prompts near 2.8K, 7.9K and 28.5K tokens, 1 new token: prefill
  depth   a prefix near 4K, 8K, 16K and 32K tokens, then 2K new tokens
          (prefill) and 128 new tokens (decode) on top of the cached prefix
  multi   --users requests at once, 256 new tokens each: aggregate decode
  wait:N  do nothing for N seconds, then continue

Salt 1 repeats the battery's p1 seeds (its offset equals replicate 1), so a
`pp:1` prompt shares its first few thousand tokens with a p1 prompt and is not
cold when p1 ran before it; salts 2 and up collide with nothing.
Usage: ds41-depth.py --port 15005 --sections pp,wait:60,pp:2,depth --out FILE.jsonl
  DS41_MODEL   served model name (default DeepSeek-V4.1-Flash-1214)
"""
import argparse
import hashlib
import json
import os
import statistics
import sys
import threading
import time

sys.path.insert(0, "/root/gufo/notes/ple-native/scripts")
import ple_native_perf as battery  # noqa: E402

MODEL = os.environ.get("DS41_MODEL", "DeepSeek-V4.1-Flash-1214")

PASSAGE = (
    "The lighthouse keeper rose before the sun and climbed the ninety-two "
    "iron steps of the tower with a thermos of black coffee in one hand. At "
    "the top he wiped the salt from the great lens, checked the level of the "
    "oil, and wrote the wind and the height of the swell in the log book, as "
    "his grandmother had done in the same room sixty years before. Below, the "
    "tide was pulling the fishing boats out of the harbour, and the gulls "
    "followed them past the black rocks at the mouth of the bay. He counted "
    "the boats, found eleven where there should have been twelve, and waited "
    "for the twelfth to appear around the point. When it came at last, late "
    "and low in the water, he let out his breath and sat down on the narrow "
    "bench beside the lamp. For the rest of the morning he watched the sea, "
    "and the light turned slowly above him, and nobody in the world needed "
    "anything from him until the dark came back."
)

GUFO_FIELDS = ("prefill_chunks", "max_prefill_chunk_tokens", "execution_plan",
               "cache_restore_ms", "cache_snapshot_ms")
_soup_per_token = None


def user(text):
    return {"role": "user", "content": text}


def body(messages, max_tokens):
    return {"model": MODEL, "messages": messages, "max_tokens": max_tokens,
            "temperature": 0, "reasoning_effort": "none"}


def read_delta(before, after, rank, key):
    """MiB rank `rank` read around a request; None when the counters are missing."""
    try:
        return round(((after or {}).get(rank) or {}).get(key, 0) / 1048576, 1) - \
            round(((before or {}).get(rank) or {}).get(key, 0) / 1048576, 1)
    except (TypeError, AttributeError):
        return None


def measure(port, section, rid, req, disk=None):
    before = disk.snapshot() if disk else None
    resp, wall_ms, err = battery.post(port, req, timeout=1800)
    after = disk.snapshot() if disk else None
    usage = resp.get("usage") or {}
    gufo = usage.get("gufo") or {}
    timings = resp.get("timings") or {}
    text = ""
    try:
        text = resp["choices"][0]["message"].get("content") or ""
    except (KeyError, IndexError, TypeError, AttributeError):
        pass
    prompt_tokens = usage.get("prompt_tokens") or 0
    prefill_tokens = gufo.get("prefill_tokens") or 0
    prefill_ms = gufo.get("prefill_ms") or 0
    completion = usage.get("completion_tokens") or 0
    predicted_ms = timings.get("predicted_ms") or 0
    row = {
        "section": section, "id": rid, "ts": time.strftime("%FT%T%z"),
        "request_sha256": hashlib.sha256(
            json.dumps(req, sort_keys=True).encode()).hexdigest(),
        "wall_ms": round(wall_ms, 1), "error": err,
        "prompt_tokens": prompt_tokens,
        "cached_tokens": usage.get("cached_tokens") or 0,
        "prefill_tokens": prefill_tokens, "prefill_ms": prefill_ms,
        "completion_tokens": completion, "predicted_ms": predicted_ms,
        "ttft_ms": gufo.get("ttft_ms"),
        "draft_n": timings.get("draft_n"),
        "draft_n_accepted": timings.get("draft_n_accepted"),
        "pp_tps": prefill_tokens / prefill_ms * 1000 if prefill_ms else None,
        "tg_tps": completion / predicted_ms * 1000 if predicted_ms else None,
        "content_sha256": hashlib.sha256(text.encode()).hexdigest(),
        "content_head": text[:160],
        "r0_ssd_read_mib": read_delta(before, after, "r0", "read_bytes"),
        "r1_ssd_read_mib": read_delta(before, after, "r1", "read_bytes"),
        "r1_read_mib": read_delta(before, after, "r1", "rchar"),
        **{field: gufo.get(field) for field in GUFO_FIELDS},
    }
    return row


def fmt(value):
    return f"{value:.1f}" if isinstance(value, (int, float)) else "-"


def gib(mib):
    return f"{mib / 1024:.2f} GiB" if isinstance(mib, (int, float)) else "-"


class Out:
    def __init__(self, path):
        self.path = path

    def __call__(self, row):
        with open(self.path, "a") as file:
            file.write(json.dumps(row, sort_keys=True) + "\n")


def errors(rows):
    return [r["id"] for r in rows if r["error"]]


def report_decode(label, rows):
    ok = [r for r in rows if not r["error"] and r["tg_tps"]]
    if not ok:
        print(f"{label}: no successful request", flush=True)
        return
    tps = [r["tg_tps"] for r in ok]
    drafted = sum(r["draft_n"] or 0 for r in ok)
    accepted = sum(r["draft_n_accepted"] or 0 for r in ok)
    accept = f"{100 * accepted / drafted:.0f}%" if drafted else "-"
    print(f"{label}: decode median {statistics.median(tps):.1f} tok/s "
          f"(min {min(tps):.1f}, max {max(tps):.1f}) over {len(ok)} requests; "
          f"drafts accepted {accept}; errors {errors(rows)}", flush=True)


def warmup(port, out, disk):
    row = measure(port, "warmup", "w0", body([user(battery.D1_PROMPTS[0])], 64), disk)
    out(row)
    print(f"warm-up (discarded): tg_tps={fmt(row['tg_tps'])} err={row['error'] or '-'}",
          flush=True)


def run_tg(port, out, disk, tokens):
    rows = [measure(port, "tg", f"tg-{i:02d}", body([user(p)], tokens), disk)
            for i, p in enumerate(battery.D1_PROMPTS)]
    for row in rows:
        out(row)
    report_decode("tg", rows)


def run_tg_rep(port, out, disk):
    prompt = ("Read this passage:\n\n" + PASSAGE +
              "\n\nOutput the passage above again, exactly as written, "
              "starting with its first word.")
    rows = [measure(port, "tg-rep", "tg-rep-0", body([user(prompt)], 320), disk)]
    for row in rows:
        out(row)
    report_decode("tg-rep", rows)


def soup_per_token(port, out, disk, salt):
    """Soup units per prompt token, from one small request (once per process)."""
    global _soup_per_token
    if _soup_per_token is None:
        row = measure(port, "cal", "cal", body([user(battery.soup_prompt(99 + salt, 1500))], 1), disk)
        out(row)
        _soup_per_token = 1500 / row["prompt_tokens"] if row["prompt_tokens"] else None
    return _soup_per_token


def run_pp(port, out, disk, salt):
    ratio = soup_per_token(port, out, disk, salt)
    for i, target in enumerate((2820, 7942, 28501)):
        nonce = hashlib.sha256(f"pp-{target}-{salt}".encode()).hexdigest()[:8]
        text = battery.soup_prompt(4000 + 10 * i + salt, round(target * ratio)) + f" Nonce {nonce}."
        row = measure(port, "pp", f"pp-{target}-{salt}", body([user(text)], 1), disk)
        out(row)
        full = row["cached_tokens"] == 0 and row["prefill_tokens"] == row["prompt_tokens"]
        print(f"pp-{target} (salt {salt}): prompt_tokens={row['prompt_tokens']} "
              f"prefill={fmt(row['pp_tps'])} tok/s uncached={full} chunks={row['prefill_chunks']}"
              f"x{row['max_prefill_chunk_tokens']} rank1 SSD {gib(row['r1_ssd_read_mib'])} "
              f"rank0 SSD {gib(row['r0_ssd_read_mib'])} err={row['error'] or '-'}",
              flush=True)


def run_depth(port, out, disk, salt):
    ratio = soup_per_token(port, out, disk, salt)
    question = ("In about 120 words, name three things a reader learns from "
                "the text above.")
    for target in (4096, 8192, 16384, 32768):
        prefix = battery.soup_prompt(7000 + target + salt, round(target * ratio))
        extra = battery.soup_prompt(9000 + target + salt, round(2048 * ratio))
        cold = measure(port, "depth", f"d{target}-{salt}-cold", body([user(prefix)], 1), disk)
        out(cold)
        step = measure(port, "depth", f"d{target}-{salt}-pp2k",
                       body([user(prefix + "\n\n" + extra)], 1), disk)
        out(step)
        chat = measure(port, "depth", f"d{target}-{salt}-tg128",
                       body([user(prefix + "\n\n" + extra),
                             {"role": "assistant", "content": "Understood."},
                             user(question)], 128), disk)
        out(chat)
        print(f"depth {target} (salt {salt}): cold {cold['prompt_tokens']} tokens at "
              f"{fmt(cold['pp_tps'])} tok/s (rank1 SSD {gib(cold['r1_ssd_read_mib'])}); "
              f"+{step['prefill_tokens']} new tokens after {step['cached_tokens']} cached at "
              f"{fmt(step['pp_tps'])} tok/s; then {chat['completion_tokens']} "
              f"new tokens at {fmt(chat['tg_tps'])} tok/s after "
              f"{chat['cached_tokens']} cached; errors "
              f"{errors([cold, step, chat])}", flush=True)


def run_multi(port, out, disk, users, tokens):
    for count in users:
        prompts = battery.D1_PROMPTS[:count]
        results, ends = [None] * count, [0.0] * count
        before = disk.snapshot() if disk else None

        def worker(index):
            results[index] = measure(
                port, "multi", f"multi{count}-{index:02d}",
                body([user(prompts[index])], tokens), None)
            ends[index] = time.time()

        started = time.time()
        threads = [threading.Thread(target=worker, args=(i,)) for i in range(count)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        after = disk.snapshot() if disk else None
        for row in results:
            out(row)
        makespan = max(ends) - started
        total = sum(r["completion_tokens"] for r in results)
        each = [r["tg_tps"] for r in results if r["tg_tps"]]
        per_user = f" median {statistics.median(each):.1f}" if each else ""
        print(f"multi {count}: {total} tokens in {makespan:.1f} s = "
              f"{total / makespan if makespan else 0:.1f} tok/s aggregate;"
              f" per request{per_user} tok/s; rank1 SSD "
              f"{gib(read_delta(before, after, 'r1', 'read_bytes'))}; "
              f"errors {errors(results)}", flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=15005)
    parser.add_argument("--sections", default="tg")
    parser.add_argument("--salt", type=int, default=1)
    parser.add_argument("--users", default="2,4",
                        help="concurrent requests for the multi section")
    parser.add_argument("--host-b", default="hostB",
                        help="the peer rank's host, for its disk counters")
    parser.add_argument("--out", required=True)
    args = parser.parse_args()

    out = Out(args.out)
    disk = battery.DiskCounters("/tmp/opencode/ple-p3-pair/rank0.pid",
                                "/tmp/opencode/ple-p3-pair/rank1.pid", args.host_b)
    users = [int(u) for u in args.users.split(",") if u.strip()]
    for section in (s.strip() for s in args.sections.split(",")):
        name, _, suffix = section.partition(":")
        salt = int(suffix) if suffix.isdigit() else args.salt
        print(f"[{time.strftime('%T')}] === section {section} ===", flush=True)
        if name == "warm":
            warmup(args.port, out, disk)
        elif name == "tg":
            run_tg(args.port, out, disk, 400)
        elif name == "tg-rep":
            run_tg_rep(args.port, out, disk)
        elif name == "pp":
            run_pp(args.port, out, disk, salt)
        elif name == "depth":
            run_depth(args.port, out, disk, salt)
        elif name == "multi":
            run_multi(args.port, out, disk, users, 256)
        elif name == "wait":
            print(f"idle for {salt} s", flush=True)
            time.sleep(salt)
        else:
            print(f"unknown section {section}", file=sys.stderr)
            return 2
    print("done ->", args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
