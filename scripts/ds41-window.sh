#!/usr/bin/env bash
# Bounded test window for DeepSeek V4.1 Flash (1214, Unsloth UD-Q2_K_XL) on
# the candidate pair: park production, start the pair over the USB4 stream
# with probe-pair-main.sh, run the named checks, then stop the candidate and
# restore production. The EXIT trap does that stop and restore whatever ends
# the script. While the candidate runs, a sampler on each rank writes one line
# a second (temperatures, NVMe reads and latency, memory) to $EV/samples-*.
#
# Usage: ds41-window.sh TAG MODE SESSIONS CONTEXT [CHECK...]
#   TAG     names the rank logs and result files under $EV
#   MODE    dspark (the DSpark drafter) or ar (--speculative off)
#   CHECK   smoke think gold perf warm tg tg-rep pp depth multi wait:N
#           (default: smoke gold). A ds41-depth section may carry a salt for
#           other prompts of the same shape: pp:2, depth:3. wait:N idles N s.
#             smoke  scripts/main-probe-smoke.py, thinking off
#             think  scripts/ds41-think.py: thinking on, streamed, /v1/messages
#             gold   battery r1,r2: content hashes for later parity checks
#             perf   battery canary,d1,p1 (PERF_SECTIONS overrides)
#             rest   sections of scripts/ds41-depth.py
#
# The candidate holds about 106 GiB on each machine of a 120 GiB pool, so
# production cannot run beside it: keep the window short and let it end.
set -u
set -o pipefail
. /root/strix-dual-exp/scripts/env.sh
S=/root/strix-dual-exp/scripts
EV=/root/strix-dual-exp/evidence/ds41-probe
DS_DIR=/models-ds41/deepseek41-q2
NAME=DeepSeek-V4.1-Flash-1214
# The token name stop and restore detect a candidate pair by.
TOKEN=/root/gufo-main-tp.token
PERF_SECTIONS=${PERF_SECTIONS:-canary,d1,p1}

TAG=${1:?tag}; MODE=${2:?dspark|ar}; SESSIONS=${3:?sessions}; CONTEXT=${4:?context}
shift 4
CHECKS=("$@")
[ ${#CHECKS[@]} -gt 0 ] || CHECKS=(smoke gold)

FIRST="$DS_DIR/UD-Q2_K_XL/DeepSeek-V4.1-Flash-1214-UD-Q2_K_XL-00001-of-00007.gguf"
DRAFT="$DS_DIR/DeepSeek-V4.1-Flash-1214-DSpark-draft-Q2K-Q4K.gguf"
MMPROJ="$DS_DIR/mmproj-BF16.gguf"
FILES=("$FIRST" "$DRAFT" "$MMPROJ")
case "$MODE" in
  dspark) SPEC="--speculative dspark --dspark-model $DRAFT" ;;
  ar) SPEC="--speculative off"; unset 'FILES[1]' ;;
  *) echo "MODE must be dspark or ar" >&2; exit 2 ;;
esac

export EV PAIR_PORT=15005 READY_POLLS=600 DS41_MODEL=$NAME
export MAIN_SERVE_ARGS="llm --model $FIRST --mmproj $MMPROJ --context $CONTEXT \
  --sessions $SESSIONS --served-model-name $NAME --cache-ram-bytes 4294967296 \
  --no-download --tp-world-size 2 --tp-token-file $TOKEN --usb4-stream /dev/tbstream0 $SPEC"

mkdir -p "$EV"
LOG="$EV/window-$TAG.log"
log() { echo "[$(date '+%F %T%z')] $*" | tee -a "$LOG"; }

mem_report() {
  awk -v gtt=$(( $(cat /sys/class/drm/card0/device/mem_info_gtt_used 2>/dev/null || echo 0) / 1048576 )) \
    '/MemAvailable/ { printf "gtt_used=%d MiB mem_available=%d MiB", gtt, $2 / 1024 }' /proc/meminfo
}
snapshot() {
  log "memory[$1] rank0: $(mem_report)"
  log "memory[$1] rank1: $(ssh root@$HOST_B "$(declare -f mem_report); mem_report" 2>&1)"
}

# One sampler a second on each rank, as long as the candidate runs.
samplers_start() {
  local r1="/root/ds41-samples-$TAG.csv"
  ssh root@$HOST_B "cat > /root/ds41-sampler.py && rm -f $r1" < "$S/ds41-sampler.py"
  ssh root@$HOST_B "nohup python3 /root/ds41-sampler.py $r1 1 >/dev/null 2>&1 < /dev/null &"
  rm -f "$EV/samples-$TAG-r0.csv"
  nohup python3 "$S/ds41-sampler.py" "$EV/samples-$TAG-r0.csv" 1 >/dev/null 2>&1 < /dev/null &
}
samplers_stop() {
  # The bracket keeps each pkill from matching the shell that runs it.
  pkill -f "[d]s41-sampler.py $EV/samples-" 2>/dev/null
  ssh root@$HOST_B 'pkill -f "[d]s41-sampler.py"' 2>/dev/null
  sleep 1
  scp -q "root@$HOST_B:/root/ds41-samples-$TAG.csv" "$EV/samples-$TAG-r1.csv" 2>/dev/null \
    && log "samplers stopped; samples in $EV/samples-$TAG-r0.csv and -r1.csv"
}

# The ranks refuse to start on differing files, and a start without them
# would only park production for nothing: check both hosts first.
preflight() {
  local f here there
  for f in "${FILES[@]}"; do
    [ -s "$f" ] || { log "PREFLIGHT ERROR: $f missing on rank 0"; return 1; }
  done
  here=$(cd "$DS_DIR" && find . -name '*.gguf' -printf '%P %s\n' | sort)
  there=$(ssh root@$HOST_B "cd '$DS_DIR' && find . -name '*.gguf' -printf '%P %s\\n' | sort")
  [ -n "$here" ] && [ "$here" = "$there" ] || {
    log "PREFLIGHT ERROR: model files differ between ranks"; return 1; }
  log "preflight: $(echo "$here" | wc -l) model files with the same names and sizes on both ranks"
  [ -c /dev/tbstream0 ] || { log "PREFLIGHT ERROR: /dev/tbstream0 missing"; return 1; }
  [ "$("$S/pair-residency.sh" status 2>/dev/null | sed -n 's/^resident: //p')" \
    = "$("$S/pair-residency.sh" default 2>/dev/null)" ] || {
    log "PREFLIGHT ERROR: the default model is not in residence"; return 1; }
}

candidate_started=0
samplers_started=0
cleanup() {
  local rc=$?
  trap - EXIT
  if [ "$samplers_started" = 1 ]; then samplers_stop; fi
  if [ "$candidate_started" = 1 ]; then
    "$S/probe-pair-main.sh" stop "$TAG" 2>&1 | tee -a "$LOG"
  fi
  if "$S/probe-pair-main.sh" restore 2>&1 | tee -a "$LOG"; then
    log "window $TAG ended rc=$rc; production restored"
  else
    log "WINDOW ERROR: production restore FAILED (rc=$rc); run $S/probe-pair-main.sh restore"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

run() { # CHECK
  local c=$1 sections
  local base=${c%%:*} salt=${c#*:}
  case "$base" in
    smoke)
      log "CHECK smoke (thinking off)"
      timeout 1200 python3 "$S/main-probe-smoke.py" --port "$PAIR_PORT" --model "$NAME" \
        --reasoning-effort none --out "$EV/smoke-$TAG" 2>&1 | tee -a "$LOG" ;;
    think)
      log "CHECK think (thinking on, streamed, /v1/messages)"
      timeout 1200 python3 "$S/ds41-think.py" --port "$PAIR_PORT" \
        --out "$EV/$TAG-think.jsonl" 2>&1 | tee -a "$LOG" ;;
    gold|perf)
      [ "$base" = gold ] && sections=r1,r2 || sections=$PERF_SECTIONS
      log "CHECK $base (battery $sections)"
      timeout 1500 python3 "$S/ds41-battery.py" --arm BF16 --replicate 1 --port "$PAIR_PORT" \
        --sections "$sections" --out "$EV/$TAG-$base.jsonl" 2>&1 | tee -a "$LOG" ;;
    warm|tg|tg-rep|pp|depth|multi|wait)
      log "CHECK $c (ds41-depth)"
      timeout 1500 python3 "$S/ds41-depth.py" --port "$PAIR_PORT" --host-b "$HOST_B" \
        --sections "$c" --out "$EV/$TAG-$base$([ "$base" = "$c" ] || echo "-$salt").jsonl" 2>&1 \
        | tee -a "$LOG" ;;
    *) log "unknown check $c"; return 2 ;;
  esac
  log "CHECK $c rc=${PIPESTATUS[0]}"
}

log "window $TAG: mode=$MODE sessions=$SESSIONS context=$CONTEXT checks=${CHECKS[*]}"
log "serve args: $MAIN_SERVE_ARGS"
preflight || exit 1
"$S/probe-pair-main.sh" status 2>&1 | tee -a "$LOG"

log "PARK production"
"$S/probe-pair-main.sh" park 2>&1 | tee -a "$LOG" || { log "PARK FAILED"; exit 1; }
samplers_started=1
samplers_start
candidate_started=1
if ! "$S/probe-pair-main.sh" start "$TAG" 2>&1 | tee -a "$LOG"; then
  log "START FAILED: see $EV/serve-$TAG-r0.log and serve-$TAG-r1.log"
  exit 1
fi
snapshot loaded

for c in "${CHECKS[@]}"; do
  if ! curl -s -m 5 "http://127.0.0.1:$PAIR_PORT/ready" | grep -q '"ready"'; then
    log "candidate is not ready; skipping the remaining checks"
    break
  fi
  run "$c"
done
snapshot tested

log "rank 0 log, key lines:"
grep -E 'tp_paired|tp_communicator|load_completed|tp_drafter_placement|\[ERROR\]' \
  "$EV/serve-$TAG-r0.log" | tail -20 | cut -c1-240 | tee -a "$LOG"
exit 0
