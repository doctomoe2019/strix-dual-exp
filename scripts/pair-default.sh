#!/usr/bin/env bash
# The pair's default model, set in one place and applied everywhere it
# matters:
#   - pair-router's PAIR_ROUTER_DEFAULT (a drop-in): the model the router
#     returns to after the idle time, and the one every other script reads
#     the default from (pair-residency.sh default);
#   - which unit starts at boot (enabled) and which does not (disabled);
#   - the model in residence now.
# The other model stays available on request through the router. Idempotent;
# `pair-default.sh qwen` is the way back.
#
# Usage: pair-default.sh ds41|qwen|status
#   DRY_RUN=1   print what would change and change nothing
# The switch itself needs no swap when the model is already in residence.
# A router restart (about a second) waits for requests in flight to finish,
# for up to 60 s.
set -u
set -o pipefail
export HOME=/root
. /root/strix-dual-exp/scripts/env.sh
S=/root/strix-dual-exp/scripts
LOG=/root/strix-dual-exp/evidence/pair-default.log
DROPIN_DIR=/etc/systemd/system/pair-router.service.d
DROPIN=$DROPIN_DIR/50-default.conf
ROUTER_PORT=15010
mkdir -p "$DROPIN_DIR" "$(dirname "$LOG")"
log() { echo "[$(date '+%F %T%z')] $*" | tee -a "$LOG"; }
run() { # print and run, unless DRY_RUN
  log "  $*"
  [ "${DRY_RUN:-0}" = 1 ] || "$@"
}
in_flight() {
  curl -s -m 5 "http://127.0.0.1:$ROUTER_PORT/pair/status" \
    | python3 -c 'import json, sys; print(sum(json.load(sys.stdin)["in_flight"].values()))' 2>/dev/null \
    || echo "?"
}

status() {
  local key
  "$S/pair-residency.sh" status 2>/dev/null
  for key in qwen ds41; do
    echo "$key at boot: $(systemctl is-enabled "$("$S/pair-residency.sh" unit "$key")" 2>&1)"
  done
  echo "router: $(systemctl is-active pair-router); drop-in: $([ -f "$DROPIN" ] && grep -o 'PAIR_ROUTER_DEFAULT=[a-z0-9]*' "$DROPIN" || echo none)"
}

key=${1:?ds41|qwen|status}
[ "$key" = status ] && { status; exit 0; }
case "$key" in ds41|qwen) ;; *) echo "usage: $0 ds41|qwen|status" >&2; exit 2 ;; esac
other=$("$S/pair-residency.sh" other "$key")
unit=$("$S/pair-residency.sh" unit "$key")
ounit=$("$S/pair-residency.sh" unit "$other")
was=$("$S/pair-residency.sh" default 2>/dev/null)
log "make $key the default (was $was); $other stays on request through the router"

# 1. The router's default.
if [ -f "$DROPIN" ] && grep -q "^Environment=PAIR_ROUTER_DEFAULT=$key\$" "$DROPIN"; then
  log "  router drop-in already says $key"
else
  printf '# %s: the pair'"'"'s default model is %s, set by scripts/pair-default.sh.\n# Every script reads the default from here (pair-residency.sh default).\n# The way back: pair-default.sh %s.\n[Service]\nEnvironment=PAIR_ROUTER_DEFAULT=%s\n' \
    "$(date +%F)" "$key" "$other" "$key" > "$DROPIN.tmp"
  if [ "${DRY_RUN:-0}" = 1 ]; then
    log "  would install $DROPIN:"; sed 's/^/    /' "$DROPIN.tmp" | tee -a "$LOG"; rm -f "$DROPIN.tmp"
  else
    mv -f "$DROPIN.tmp" "$DROPIN"
    log "  installed $DROPIN"
    systemctl daemon-reload
    if systemctl is-active --quiet pair-router; then
      waited=0
      while [ "$(in_flight)" != 0 ] && [ "$waited" -lt 60 ]; do sleep 3; waited=$((waited + 3)); done
      log "  router restart, after ${waited} s waiting for requests in flight ($(in_flight) left)"
      systemctl restart pair-router
    fi
  fi
fi

# 2. Which unit starts at boot.
if [ "$(systemctl is-enabled "$unit" 2>/dev/null)" != enabled ]; then run systemctl enable "$unit"; fi
if [ "$(systemctl is-enabled "$ounit" 2>/dev/null)" = enabled ]; then run systemctl disable "$ounit"; fi

# 3. The model in residence, verified by the swap command itself.
if [ "$("$S/pair-residency.sh" status 2>/dev/null | sed -n 's/^resident: //p')" != "$key" ]; then
  "$S/pair-residency.sh" "$key" 2>&1 | tail -3 | tee -a "$LOG"
else
  log "  $key is already in residence"
fi

# 4. The proof: the default, with its boot setting (in a dry run the default
# has not changed, so the model is named).
if [ "${DRY_RUN:-0}" = 1 ]; then
  "$S/prod-verify.sh" "default-$key" "$key" 2>&1 | tail -7 | tee -a "$LOG"
else
  "$S/prod-verify.sh" "default-$key" 2>&1 | tail -7 | tee -a "$LOG"
fi
rc=${PIPESTATUS[0]}
[ "$rc" = 0 ] && log "$key is the default" || log "ERROR: the verification of $key as the default failed (rc=$rc)"
exit "$rc"
