#!/usr/bin/env bash
# One fixed decode request, then three cold prefills, with both ranks sampled
# every second: the before-and-after measurement for a change to the serving
# binary. The model stays in residence and the requests are ordinary ones.
# Writes evidence/ds41-probe/power-LABEL.txt.
#
# Usage: ds41-power-sample.sh LABEL
#   SEEDS  the three prompt seeds of the prefills (default 3101 3102 3103);
#          an after-measurement passes others, so its prompts are cold too
set -u
set -o pipefail
export HOME=/root
. /root/strix-dual-exp/scripts/env.sh
S=/root/strix-dual-exp/scripts
EV=/root/strix-dual-exp/evidence/ds41-probe
Q=$S/ds41-loadgen.py
LABEL=${1:?label}; PORT=15005; SEEDS=${SEEDS:-"3101 3102 3103"}
mkdir -p "$EV" /tmp/opencode
W=/tmp/opencode/power-$LABEL; mkdir -p "$W"
SSH="ssh -o BatchMode=yes -o ConnectTimeout=6 root@$HOST_B"
export SECS
read -r -d '' SAMPLER <<'EOF' || true
end=$(( $(date +%s) + SECS ))
P=/sys/kernel/debug/dri/0000:bd:00.0/amdgpu_pm_info
while [ $(date +%s) -lt $end ]; do
  tctl=""; for d in /sys/class/hwmon/hwmon*; do [ "$(cat $d/name 2>/dev/null)" = k10temp ] && tctl=$(awk '{printf "%.0f", $1/1000}' $d/temp1_input); done
  printf '%s %s %s %s %s\n' "$(date +%s.%N)" "$(awk '/W \(average/ {print $1}' $P)" "$(awk '/^GPU Temperature/ {print $3}' $P)" "$tctl" "$(awk '/^GPU Load/ {print $3}' $P)"
  sleep 1
done
EOF
unit_version() {
  local bin
  bin=$(systemctl show gufo-ds41 -p Environment --value | tr ' ' '\n' | sed -n 's/^SERVE_BIN=//p')
  [ -x "$bin" ] && "$bin" --version 2>/dev/null | head -1
}
R0=$(pgrep -f '[g]ufo[^ ]* serve.*--tp-rank 0' | head -1)
R1=$($SSH "pgrep -f '[g]ufo[^ ]* serve.*--tp-rank 1' | head -1" < /dev/null)
[ -n "$R0" ] && [ -n "$R1" ] || { echo "need both serve processes (rank 0 '$R0', rank 1 '$R1')" >&2; exit 2; }
curl -s -m 4 "http://127.0.0.1:$PORT/ready" | grep -q '"ready"' || { echo "the model is not ready on $PORT" >&2; exit 2; }

# The fixed prompt, cold the first time after a load: that run only fills the
# RAM cache. A minute idle lets the package cool the same way before every
# measured run, whether a load or other checks came before it.
"$Q" decode $PORT > "$W/warm.json" 2>&1
sleep 60
SECS=70
( bash -c "$SAMPLER" > "$W/r0.txt" 2>&1 ) &
( $SSH "SECS=$SECS bash -c $(printf '%q' "$SAMPLER")" < /dev/null > "$W/r1.txt" 2>&1 ) &
sleep 2
T0=$(date +%s.%N)
"$Q" decode $PORT > "$W/decode.json" 2>&1 &
RP=$!
sleep 14
"$Q" threads "$R0" 5 > "$W/threads-r0.json" 2>&1 &
$SSH "python3 - threads $R1 5" < "$Q" > "$W/threads-r1.json" 2>&1 &
wait "$RP"
wait
: > "$W/prefill.jsonl"
for s in $SEEDS; do "$Q" prefill $PORT "$s" >> "$W/prefill.jsonl" 2>&1; done

python3 - "$W" "$T0" "$LABEL" \
  "$(unit_version)" <<'PY' 2>&1 | tee "$EV/power-$LABEL.txt"
import json, statistics, sys
w, t0, label, version = sys.argv[1], float(sys.argv[2]), sys.argv[3], sys.argv[4]
load = lambda name: json.load(open(f"{w}/{name}"))
dec = load("decode.json")
print(f"power sample {label}: binary {version}")
print(f"decode: {dec['tok_s']} tok/s, {dec['tokens']} tokens in {dec['cycles']} cycles "
      f"(cycle median {dec['cycle_p50']} ms, slowest {dec['cycle_max']} ms), output {dec['sha']}")
for rank in ("r0", "r1"):
    rows = []
    for line in open(f"{w}/{rank}.txt"):
        p = line.split()
        if len(p) == 5:
            try:
                rows.append((float(p[0]), float(p[1]), float(p[2]), float(p[3] or 0), float(p[4])))
            except ValueError:
                pass
    mid = [r for r in rows if t0 + dec["ttft_s"] + 1 <= r[0] <= t0 + dec["total_s"]]
    before = [r for r in rows if r[0] < t0 + 1]
    if not mid:
        print(f"{rank}: no samples inside the decode ({len(rows)} read)"); continue
    start = before[-1] if before else mid[0]
    th = load(f"threads-{rank}.json")
    busy = [f"{t['pct']}% {t['name']} on cpu {t['cpu']}" for t in th["top"] if t["pct"] >= 5]
    print(f"{rank} under decode: SoC {statistics.median(r[1] for r in mid):.1f} W (max {max(r[1] for r in mid):.1f}); "
          f"GPU {statistics.median(r[2] for r in mid):.0f} C (max {max(r[2] for r in mid):.0f}), {start[2]:.0f} C before; "
          f"CPU {statistics.median(r[3] for r in mid):.0f} C (max {max(r[3] for r in mid):.0f}); "
          f"CPU use of the serve process {th['cpu_total_pct']:.0f}%: {'; '.join(busy) or 'no thread at 5% or more'}")
pre = [json.loads(x) for x in open(f"{w}/prefill.jsonl") if x.startswith("{")]
print("prefill: " + ", ".join(f"{r['prefill_tps']} tok/s ({r['prompt_tokens']} tokens)" for r in pre))
PY
rm -rf "$W"
