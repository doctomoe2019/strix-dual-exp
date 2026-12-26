#!/usr/bin/env bash
# End-of-window proof that one model of the pair is up and good: its unit is
# active and answers its port with its model name, the smoke suite passes and
# the three gold contents hash to the values recorded for that model (Qwen:
# at the 0.45.0 cutover; DeepSeek: in its first evaluation, unchanged by the
# first-token fix and by the 512K context). Run it after every window.
# Without a model named, the model is the pair's default, and the boot
# setting is checked too: the default's unit enabled, the other's disabled.
#
# Usage: prod-verify.sh [TAG] [qwen|ds41]
set -u
set -o pipefail
. /root/strix-dual-exp/scripts/env.sh
S=/root/strix-dual-exp/scripts
R=$S/pair-residency.sh
TAG=${1:-check}
KEY=${2:-}
[ -n "$KEY" ] || KEY=$("$R" default 2>/dev/null || echo qwen)
case "$KEY" in
  qwen|ds41) ;;
  *) echo "unknown model '$KEY' (qwen or ds41)" >&2; exit 2 ;;
esac
UNIT=$("$R" unit "$KEY"); PORT=$("$R" port "$KEY"); MODEL=$("$R" model "$KEY")
case "$KEY" in
  qwen)
    SMOKE=(python3 "$S/main-probe-smoke.py" --port "$PORT" --out OUTDIR/smoke)
    BATTERY=(python3 "$S/perf-battery-common.py" --arm BF16 --replicate 1 --port "$PORT"
             --sections r1,r2 --host-b "$HOST_B")
    EXPECT="r1-0=6010c139b52f76b7ac0eb8b1864f6ed6298ada804be07ce77e12a46628776373
            r1-1=9a2cafecc3673bf01df9b13ecf238f9be40ea54c170113d308317c15aab86d84
            r2-0=1785d6b547a6aeb9c3fea7bef3ee1a3440ebf36659a225936d5dab82f845f7ae" ;;
  ds41)
    SMOKE=(python3 "$S/main-probe-smoke.py" --port "$PORT" --model "$MODEL"
           --reasoning-effort none --out OUTDIR/smoke)
    BATTERY=(python3 "$S/ds41-battery.py" --arm BF16 --replicate 1 --port "$PORT"
             --sections r1,r2)
    EXPECT="r1-0=f51906043f753552eda96927ab20696d3f404126a943ef9947ab9e5f294662d0
            r1-1=9a2cafecc3673bf01df9b13ecf238f9be40ea54c170113d308317c15aab86d84
            r2-0=d265daf817d3831e206c0edd5c8e8e2c2b4638a58f01da8a982ddafdfd278036" ;;
esac
OUT=/root/strix-dual-exp/evidence/ds41-probe/prod-verify-$TAG-$KEY
# The battery appends to its file, and the gold check wants exactly three
# rows: a rerun with the same tag starts from this run's files alone.
rm -rf "$OUT"
mkdir -p "$OUT"
rc=0

echo "model: $KEY ($MODEL), unit $UNIT $(systemctl is-active "$UNIT"), port $PORT: $(curl -sS -m 5 "http://127.0.0.1:$PORT/ready")" || rc=1
systemctl is-active --quiet "$UNIT" || rc=1
# Answered by a process of that unit, with the model's name.
if [ "$("$R" status 2>/dev/null | sed -n 's/^resident: //p')" = "$KEY" ]; then
  echo "resident: $KEY (unit, cgroup and model name checked)"
else
  echo "ERROR: the model in residence is not $KEY"; rc=1
fi
if [ "$KEY" = "$("$R" default 2>/dev/null)" ]; then
  ounit=$("$R" unit "$("$R" other "$KEY")")
  enabled=$(systemctl is-enabled "$UNIT" 2>/dev/null)
  oenabled=$(systemctl is-enabled "$ounit" 2>/dev/null)
  echo "boot: $UNIT $enabled, $ounit $oenabled ($KEY is the default)"
  [ "$enabled" = enabled ] && [ "$oenabled" != enabled ] || {
    echo "ERROR: the boot setting does not match the default; run $S/pair-default.sh $KEY"; rc=1; }
fi

"${SMOKE[@]/OUTDIR/$OUT}" 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | tee "$OUT/smoke.txt" | tail -1
grep -q 'smoke: 7/7 passed' "$OUT/smoke.txt" || rc=1

"${BATTERY[@]}" --out "$OUT/gold.jsonl" > "$OUT/gold.log" 2>&1 || rc=1
python3 - "$OUT/gold.jsonl" "$EXPECT" <<'PY' || rc=1
import json, sys
expected = dict(pair.split("=") for pair in sys.argv[2].split())
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
bad = 0
for rid, want in expected.items():
    row = next((r for r in rows if r.get("id") == rid), None)
    ok = bool(row) and row.get("content_sha256") == want and not row.get("error")
    bad += not ok
    print(f"gold {rid}: {'PASS' if ok else 'FAIL'} {row.get('content_sha256') if row else 'missing'}")
raise SystemExit(1 if bad or len(rows) != len(expected) else 0)
PY

if [ "$rc" = 0 ]; then echo "$KEY VERIFIED: $OUT"; else echo "$KEY VERIFY FAILED: see $OUT"; fi
exit "$rc"
