#!/usr/bin/env bash
# Drill of the model swap on the real pair, for whichever model is the
# default: the other model through the swap command, the conflict between
# the units, pair-router, the failure path, and recovery from a lost rank.
# It ends with the default model in residence and verified, whatever happens
# (EXIT trap).
#
# Every step but the first takes the model in residence away for a while
# (about 15 minutes for all of them), so run it in a quiet period. The
# production router keeps running and is told of each swap; the router step
# runs a second router on 15110 with a short idle time. Run detached:
#   systemd-run --unit=pair-drill --setenv=HOME=/root \
#     /bin/bash scripts/pair-drill.sh TAG [STEP...]
# Steps (default: all):
#   other     swap to the other model with pair-residency.sh; verify it
#             (smoke 7/7, its three gold hashes)
#   conflict  systemctl start the default's unit while the other is active:
#             the conflict stops the other (declared on both units); verify
#             the default
#   router    through the drill router: a request for the other model waits
#             through the swap and is served, a stream too; the pair returns
#             to the default after the idle time
#   fallback  the failure path: a swap to a unit that never serves ends with
#             the default back and exit status 1
#   rankloss  SIGKILL on rank 1 of the default's pair: the guardian restarts
#             it; the kernel log, the link and the kernel baseline are checked
set -u
set -o pipefail
export HOME=/root
. /root/strix-dual-exp/scripts/env.sh
S=/root/strix-dual-exp/scripts
EV=/root/strix-dual-exp/evidence/ds41-probe
TAG=${1:?tag}; shift
STEPS=("$@"); [ ${#STEPS[@]} -gt 0 ] || STEPS=(other conflict router fallback rankloss)
R=$S/pair-residency.sh
DEF=$("$R" default 2>/dev/null || echo qwen)
OTH=$("$R" other "$DEF")
ROUTER_PORT=15110
DUMMY=pair-drill-dummy.service
mkdir -p "$EV"
LOG=$EV/drill-$TAG.log
log() { echo "[$(date '+%F %T%z')] $*" | tee -a "$LOG"; }
rc=0
note() { if [ "$1" = 0 ]; then log "PASS $2"; else log "FAIL $2 (rc=$1)"; rc=1; fi; }
have() { local s; for s in "${STEPS[@]}"; do [ "$s" = "$1" ] && return 0; done; return 1; }
unit_of() { "$R" unit "$1"; }
port_of() { "$R" port "$1"; }
model_of() { "$R" model "$1"; }
resident() { "$R" status 2>/dev/null | sed -n 's/^resident: //p'; }
verify() { # KEY NAME
  "$S/prod-verify.sh" "$TAG-$2" "$1" > "$EV/drill-$TAG-verify-$2.txt" 2>&1
  note $? "$1 verified after the $2 step"
  grep -E 'smoke:|FAIL|ERROR' "$EV/drill-$TAG-verify-$2.txt" | head -4 | cut -c1-160 | tee -a "$LOG"
}
accepted() { # cycles the default's guardian has accepted so far
  grep -c 'cycle [0-9]*: accepted' "$S/../evidence/serve-guardian$( [ "$DEF" = qwen ] && echo '' || echo "-$DEF").log" 2>/dev/null || true
}

ROUTER_PID=""
cleanup() {
  # Back to the default model and prove it, whatever ended the script.
  local status=$? verify_rc
  trap - EXIT
  [ -z "$ROUTER_PID" ] || kill "$ROUTER_PID" 2>/dev/null
  systemctl stop "$DUMMY" 2>/dev/null
  if [ "$(resident)" != "$DEF" ]; then
    "$R" "$DEF" 2>&1 | tail -3 | tee -a "$LOG"
  fi
  "$S/prod-verify.sh" "$TAG" > "$EV/drill-$TAG-final.txt" 2>&1; verify_rc=$?
  tail -4 "$EV/drill-$TAG-final.txt" | tee -a "$LOG"
  note "$verify_rc" "the default model verified after the drill"
  if [ "$rc" = 0 ]; then log "DRILL PASS: $TAG ($DEF the default)"; else log "DRILL FAILED: $TAG (status=$status)"; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

chat() { # PORT MODEL MAX_TOKENS: "<status> in <s>: '<text>'"
  python3 - "$@" <<'PY'
import json, sys, time, urllib.error, urllib.request
port, model, max_tokens = sys.argv[1], sys.argv[2], int(sys.argv[3])
body = {"model": model, "max_tokens": max_tokens, "temperature": 0, "seed": 7,
        "messages": [{"role": "user", "content": "What is 6*7? Reply with only the number."}]}
started = time.time()
try:
    with urllib.request.urlopen(urllib.request.Request(
            f"http://127.0.0.1:{port}/v1/chat/completions", data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json"}), timeout=1800) as resp:
        out = json.load(resp)
    text = (out["choices"][0]["message"].get("content") or "")[:60]
    print(f"{resp.status} in {time.time() - started:.1f}s: {text!r}")
except urllib.error.HTTPError as error:
    print(f"{error.code} in {time.time() - started:.1f}s: {error.read()[:160].decode(errors='replace')!r}")
except Exception as error:
    print(f"0 in {time.time() - started:.1f}s: {type(error).__name__}: {error}")
PY
}
expect_chat() { # NAME PORT MODEL
  local out; out=$(chat "$2" "$3" 16)
  log "  $1: $out"
  [[ "$out" == 200\ in* ]]; note $? "$1"
}
router_json() { # FIELD of the drill router's /pair/status
  curl -s -m 5 "http://127.0.0.1:$ROUTER_PORT/pair/status" \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1" 2>/dev/null
}
wait_router_resident() { # KEY LIMIT_S
  local t=0
  while [ "$t" -lt "$2" ]; do
    [ "$(router_json resident)" = "$1" ] && return 0
    sleep 3; t=$((t + 3))
  done
  return 1
}

log "drill $TAG: $DEF is the default, $OTH the other model; steps ${STEPS[*]}"
[ "$(resident)" = "$DEF" ] || { log "PREFLIGHT: $DEF is not in residence; run $R "$DEF" first"; exit 1; }
[ "$(port_of qwen)" != "$ROUTER_PORT" ] && [ "$(port_of ds41)" != "$ROUTER_PORT" ] || {
  log "PREFLIGHT: the drill router's port is a model's"; exit 1; }
"$R" status 2>/dev/null | tee -a "$LOG"

if have other; then
  log "other: swap -> $OTH with pair-residency.sh"
  s=$(date +%s)
  "$R" "$OTH" 2>&1 | tee -a "$LOG" | tail -3
  note "${PIPESTATUS[0]}" "swap -> $OTH"
  log "  took $(( $(date +%s) - s )) s; $(systemctl show "$(unit_of "$OTH")" -p NRestarts -p ActiveState --no-pager | tr '\n' ' ')"
  if systemctl is-active --quiet "$(unit_of "$DEF")"; then
    note 1 "$(unit_of "$DEF") is active while $OTH is up"
  else
    log "  $(unit_of "$DEF") inactive"
  fi
  verify "$OTH" other
fi

if have conflict; then
  log "conflict: systemctl start $(unit_of "$DEF") while $(unit_of "$OTH") is active"
  s=$(date +%s)
  systemctl start "$(unit_of "$DEF")"
  for t in $(seq 1 30); do systemctl is-active --quiet "$(unit_of "$OTH")" || break; sleep 2; done
  if systemctl is-active --quiet "$(unit_of "$OTH")"; then
    note 1 "$(unit_of "$OTH") still active after starting $(unit_of "$DEF")"
  else
    log "  $(unit_of "$OTH") stopped by the conflict"
  fi
  "$R" "$DEF" 2>&1 | tail -2 | tee -a "$LOG"
  note "${PIPESTATUS[0]}" "$DEF in residence again"
  log "  took $(( $(date +%s) - s )) s"
  verify "$DEF" conflict
fi

if have router; then
  log "router: a drill router on $ROUTER_PORT (idle 60 s); the production router keeps running"
  PAIR_ROUTER_PORT=$ROUTER_PORT PAIR_ROUTER_IDLE_S=60 PAIR_ROUTER_MAX_RESIDENCY_S=0 \
    nohup python3 "$S/pair-router.py" > "$EV/drill-$TAG-router.log" 2>&1 < /dev/null &
  ROUTER_PID=$!
  for t in $(seq 1 20); do curl -s -m 2 "http://127.0.0.1:$ROUTER_PORT/pair/status" | grep -q resident && break; sleep 1; done
  log "  the drill router sees: resident=$(router_json resident), default=$(router_json policy | sed -n 's/.*default.: *\([a-z0-9]*\).*/\1/p')"
  expect_chat "$DEF through the drill router (no swap)" "$ROUTER_PORT" "$(model_of "$DEF")"
  log "  a $OTH request waits through the swap"
  expect_chat "$OTH through the drill router (after a swap)" "$ROUTER_PORT" "$(model_of "$OTH")"
  [ "$(router_json resident)" = "$OTH" ]; note $? "drill router: $OTH in residence"
  log "  a streamed $OTH request through the drill router"
  curl -s -N -m 300 "http://127.0.0.1:$ROUTER_PORT/v1/chat/completions" -H 'Content-Type: application/json' \
    -d "{\"model\":\"$(model_of "$OTH")\",\"stream\":true,\"max_tokens\":40,\"messages\":[{\"role\":\"user\",\"content\":\"Count from one to five.\"}]}" \
    > "$EV/drill-$TAG-stream.txt" 2>&1
  printf '  stream: %s chunks, done=%s\n' "$(grep -c '^data: {' "$EV/drill-$TAG-stream.txt")" \
    "$(grep -c 'data: \[DONE\]' "$EV/drill-$TAG-stream.txt")" | tee -a "$LOG"
  [ "$(grep -c 'data: \[DONE\]' "$EV/drill-$TAG-stream.txt")" = 1 ]; note $? "stream through the drill router"
  log "  waiting for the idle return (60 s, then the swap)"
  s=$(date +%s)
  wait_router_resident "$DEF" 200; note $? "drill router: back to $DEF after the idle time"
  log "  took $(( $(date +%s) - s )) s; history: $(curl -s -m 5 "http://127.0.0.1:$ROUTER_PORT/pair/status" \
    | python3 -c 'import json,sys; print([(h["from"], h["to"], h["reason"], h["seconds"], h["ok"]) for h in json.load(sys.stdin)["history"]])')" \
    | tee -a "$LOG"
  kill "$ROUTER_PID" 2>/dev/null; wait "$ROUTER_PID" 2>/dev/null; ROUTER_PID=""
  verify "$DEF" router
fi

if have fallback; then
  log "fallback: a swap to a unit that never serves $(port_of "$OTH") (READY_S 45)"
  systemd-run --quiet --unit="${DUMMY%.service}" -p Restart=no /bin/sleep 600 2>&1 | tee -a "$LOG"
  s=$(date +%s)
  env "PAIR_UNIT_${OTH^^}=$DUMMY" READY_S=45 "$R" "$OTH" 2>&1 | tee -a "$LOG" | tail -4
  [ "${PIPESTATUS[0]}" = 1 ]; note $? "the swap to the dummy failed with exit 1 ($DEF restored)"
  log "  took $(( $(date +%s) - s )) s"
  systemctl stop "$DUMMY" 2>/dev/null
  verify "$DEF" fallback
fi

if have rankloss; then
  log "rankloss: SIGKILL on rank 1 of $DEF, on the peer"
  [ "$(resident)" = "$DEF" ] || { log "  $DEF is not in residence first; swapping"; "$R" "$DEF" 2>&1 | tail -2 | tee -a "$LOG"; }
  before=$(accepted)
  kernel_before=$(dmesg | grep -cE 'timeout reading config|deactivation failed')
  log "  guardian cycles accepted so far: ${before:-0}; kernel thunderbolt error lines: $kernel_before"
  ssh -o BatchMode=yes -o ConnectTimeout=6 root@$HOST_B "pkill -9 -f '$("$R" pattern "$DEF")'" \
    && log "  rank 1 killed at $(date +%T)" || note 1 "killing rank 1 on the peer"
  s=$(date +%s)
  recovered=1
  while [ $(( $(date +%s) - s )) -lt 420 ]; do
    if [ "$(resident)" = "$DEF" ] && [ "$(accepted)" -gt "${before:-0}" ]; then recovered=0; break; fi
    sleep 5
  done
  note "$recovered" "$DEF recovered from the lost rank"
  log "  took $(( $(date +%s) - s )) s; guardian: $(tail -3 "$S/../evidence/serve-guardian$( [ "$DEF" = qwen ] && echo '' || echo "-$DEF").log" | cut -c1-150 | tr '\n' '|')"
  log "  rank 0 said: $(grep -rhoE 'tp_pair_lost[^"]*"[^"]*"' "$S/../evidence/serve-guardian$( [ "$DEF" = qwen ] && echo '' || echo "-$DEF")"/crash-*/r0-c*.log 2>/dev/null | tail -1 | cut -c1-160)"
  kernel_after=$(dmesg | grep -cE 'timeout reading config|deactivation failed')
  [ "$kernel_after" = "$kernel_before" ]; note $? "no thunderbolt error in the kernel log ($kernel_before before, $kernel_after after)"
  ping -c 2 -W 2 "$TBNET_BASE.2" >/dev/null 2>&1; note $? "the peer answers on the tbnet address"
  "$S/check-kernel-baseline.sh" > "$EV/drill-$TAG-baseline.txt" 2>&1
  note $? "kernel baseline after the lost rank: $(tail -1 "$EV/drill-$TAG-baseline.txt" | cut -c1-110)"
  verify "$DEF" rankloss
fi
exit "$rc"
