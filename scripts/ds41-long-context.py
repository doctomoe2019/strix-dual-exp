#!/usr/bin/env python3
"""Long-context checks for DeepSeek on the pair: prefill, retrieval and
decode at depth.

For each size, a prompt of real text (documentation found on this host,
shuffled by paragraph with a fixed seed; the three prompts do not overlap)
is sized to the target with the model's own tokenizer (/tokenize), and
then five ACCESS RECORD lines, each a label and a code, are placed at 2 %,
25 %, 50 %, 75 % and 98 % of the text (so that all of them are in the text
sent: an earlier version trimmed after planting and lost the last one). Two
requests follow:

  prefill   ask for the five codes (thinking off, greedy, 90 tokens): the
            first pass over the text, so its time is the prefill
  decode    the same text again (restored from the cache) with a request
            for a 256-token summary: decode speed with that much context

Each row records what the server reports (prompt, cached and prefill tokens,
prefill time, completion tokens per second), the codes found, and the bytes
each rank's drives read during the request.

Usage: ds41-long-context.py --port 15010 --count-port 15005 --out FILE.jsonl
                             [--sizes 131072,262144,524288] [--host-b HOST]
                             [--build-only]
  --port        where generation goes (pair-router, or the unit itself)
  --count-port  where /tokenize goes: the unit's own port, so the count is
                the model's (a router would send a body without a model to
                the model in residence)
  DS41_MODEL    served model name (default DeepSeek-V4.1-Flash-1214)
Exit status: 1 when a request fails; retrieval misses are reported, not fatal.
"""
import argparse
import json
import os
import random
import re
import shlex
import subprocess
import sys
import time
import urllib.error
import urllib.request

MODEL = os.environ.get("DS41_MODEL", "DeepSeek-V4.1-Flash-1214")
ROOTS = ["/root/gufo-main/docs", "/root/strix-dual-exp/docs", "/root/gufo-main/.agents",
         "/usr/share/doc"]
LABELS = [("amber relay", "copper relay", "silver relay", "granite turbine", "ochre beacon"),
          ("harbor crane", "desert well", "polar beacon", "marble sluice", "saffron kiln"),
          ("juniper gate", "basin pump", "lantern lift", "cobalt auger", "walnut barge")]
FRACTIONS = (0.02, 0.25, 0.50, 0.75, 0.98)
WORDS = ["velvet", "marble", "cobalt", "saffron", "quartz", "indigo", "walnut", "falcon",
         "granite", "saddle", "pepper", "willow", "cobweb", "embers", "lagoon", "spindle"]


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
            detail = error.read().decode(errors="replace")[:600]
        except Exception:  # noqa: BLE001
            detail = ""
        return error.code, {"error": detail}, (time.time() - started) * 1000
    except Exception as error:  # noqa: BLE001
        return 0, {"error": f"{type(error).__name__}: {error}"}, \
            (time.time() - started) * 1000


def error_text(response):
    error = response.get("error")
    return str(error.get("message") if isinstance(error, dict) else error or "")


def text_files():
    """Documentation files under ROOTS, largest first, text only."""
    names = ("README", "NEWS", "changelog", "CHANGELOG")
    for root in ROOTS:
        for base, _, files in os.walk(root):
            for name in files:
                path = os.path.join(base, name)
                lower = name.lower()
                if not (lower.endswith((".md", ".txt", ".rst")) or
                        any(lower.startswith(n.lower()) for n in names) or
                        "changelog" in lower):
                    continue
                try:
                    if 1500 <= os.path.getsize(path) <= 2_000_000:
                        yield path
                except OSError:
                    continue


def paragraphs(seed):
    """Prose paragraphs of the documentation, shuffled with `seed`."""
    pieces = []
    for path in text_files():
        try:
            raw = open(path, "rb").read()
            text = raw.decode("utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        if not text or sum(c.isprintable() or c.isspace() for c in text) < 0.97 * len(text):
            continue
        for piece in re.split(r"\n\s*\n", text):
            piece = re.sub(r"\s+", " ", piece).strip()
            if len(piece) >= 160 and sum(c.isalpha() for c in piece) >= 0.55 * len(piece):
                pieces.append(piece)
    random.Random(seed).shuffle(pieces)
    return pieces


def build(size, pieces, used, seed, index):
    """(paragraphs, needles): text for `size` tokens from unused paragraphs,
    and the five access records to plant in it."""
    estimate = int(size * 4.4)
    chunk, total = [], 0
    while used < len(pieces) and total < estimate:
        total += len(pieces[used]) + 2
        chunk.append(pieces[used])
        used += 1
    rng = random.Random(seed + index)
    needles = []
    for label, fraction, word in zip(LABELS[index % len(LABELS)], FRACTIONS,
                                     rng.sample(WORDS, len(FRACTIONS))):
        code = f"{rng.randrange(1000, 10000)}-{word.upper()}"
        needles.append({"label": label, "code": code, "fraction": fraction})
    return chunk, needles, used


def with_needles(chunk, needles):
    out = list(chunk)
    for needle in reversed(needles):
        at = max(1, min(len(out) - 1, round(len(out) * needle["fraction"])))
        out.insert(at, f"ACCESS RECORD: the access code for the {needle['label']} is "
                       f"{needle['code']}. This code is registered to the {needle['label']} unit.")
    return "\n\n".join(out)


def count_tokens(port, text, timeout=120):
    status, body, _ = post(port, "/tokenize", {"content": text}, timeout)
    if status != 200 or not isinstance(body.get("tokens"), list):
        raise RuntimeError(f"/tokenize on {port}: {status} {error_text(body) or body}")
    return len(body["tokens"])


def sized_text(port, chunk, needles, size):
    """The text with room left for the needles, then the needles planted:
    (text, tokens, every needle present). Sized with the model's tokenizer."""
    text = "\n\n".join(chunk)
    for _ in range(6):
        count = count_tokens(port, text)
        if count <= size - 500:
            break
        text = text[:int(len(text) * (size - 520) / count)]
    final = with_needles(text.split("\n\n"), needles)
    total = count_tokens(port, final)
    return final, total, all(needle["code"] in final for needle in needles)


def drive_reads_command():
    # /sys/block/<device>/stat: field 3 is sectors read (512 bytes each).
    return ("awk '{s+=$3} END {printf \"%.0f\", s*512/1048576}' /sys/block/nvme*/stat "
            "2>/dev/null || echo 0")


def drive_reads(host_b):
    """MiB each rank's NVMe drives have read so far: (here, there)."""
    def run(cmd):
        try:
            return float(subprocess.run(cmd, shell=True, capture_output=True, text=True,
                                        timeout=30).stdout.strip() or 0)
        except (ValueError, subprocess.SubprocessError):
            return None
    here = run(drive_reads_command())
    # Quoted for the remote shell, which would otherwise expand $3 itself.
    there = run("ssh -o BatchMode=yes -o ConnectTimeout=6 root@" + shlex.quote(host_b) + " "
                + shlex.quote(drive_reads_command())) if host_b else None
    return here, there


def chat(text, instruction, max_tokens):
    return {"model": MODEL, "temperature": 0, "reasoning_effort": "none",
            "max_tokens": max_tokens, "seed": 1,
            "messages": [{"role": "user", "content": text + "\n\n---\n" + instruction}]}


def request(port, body, timeout, host_b, row):
    before = drive_reads(host_b)
    status, response, ms = post(port, "/v1/chat/completions", body, timeout)
    after = drive_reads(host_b)
    row.update(status=status, wall_ms=round(ms), error=error_text(response)[:300] or None
               if status != 200 else None)
    if status == 200:
        usage = response.get("usage") or {}
        gufo = usage.get("gufo") or {}
        timings = response.get("timings") or {}
        message = response["choices"][0]["message"]
        predicted = timings.get("predicted_ms") or 0
        completion = usage.get("completion_tokens") or 0
        row.update(prompt_tokens=usage.get("prompt_tokens"),
                   cached_tokens=usage.get("cached_tokens") or 0,
                   prefill_tokens=gufo.get("prefill_tokens") or 0,
                   prefill_ms=gufo.get("prefill_ms") or 0,
                   completion_tokens=completion,
                   tg_tps=completion / predicted * 1000 if predicted else None,
                   draft_tokens=timings.get("draft_n"),
                   draft_accepted=timings.get("draft_n_accepted"),
                   answer=(message.get("content") or "")[:600],
                   reasoning_chars=len(message.get("reasoning_content") or ""))
        pms = row.get("prefill_ms")
        row["pp_tps"] = (row["prefill_tokens"] / pms * 1000) if pms and row["prefill_tokens"] else None
    for name, value, delta in (("r0", before[0], after[0]), ("r1", before[1], after[1])):
        row[f"{name}_ssd_read_mib"] = round(delta - value) if value is not None and delta is not None else None
    return row


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, default=15010)
    parser.add_argument("--count-port", type=int, default=15005)
    parser.add_argument("--out")
    parser.add_argument("--sizes", default="131072,262144,524288")
    parser.add_argument("--host-b")
    parser.add_argument("--seed", type=int, default=20261225)
    parser.add_argument("--build-only", action="store_true",
                        help="build the prompts and print their estimated sizes")
    args = parser.parse_args()
    sizes = [int(s) for s in args.sizes.split(",") if s.strip()]
    started = time.time()
    pieces = paragraphs(args.seed)
    prose = sum(len(p) for p in pieces)
    print(f"corpus: {len(pieces)} paragraphs, {prose / 1e6:.2f} MB of prose "
          f"(about {int(prose / 4.4)} tokens by estimate)", flush=True)

    used, prompts = 0, []
    for index, size in enumerate(sizes):
        chunk, needles, used = build(size, pieces, used, args.seed, index)
        if not chunk:
            print(f"  {size}: the corpus has no paragraphs left", flush=True)
            continue
        prompts.append((size, index, chunk, needles))
    if args.build_only:
        for size, index, chunk, needles in prompts:
            text = with_needles(chunk, needles)
            print(f"  {size}: {len(chunk)} paragraphs, {len(text) / 1e6:.2f} MB "
                  f"(about {int(len(text) / 4.4)} tokens); needles "
                  + ", ".join(f"{n['label']}={n['code']}" for n in needles))
        return 0
    if not args.out:
        parser.error("--out is required")
    out = open(args.out, "a")
    failed = 0

    for size, index, chunk, needles in prompts:
        try:
            text, count, planted = sized_text(args.count_port, chunk, needles, size)
        except RuntimeError as error:
            print(f"  {size}: {error}", flush=True)
            failed += 1
            continue
        print(f"  {size}: prompt of {count} tokens by /tokenize; needles in the text sent: "
              f"{'all' if planted else 'NOT all'}; " +
              ", ".join(f"{n['label']}={n['code']} at {n['fraction']:.0%}" for n in needles), flush=True)
        if not planted:
            failed += 1
            continue
        base = {"size": size, "ts": time.strftime("%FT%T%z"), "paragraphs": len(chunk)}
        timeout = max(900, size / 400)

        row = request(args.port, chat(text, "The text above contains five ACCESS RECORD "
                                        "lines. Reply with exactly five lines, each of the "
                                        "form 'LABEL: CODE', and nothing else.", 90),
                      timeout, args.host_b, dict(base, id=f"lc{size}-prefill"))
        answer = (row.get("answer") or "").lower()
        for needle in needles:
            needle["found"] = needle["code"].lower() in answer and needle["label"] in answer
        row["needles"] = needles
        row["found"] = sum(n["found"] for n in needles)
        out.write(json.dumps(row, sort_keys=True) + "\n"); out.flush()
        failed += row["status"] != 200
        print(f"    prefill: status={row['status']} prompt={row.get('prompt_tokens')} "
              f"new={row.get('prefill_tokens')} in {row.get('prefill_ms') or 0:.0f} ms "
              f"({(row.get('pp_tps') or 0):.0f} tok/s); wall {row['wall_ms'] / 1000:.1f} s; "
              f"drives rank0 {row.get('r0_ssd_read_mib')} MiB rank1 {row.get('r1_ssd_read_mib')} MiB; "
              f"codes found {row['found']} of {len(needles)}"
              + (f"; {row['error']}" if row.get("error") else ""), flush=True)
        if row["status"] != 200:
            continue

        row = request(args.port, chat(text, "Write a summary of about 150 words of the main "
                                        "themes of the text above.", 256),
                      timeout, args.host_b, dict(base, id=f"lc{size}-decode"))
        out.write(json.dumps(row, sort_keys=True) + "\n"); out.flush()
        failed += row["status"] != 200
        print(f"    decode:  status={row['status']} restored={row.get('cached_tokens')} "
              f"new={row.get('prefill_tokens')}; {row.get('completion_tokens')} tokens at "
              f"{(row.get('tg_tps') or 0):.1f} tok/s"
              + (f"; {row['error']}" if row.get("error") else ""), flush=True)

    out.close()
    print(f"long context: {'PASS' if not failed else 'FAIL'} "
          f"({failed} failed requests, {round(time.time() - started)} s)", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
