#!/usr/bin/env bash
# Long-context validation of the DeepSeek unit at the context its drop-in
# sets. It brings the unit up with pair-residency.sh (which parks production),
# checks the greedy gold hashes, runs ds41-long-context.py through
# pair-router, then returns to Qwen and verifies production. The EXIT trap
# returns to Qwen however the script ends. Run detached:
#   systemd-run --unit=ds41-context-window --setenv=HOME=/root \
#     /bin/bash scripts/ds41-long-context.sh TAG [SIZES]
#     SIZES  comma-separated prompt sizes in tokens (default
#            131072,262144,524288; the largest must fit the unit's context)
set -u
set -o pipefail
export HOME=/root
. /root/strix-dual-exp/scripts/env.sh
S=/root/strix-dual-exp/scripts
EV=/root/strix-dual-exp/evidence/ds41-probe
TAG=${1:?tag}
SIZES=${2:-131072,262144,524288}
DS41=DeepSeek-V4.1-Flash-1214
GOLD_REF=$EV/w2-dspark-s4-gold.jsonl
LOG=$EV/window-$TAG.log
OUT=$EV/window-$TAG-out
mkdir -p "$OUT"
rc=0
log() { echo "[$(date '+%F %T%z')] $*" | tee -a "$LOG"; }
note() { if [ "$1" = 0 ]; then log "PASS $2"; else log "FAIL $2 (rc=$1)"; rc=1; fi; }
resident() { "$S/pair-residency.sh" status 2>/dev/null | sed -n 's/^resident: //p'; }

mem_report() {
  awk -v gtt=$(( $(cat /sys/class/drm/card0/device/mem_info_gtt_used 2>/dev/null || echo 0) / 1048576 )) \
    '/MemAvailable/ { printf "gtt_used=%d MiB mem_available=%d MiB", gtt, $2 / 1024 }' /proc/meminfo
}
snapshot() {
  log "memory[$1] rank0: $(mem_report)"
  log "memory[$1] rank1: $(ssh -o BatchMode=yes -o ConnectTimeout=6 root@$HOST_B "$(declare -f mem_report); mem_report" 2>&1)"
}

cleanup() {
  # Back to Qwen and prove it, whatever ended the script.
  local status=$? verify
  trap - EXIT
  if [ "$(resident)" != qwen ]; then
    "$S/pair-residency.sh" qwen 2>&1 | tail -3 | tee -a "$LOG"
  fi
  "$S/prod-verify.sh" "$TAG" > "$OUT/prod-verify.txt" 2>&1; verify=$?
  tail -4 "$OUT/prod-verify.txt" | tee -a "$LOG"
  note "$verify" "production verify after the window"
  if [ "$rc" = 0 ]; then log "WINDOW PASS: $TAG"; else log "WINDOW FAILED: $TAG (status=$status)"; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

largest=$(echo "$SIZES" | tr ',' '\n' | sort -n | tail -1)
context=$(systemctl show gufo-ds41 -p Environment --value | tr ' ' '\n' | sed -n 's/^SERVE_CONTEXT=//p')
log "window $TAG: unit context $context, prompt sizes $SIZES"
curl -s -m 4 http://127.0.0.1:15003/ready | grep -q '"ready"' || { log "PREFLIGHT ERROR: production is not ready"; exit 1; }
systemctl is-active --quiet pair-router || { log "PREFLIGHT ERROR: pair-router is not running"; exit 1; }
[ -n "$context" ] && [ "$context" -ge "$largest" ] || {
  log "PREFLIGHT ERROR: the unit's context ($context) is below the largest size ($largest)"; exit 1; }
ssh -o BatchMode=yes -o ConnectTimeout=6 root@$HOST_B true || { log "PREFLIGHT ERROR: the peer does not answer"; exit 1; }
[ "$(resident)" = qwen ] || { log "PREFLIGHT ERROR: qwen is not in residence"; exit 1; }

s=$(date +%s)
"$S/pair-residency.sh" ds41 2>&1 | tee -a "$LOG" | tail -3
note "${PIPESTATUS[0]}" "swap -> ds41 at context $context"
log "  took $(( $(date +%s) - s )) s"
[ "$(resident)" = ds41 ] || exit 1
log "unit: $(systemctl show gufo-ds41 -p NRestarts -p ActiveState --no-pager | tr '\n' ' ')"
curl -s -m 5 http://127.0.0.1:15005/v1/models | python3 -c '
import json, sys
for m in json.load(sys.stdin)["data"]:
    print("  served:", m.get("id"), "context_length", m.get("context_length"))' | tee -a "$LOG"
snapshot loaded
grep -E 'canary|accepted|ERROR' "$S/../evidence/serve-guardian-ds41.log" 2>/dev/null | tail -4 | cut -c1-170 | tee -a "$LOG"

log "CHECK gold (battery r1,r2 against the hashes of $(basename "$GOLD_REF"))"
timeout 1500 python3 "$S/ds41-battery.py" --arm BF16 --replicate 1 --port 15005 \
  --sections r1,r2 --out "$EV/$TAG-gold.jsonl" > "$OUT/gold.txt" 2>&1
python3 - "$EV/$TAG-gold.jsonl" "$GOLD_REF" <<'PY' 2>&1 | tee -a "$LOG"
import json, sys
load = lambda path: {r["id"]: r for r in map(json.loads, filter(str.strip, open(path)))}
new, ref = load(sys.argv[1]), load(sys.argv[2])
bad = 0
for rid in sorted(ref):
    row = new.get(rid, {})
    ok = row.get("content_sha256") == ref[rid]["content_sha256"] and not row.get("error")
    bad += not ok
    print(f"gold {rid}: {'PASS' if ok else 'FAIL'} "
          f"{str(row.get('content_sha256', 'missing'))[:16]} against {ref[rid]['content_sha256'][:16]}")
raise SystemExit(1 if bad or len(new) != len(ref) else 0)
PY
note "${PIPESTATUS[0]}" "gold hashes at context $context"
snapshot after-gold

log "CHECK long context through pair-router ($SIZES tokens)"
timeout 5400 python3 "$S/ds41-long-context.py" --port 15010 --count-port 15005 --host-b "$HOST_B" \
  --sizes "$SIZES" --out "$EV/$TAG-long-context.jsonl" 2>&1 | tee -a "$LOG" | cut -c1-230
note "${PIPESTATUS[0]}" "long-context requests"
snapshot after-long-context
exits=$(grep -c 'rank0 exited' "$S/../evidence/serve-guardian-ds41.log" 2>/dev/null || true)
log "guardian log: ${exits:-0} rank exit lines in the unit's log so far"
[ "${exits:-0}" = 0 ]; note $? "no rank exit in the unit's log"

s=$(date +%s)
"$S/pair-residency.sh" qwen 2>&1 | tee -a "$LOG" | tail -2
log "  back to qwen took $(( $(date +%s) - s )) s"
exit "$rc"
