#!/usr/bin/env python3
"""Fixed requests and thread snapshots for the pair's windows. One JSON line
per call.

  decode PORT [MAX_TOKENS] [LINES]   a fixed prompt, greedy, streamed: speed
                                     and each decode cycle's time per token
  prefill PORT SEED                  a new random prompt, 1 token out: prefill speed
  threads PID SECONDS [IRQ_CPUS]     per-thread CPU use of a process over an interval

Prompts are lists of numbered sentences with words drawn by seed, so two seeds
give prompts of the same shape whose tokens (and Engram rows) differ.
"""
import hashlib
import json
import os
import random
import sys
import time
import urllib.request

MODEL = 'DeepSeek-V4.1-Flash-1214'
ADJ = 'quiet silver northern narrow rapid hollow gentle vivid silent wooden'.split()
NOUN = 'harbor lantern ledger meadow anchor ribbon tunnel garden signal'.split()
VERB = 'records measures carries opens closes describes follows gathers builds'.split()


def inventory(seed, lines):
    r = random.Random(seed)
    out = []
    for i in range(lines):
        out.append(f'Entry {i}: the {r.choice(ADJ)} {r.choice(NOUN)} {r.choice(VERB)} '
                   f'{r.randint(1, 9999)} units of {r.choice(NOUN)} near the '
                   f'{r.choice(ADJ)} {r.choice(NOUN)}.')
    return 'Below is a long inventory list.\n\n' + '\n'.join(out)


def post(port, body):
    req = urllib.request.Request(f'http://127.0.0.1:{port}/v1/chat/completions',
                                 data=json.dumps(body).encode(),
                                 headers={'Content-Type': 'application/json'})
    return urllib.request.urlopen(req, timeout=1800)


def decode(port, max_tokens=1200, lines=1500):
    prompt = inventory(1000, lines) + (
        '\n\nIgnore the list. Write a long, vivid story about a lighthouse keeper who finds '
        'a machine that prints tomorrow\'s weather. Write at least 2500 words.')
    body = {'model': MODEL, 'messages': [{'role': 'user', 'content': prompt}],
            'max_tokens': max_tokens, 'temperature': 0, 'stream': True,
            'stream_options': {'include_usage': True}}
    t0 = time.monotonic()
    times, pieces, usage = [], [], {}
    with post(port, body) as resp:
        for raw in resp:
            line = raw.decode('utf-8', 'replace').strip()
            if not line.startswith('data:'):
                continue
            payload = line[5:].strip()
            if payload == '[DONE]':
                break
            now = time.monotonic()
            data = json.loads(payload)
            if data.get('usage'):
                usage = data['usage']
            for choice in data.get('choices') or []:
                piece = (choice.get('delta') or {}).get('content') or \
                    (choice.get('delta') or {}).get('reasoning_content') or ''
                if piece:
                    pieces.append(piece)
                    times.append(now)
    total = time.monotonic() - t0
    first = (times[0] - t0) if times else 0.0
    n = usage.get('completion_tokens') or len(pieces)
    # The tokens a cycle accepts arrive together; the time before each burst of
    # pieces is that cycle's, so a cycle's time per token does not depend on
    # how many drafts it accepted. A delayed wake-up shows as a slow cycle.
    cycles, start = [], 0
    for idx in range(1, len(times) + 1):
        if idx == len(times) or (times[idx] - times[idx - 1]) * 1000 >= 5.0:
            if start > 0:
                cycles.append(((times[start] - times[start - 1]) * 1000.0, idx - start))
            start = idx
    per_token = sorted(gap / k for gap, k in cycles)
    cycle = sorted(gap for gap, k in cycles)
    median = per_token[len(per_token) // 2] if per_token else 0.0
    slow = [(gap, k) for gap, k in cycles if median and gap / k > 3 * median]

    def q(values, p):
        return values[min(len(values) - 1, int(p * len(values)))] if values else 0.0
    print(json.dumps({
        'ttft_s': round(first, 3), 'total_s': round(total, 3), 'pieces': len(pieces), 'tokens': n,
        'tok_s': round(n / (total - first), 2) if total > first else 0.0,
        'draft': usage.get('draft_tokens'), 'accepted': usage.get('draft_tokens_accepted'),
        'cycles': len(cycles), 'cycle_p50': round(q(cycle, 0.5), 1), 'cycle_p90': round(q(cycle, 0.9), 1),
        'cycle_max': round(cycle[-1], 1) if cycle else 0.0,
        'ms_per_tok_p50': round(median, 1), 'ms_per_tok_p99': round(q(per_token, 0.99), 1),
        'stalls': len(slow), 'stall_ms': round(sum(gap - 3 * median * k for gap, k in slow)),
        'sha': hashlib.sha256(''.join(pieces).encode()).hexdigest()[:12]}))


def prefill(port, seed):
    body = {'model': MODEL,
            'messages': [{'role': 'user', 'content': inventory(seed, 900) +
                          '\n\nIgnore the list. Reply with the single word: done.'}],
            'max_tokens': 1, 'temperature': 0}
    t0 = time.monotonic()
    with post(port, body) as resp:
        out = json.load(resp)
    usage = out['usage']
    print(json.dumps({
        'seed': int(seed), 'prompt_tokens': usage['prompt_tokens'],
        'cached': (usage.get('prompt_tokens_details') or {}).get('cached_tokens'),
        'prefill_tps': round(usage['prompt_tokens_per_second'], 1),
        'wall_s': round(time.monotonic() - t0, 2)}))


def threads(pid, seconds, irq=''):
    irq_cpus = {int(x) for x in irq.split(',') if x}

    def snap():
        out = {}
        for tid in os.listdir(f'/proc/{pid}/task'):
            try:
                s = open(f'/proc/{pid}/task/{tid}/stat').read()
                name = s[s.index('(') + 1:s.rindex(')')]
                rest = s[s.rindex(')') + 2:].split()
                out[tid] = (name, int(rest[11]) + int(rest[12]), int(rest[36]))
            except (OSError, ValueError, IndexError):
                pass
        return out
    a = snap()
    time.sleep(seconds)
    b = snap()
    ticks = os.sysconf('SC_CLK_TCK')
    rows = []
    for tid, (name, t1, cpu) in b.items():
        if tid in a:
            rows.append((100.0 * (t1 - a[tid][1]) / ticks / seconds, name, tid, cpu, a[tid][2]))
    rows.sort(reverse=True)
    busy = [r for r in rows if r[0] >= 5]

    def brief(r):
        return {'pct': round(r[0]), 'name': r[1], 'cpu': r[3]}
    print(json.dumps({
        'threads': len(rows), 'cpu_total_pct': round(sum(r[0] for r in rows)),
        'top': [brief(r) for r in rows[:10]],
        'busy_on_irq_cpu': [dict(brief(r), was=r[4]) for r in busy
                            if r[3] in irq_cpus or r[4] in irq_cpus]}))


if __name__ == '__main__':
    mode = sys.argv[1]
    if mode == 'decode':
        decode(int(sys.argv[2]), *(int(x) for x in sys.argv[3:5]))
    elif mode == 'prefill':
        prefill(int(sys.argv[2]), sys.argv[3])
    elif mode == 'threads':
        threads(int(sys.argv[2]), float(sys.argv[3]), sys.argv[4] if len(sys.argv) > 4 else '')
    else:
        sys.exit(f'unknown mode {mode}')
