#!/usr/bin/env bash
# Drill of the model swap on the real pair: gufo-ds41 as a supervised unit,
# the residency command, and pair-router on its port. It ends with Qwen in
# residence and production verified, whatever happens (EXIT trap).
#
# Before running: install scripts/gufo-ds41.service and its binary drop-in
# (SERVE_BIN = the patched output) and daemon-reload. Production is served by
# gufo-prod and ready. pair-router.service is not running (the drill starts
# the router itself, with a short idle time). Run detached:
#   systemd-run --unit=pair-drill --setenv=HOME=/root \
#     /bin/bash scripts/pair-drill.sh TAG [STEP...]
# Steps (default: all):
#   unit      swap qwen -> ds41 with pair-residency.sh; smoke 7/7 and the
#             sampled matrix on 15005 (the unit serves the patched binary)
#   conflict  systemctl start gufo-prod while ds41 is active: the conflict
#             stops gufo-ds41 (declared on both units); production verifies
#   router    through pair-router (port 15010, idle 60 s for the drill): a
#             DeepSeek request waits through the swap and is served, a stream
#             too; the pair returns to Qwen after the idle time; a Qwen
#             request is served at once
#   fallback  the failure path: a swap to a unit that never serves ends with
#             Qwen back and exit status 1
set -u
set -o pipefail
export HOME=/root
. /root/strix-dual-exp/scripts/env.sh
S=/root/strix-dual-exp/scripts
EV=/root/strix-dual-exp/evidence/ds41-probe
TAG=${1:?tag}; shift
STEPS=("$@"); [ ${#STEPS[@]} -gt 0 ] || STEPS=(unit conflict router fallback)
QWEN=Qwen3.8-Flash-Next
DS41=DeepSeek-V4.1-Flash-1214
ROUTER_PORT=15010
DUMMY=gufo-ds41-drill-dummy.service
mkdir -p "$EV"
LOG=$EV/drill-$TAG.log
log() { echo "[$(date '+%F %T%z')] $*" | tee -a "$LOG"; }
rc=0
note() { if [ "$1" = 0 ]; then log "PASS $2"; else log "FAIL $2 (rc=$1)"; rc=1; fi; }
t0=$(date +%s)
have() { local s; for s in "${STEPS[@]}"; do [ "$s" = "$1" ] && return 0; done; return 1; }

ROUTER_PID=""
cleanup() {
  local status=$? verify
  trap - EXIT
  [ -z "$ROUTER_PID" ] || kill "$ROUTER_PID" 2>/dev/null
  systemctl stop "$DUMMY" 2>/dev/null
  "$S/pair-residency.sh" qwen 2>&1 | tail -3 | tee -a "$LOG"
  "$S/prod-verify.sh" "$TAG" > "$EV/drill-$TAG-final.txt" 2>&1; verify=$?
  tail -4 "$EV/drill-$TAG-final.txt" | tee -a "$LOG"
  note "$verify" "production verify after the drill"
  if [ "$rc" = 0 ]; then log "DRILL PASS: $TAG ($(( $(date +%s) - t0 )) s)"; else log "DRILL FAILED: $TAG (status=$status)"; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

chat() { # PORT MODEL MAX_TOKENS [EXTRA JSON]: "<status> in <s>: '<text>'"
  python3 - "$@" <<'PY'
import json, sys, time, urllib.error, urllib.request
port, model, max_tokens = sys.argv[1], sys.argv[2], int(sys.argv[3])
body = {"model": model, "max_tokens": max_tokens, "seed": 7,
        "messages": [{"role": "user", "content": "Name a color and say in a few words why you chose it."}]}
if len(sys.argv) > 4 and sys.argv[4]:
    body.update(json.loads(sys.argv[4]))
started = time.time()
try:
    with urllib.request.urlopen(urllib.request.Request(
            f"http://127.0.0.1:{port}/v1/chat/completions", data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json"}), timeout=900) as resp:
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
  local out; out=$(chat "$2" "$3" 48)
  log "  $1: $out"
  [[ "$out" == 200\ in* ]]; note $? "$1"
}
router_json() { # FIELD of /pair/status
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

log "drill $TAG: steps ${STEPS[*]}"
systemctl is-active --quiet gufo-prod || { log "production is not active"; exit 1; }
systemctl is-active --quiet pair-router 2>/dev/null && { log "pair-router is running; stop it first"; exit 1; }
[ "$(systemctl cat gufo-ds41 2>/dev/null | grep -c 'SERVE_BIN=')" = 1 ] \
  || { log "gufo-ds41.service is not installed with its binary drop-in"; exit 1; }
"$S/pair-residency.sh" status 2>&1 | tee -a "$LOG"
[ "$("$S/pair-residency.sh" status 2>/dev/null | sed -n 's/^resident: //p')" = qwen ] \
  || { log "qwen is not in residence; run $S/pair-residency.sh qwen first"; exit 1; }

if have unit; then
  log "unit: swap -> ds41 (pair-residency.sh)"
  s=$(date +%s)
  "$S/pair-residency.sh" ds41 2>&1 | tee -a "$LOG" | tail -4; note "${PIPESTATUS[0]}" "swap -> ds41"
  log "  took $(( $(date +%s) - s )) s"
  systemctl show gufo-ds41 -p NRestarts -p ActiveState --no-pager | tr '\n' ' ' | tee -a "$LOG"; echo
  tail -4 "$S/../evidence/serve-guardian-ds41.log" 2>/dev/null | cut -c1-170 | tee -a "$LOG"
  if systemctl is-active --quiet gufo-prod; then note 1 "gufo-prod is inactive while ds41 is up"; else log "  gufo-prod inactive"; fi
  python3 "$S/main-probe-smoke.py" --port 15005 --model "$DS41" --reasoning-effort none \
    --out "$EV/drill-$TAG-smoke" 2>&1 | sed 's/\x1b\[[0-9;]*m//g' > "$EV/drill-$TAG-smoke.txt"
  grep -E 'FAIL|smoke:' "$EV/drill-$TAG-smoke.txt" | tee -a "$LOG"
  grep -q 'smoke: 7/7 passed' "$EV/drill-$TAG-smoke.txt"; note $? "smoke on the ds41 unit"
  python3 "$S/ds41-sample-matrix.py" --port 15005 --seeds 1 --expect patched \
    --out "$EV/drill-$TAG-matrix.jsonl" > "$EV/drill-$TAG-matrix.txt" 2>&1
  tail -2 "$EV/drill-$TAG-matrix.txt" | tee -a "$LOG"; note "${PIPESTATUS[0]}" "sampled matrix on the ds41 unit"
fi

if have conflict; then
  log "conflict: systemctl start gufo-prod while gufo-ds41 is active"
  s=$(date +%s)
  systemctl start gufo-prod
  for t in $(seq 1 30); do systemctl is-active --quiet gufo-ds41 || break; sleep 2; done
  systemctl is-active --quiet gufo-ds41 && note 1 "gufo-ds41 still active after starting gufo-prod" \
    || log "  gufo-ds41 stopped by the conflict"
  "$S/pair-residency.sh" qwen 2>&1 | tail -2 | tee -a "$LOG"; note "${PIPESTATUS[0]}" "qwen in residence again"
  log "  took $(( $(date +%s) - s )) s"
  "$S/prod-verify.sh" "$TAG-conflict" > "$EV/drill-$TAG-verify-conflict.txt" 2>&1
  note $? "production verify after the conflict step"
fi

if have router; then
  log "router: pair-router on $ROUTER_PORT (idle 60 s for the drill)"
  PAIR_ROUTER_PORT=$ROUTER_PORT PAIR_ROUTER_IDLE_S=60 PAIR_ROUTER_MAX_RESIDENCY_S=0 \
    nohup python3 "$S/pair-router.py" > "$EV/drill-$TAG-router.log" 2>&1 < /dev/null &
  ROUTER_PID=$!
  for t in $(seq 1 20); do curl -s -m 2 "http://127.0.0.1:$ROUTER_PORT/pair/status" | grep -q resident && break; sleep 1; done
  curl -s -m 5 "http://127.0.0.1:$ROUTER_PORT/v1/models" | python3 -c '
import json, sys
print("  models:", {m["id"]: m["x_gufo_pair"].get("state") for m in json.load(sys.stdin)["data"] if "state" in m["x_gufo_pair"]})' \
    | tee -a "$LOG"
  log "  the router sees: resident=$(router_json resident)"
  expect_chat "qwen through the router (no swap)" "$ROUTER_PORT" "$QWEN"
  log "  a DeepSeek request waits through the swap"
  expect_chat "ds41 through the router (after a swap)" "$ROUTER_PORT" "$DS41"
  [ "$(router_json resident)" = ds41 ]; note $? "router: ds41 in residence"
  log "  a streamed DeepSeek request through the router"
  curl -s -N -m 300 "http://127.0.0.1:$ROUTER_PORT/v1/chat/completions" -H 'Content-Type: application/json' \
    -d "{\"model\":\"$DS41\",\"stream\":true,\"max_tokens\":40,\"messages\":[{\"role\":\"user\",\"content\":\"Count from one to five.\"}]}" \
    > "$EV/drill-$TAG-stream.txt" 2>&1
  printf '  stream: %s chunks, done=%s\n' "$(grep -c '^data: {' "$EV/drill-$TAG-stream.txt")" \
    "$(grep -c 'data: \[DONE\]' "$EV/drill-$TAG-stream.txt")" | tee -a "$LOG"
  [ "$(grep -c 'data: \[DONE\]' "$EV/drill-$TAG-stream.txt")" = 1 ]; note $? "stream through the router"
  log "  waiting for the idle return (60 s, then the swap)"
  s=$(date +%s)
  wait_router_resident qwen 200; note $? "router: back to qwen after the idle time"
  log "  took $(( $(date +%s) - s )) s; history: $(curl -s -m 5 "http://127.0.0.1:$ROUTER_PORT/pair/status" \
    | python3 -c 'import json,sys; print([(h["to"], h["reason"], h["seconds"], h["ok"]) for h in json.load(sys.stdin)["history"]])')" \
    | tee -a "$LOG"
  kill "$ROUTER_PID" 2>/dev/null; wait "$ROUTER_PID" 2>/dev/null; ROUTER_PID=""
  "$S/prod-verify.sh" "$TAG-router" > "$EV/drill-$TAG-verify-router.txt" 2>&1
  note $? "production verify after the router step"
fi

if have fallback; then
  log "fallback: swap to a unit that never serves port 15005 (READY_S 45)"
  systemd-run --quiet --unit="${DUMMY%.service}" -p Restart=no /bin/sleep 600 2>&1 | tee -a "$LOG"
  s=$(date +%s)
  PAIR_UNIT_DS41="$DUMMY" READY_S=45 "$S/pair-residency.sh" ds41 2>&1 | tee -a "$LOG" | tail -4
  [ "${PIPESTATUS[0]}" = 1 ]; note $? "swap to the dummy failed with exit 1 (qwen restored)"
  log "  took $(( $(date +%s) - s )) s"
  systemctl stop "$DUMMY" 2>/dev/null
  "$S/prod-verify.sh" "$TAG-fallback" > "$EV/drill-$TAG-verify-fallback.txt" 2>&1
  note $? "production verify after the fallback"
fi
exit "$rc"
