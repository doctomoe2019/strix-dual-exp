#!/usr/bin/env bash
# End-of-window proof that production is back and good: the gufo-prod unit
# answers 15003, the smoke suite passes and the three gold contents hash to
# the values recorded at the 0.45.0 cutover. Run after every parked window
# (ds41-window.sh restores production itself; this checks what it restored).
#
# Usage: prod-verify.sh [TAG]   (TAG names the evidence directory)
set -u
set -o pipefail
. /root/strix-dual-exp/scripts/env.sh
S=/root/strix-dual-exp/scripts
TAG=${1:-check}
OUT=/root/strix-dual-exp/evidence/ds41-probe/prod-verify-$TAG
# The battery appends to its file, and the gold check wants exactly three
# rows: a rerun with the same tag starts from this run's files alone.
rm -rf "$OUT/gold.jsonl" "$OUT/gold.jsonl.manifest.json" "$OUT/gold.log" \
  "$OUT/smoke" "$OUT/smoke.txt"
mkdir -p "$OUT"
rc=0

echo "unit: $(systemctl is-active gufo-prod)   /ready: $(curl -sS -m 4 http://127.0.0.1:15003/ready)" || rc=1
grep -q 'gufo-prod.service' "/proc/$(systemctl show gufo-prod -p MainPID --value)/cgroup" 2>/dev/null || rc=1

python3 "$S/main-probe-smoke.py" --port 15003 --out "$OUT/smoke" 2>&1 \
  | sed 's/\x1b\[[0-9;]*m//g' | tee "$OUT/smoke.txt" | tail -1
grep -q 'smoke: 7/7 passed' "$OUT/smoke.txt" || rc=1

python3 "$S/perf-battery-common.py" --arm BF16 --replicate 1 --port 15003 --sections r1,r2 \
  --host-b "$HOST_B" --out "$OUT/gold.jsonl" > "$OUT/gold.log" 2>&1 || rc=1
python3 - "$OUT/gold.jsonl" <<'PY' || rc=1
import json, sys
expected = {
    "r1-0": "6010c139b52f76b7ac0eb8b1864f6ed6298ada804be07ce77e12a46628776373",
    "r1-1": "9a2cafecc3673bf01df9b13ecf238f9be40ea54c170113d308317c15aab86d84",
    "r2-0": "1785d6b547a6aeb9c3fea7bef3ee1a3440ebf36659a225936d5dab82f845f7ae",
}
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
bad = 0
for rid, want in expected.items():
    row = next((r for r in rows if r.get("id") == rid), None)
    ok = bool(row) and row.get("content_sha256") == want and not row.get("error")
    bad += not ok
    print(f"gold {rid}: {'PASS' if ok else 'FAIL'} {row.get('content_sha256') if row else 'missing'}")
raise SystemExit(1 if bad or len(rows) != 3 else 0)
PY

if [ "$rc" = 0 ]; then echo "PRODUCTION VERIFIED: $OUT"; else echo "PRODUCTION VERIFY FAILED: see $OUT"; fi
exit "$rc"
