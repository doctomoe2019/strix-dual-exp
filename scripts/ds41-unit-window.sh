#!/usr/bin/env bash
# A bounded window on the DeepSeek unit: bring it up with
# pair-residency.sh (which parks the model in residence when it is another),
# run one command against it, then return to the pair's default model and
# verify it. The EXIT trap does that return however the script ends. Run detached:
#   systemd-run --unit=ds41-unit-window --setenv=HOME=/root \
#     /bin/bash scripts/ds41-unit-window.sh TAG CMD [ARG...]
#   GOLD=1   check the greedy gold hashes on the unit before the command
# The command's own output and exit status are the window's.
set -u
set -o pipefail
export HOME=/root
. /root/strix-dual-exp/scripts/env.sh
S=/root/strix-dual-exp/scripts
EV=/root/strix-dual-exp/evidence/ds41-probe
TAG=${1:?tag}; shift
GOLD_REF=$EV/w2-dspark-s4-gold.jsonl
LOG=$EV/window-$TAG.log
OUT=$EV/window-$TAG-out
mkdir -p "$OUT"
rc=0
log() { echo "[$(date '+%F %T%z')] $*" | tee -a "$LOG"; }
note() { if [ "$1" = 0 ]; then log "PASS $2"; else log "FAIL $2 (rc=$1)"; rc=1; fi; }
resident() { "$S/pair-residency.sh" status 2>/dev/null | sed -n 's/^resident: //p'; }
DEFAULT=$("$S/pair-residency.sh" default 2>/dev/null || echo qwen)

cleanup() {
  local status=$? verify
  trap - EXIT
  if [ "$(resident)" != "$DEFAULT" ]; then
    "$S/pair-residency.sh" "$DEFAULT" 2>&1 | tail -3 | tee -a "$LOG"
  fi
  "$S/prod-verify.sh" "$TAG" > "$OUT/prod-verify.txt" 2>&1; verify=$?
  tail -4 "$OUT/prod-verify.txt" | tee -a "$LOG"
  note "$verify" "production verify after the window"
  if [ "$rc" = 0 ]; then log "WINDOW PASS: $TAG"; else log "WINDOW FAILED: $TAG (status=$status)"; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

context=$(systemctl show gufo-ds41 -p Environment --value | tr ' ' '\n' | sed -n 's/^SERVE_CONTEXT=//p')
log "window $TAG: unit context ${context:-unset}; command: $*"
ssh -o BatchMode=yes -o ConnectTimeout=6 root@$HOST_B true || { log "PREFLIGHT ERROR: the peer does not answer"; exit 1; }
[ "$(resident)" = "$DEFAULT" ] || { log "PREFLIGHT ERROR: the default model ($DEFAULT) is not in residence"; exit 1; }

s=$(date +%s)
"$S/pair-residency.sh" ds41 2>&1 | tee -a "$LOG" | tail -3
note "${PIPESTATUS[0]}" "swap -> ds41"
log "  took $(( $(date +%s) - s )) s"
[ "$(resident)" = ds41 ] || exit 1
log "unit: $(systemctl show gufo-ds41 -p NRestarts -p ActiveState --no-pager | tr '\n' ' ')"

if [ "${GOLD:-0}" = 1 ]; then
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
    print(f"gold {rid}: {'PASS' if ok else 'FAIL'}")
raise SystemExit(1 if bad or len(new) != len(ref) else 0)
PY
  note "${PIPESTATUS[0]}" "gold hashes"
fi

s=$(date +%s)
timeout 5400 "$@" 2>&1 | tee -a "$LOG" | cut -c1-230
note "${PIPESTATUS[0]}" "command"
log "  the command took $(( $(date +%s) - s )) s"
exit "$rc"
