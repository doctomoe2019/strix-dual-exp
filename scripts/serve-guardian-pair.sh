#!/usr/bin/env bash
# Serve guardian for either model of the main-line pair (gufo-org main with
# the USB4 stream transport): the cycle is serve-guardian.sh's, unchanged:
# start the TP2 pair, warm the inference path with an unclassified request,
# judge warmed performance, supervise the accepted pair, and on any exit
# start a fresh cycle with a reset retry budget. It is
# serve-guardian-main.sh with the server's command line parameterised, so
# that one script serves gufo-prod (Qwen, MTP) and gufo-ds41 (DeepSeek, the
# DSpark drafter); with SERVE_SPEC unset it builds the arguments
# serve-guardian-main.sh builds. Only the server's command line differs from
# the fork's guardian:
#   - the port and bind address are options of `serve` (the fork read PORT and
#     HOST from the environment);
#   - the pair authenticates with a token FILE (--tp-token-file, the same
#     bytes on both ranks, never on disk: /run is memory), not an inline token;
#   - the tensor exchanges take --usb4-stream. --tp-transport, the bootstrap
#     and control ports and --tp-control-token do not exist;
#   - --prefill-chunk, --draft-vocab, --cache-disk-format and
#     --cache-disk-staging-bytes do not exist either (deprecated or ignored):
#     when set, they are logged once and not passed;
#   - the communicator pins host memory: each rank starts with an unlimited
#     locked-memory limit (over ssh rank 1 would have 8 MiB).
#
# Env: SERVE_BIN, SERVE_MODEL, SERVE_MTP, SERVE_MM_PROJ, SERVE_CONTEXT (65536),
# SERVE_SESSIONS (1), SERVE_PORT (8080), HOST (0.0.0.0), SERVE_BIND_PORT (18515),
# SERVE_TOKEN_FILE (/run/gufo-prod/tp.token), SERVE_USB4_STREAM (/dev/tbstream0),
# SERVE_CANARY_TPS (1900), SERVE_CANARY_TOKENS (8192), SERVE_MAX_RETRIES (3),
# SERVE_CONFIRM (1). Cache: SERVE_CACHE_DISK (a directory on each rank; its
# format is the main-line server's own, not the fork's), SERVE_CACHE_DISK_BYTES,
# SERVE_CACHE_RAM_BYTES. Hosts/tbnet from env.sh (neutral defaults below).
# Speculative decoding, SERVE_SPEC: mtp (the default: --speculative mtp with
# SERVE_MTP), dspark (--speculative dspark with SERVE_DRAFT) or off.
# SERVE_NO_DOWNLOAD=1 adds --no-download; SERVE_EXTRA_ARGS is appended to both
# ranks, word-split.
# systemd units carry no HOME by default; the GGUF digest cache resolves its
# directory through HOME and silently disables itself without it (a full-model
# re-fingerprint on every rank 0 restart).
export HOME="${HOME:-/root}"
_dir=$(dirname "$(readlink -f "$0")")
[ -f "$_dir/env.sh" ] && . "$_dir/env.sh"
: "${HOST_A:=hostA}" "${HOST_B:=hostB}" "${TBNET_BASE:=10.0.0}"
: "${SERVE_BIN:=/root/newbin/gufo}"
: "${SERVE_MODEL:=/models/Qwen3.8-Flash-Next-UD-Q4_K_XL-00001-of-00004.gguf}"
: "${SERVE_MTP:=/models/mtp-Qwen3.8-Flash-Next-shared-Q8_0.gguf}"
: "${SERVE_CONTEXT:=65536}" "${SERVE_SESSIONS:=1}" "${SERVE_PORT:=8080}"
: "${BIND_HOST:=${HOST:-0.0.0.0}}" "${SERVE_BIND_PORT:=18515}"
: "${SERVE_TOKEN_FILE:=/run/gufo-prod/tp.token}"
: "${SERVE_USB4_STREAM:=/dev/tbstream0}"
# Public API model ID override (--served-model-name); empty = the model's
# own name. The canaries send the same ID.
: "${SERVE_MODEL_NAME:=}"
: "${SERVE_CANARY_TPS:=1900}" "${SERVE_CANARY_TOKENS:=8192}"
: "${SERVE_MAX_RETRIES:=3}" "${SERVE_CONFIRM:=1}"
RUN_ID=$(date +%Y%m%d-%H%M%S)
# Each unit keeps its own log and cycle directories (SERVE_LOG_BASE).
LOG_BASE=${SERVE_LOG_BASE:-$_dir/../evidence/serve-guardian}
LOG_DIR="$LOG_BASE/$RUN_ID"
mkdir -p "$LOG_DIR"
LOG="$LOG_BASE.log"

log() { echo "[$(date +%F\ %T)] $*" | tee -a "$LOG"; }

bin_pattern() {
  # grep-safe pattern for "<path>/basename serve" cmdlines.
  local base; base=$(basename "$SERVE_BIN")
  printf '[%s]%s serve' "${base:0:1}" "${base:1}"
}
serve_running() {
  ps aux | grep "$(bin_pattern)" | grep -v grep | head -1
}
remote_serve_running() {
  local pat; pat=$(bin_pattern)
  ssh "$HOST_B" "ps aux | grep '$pat' | grep -v grep | head -1"
}

# The pair's shared secret for one cycle: 32 random bytes in a file only this
# user may read, the same on both ranks. Verified, never logged.
write_token() {
  (umask 077; mkdir -p "$(dirname "$SERVE_TOKEN_FILE")"
   head -c 32 /dev/urandom > "$SERVE_TOKEN_FILE") || return 1
  ssh "$HOST_B" "umask 077; mkdir -p $(dirname "$SERVE_TOKEN_FILE"); cat > $SERVE_TOKEN_FILE && chmod 600 $SERVE_TOKEN_FILE" \
    < "$SERVE_TOKEN_FILE" || return 1
  local here there
  here=$(sha256sum "$SERVE_TOKEN_FILE" | awk '{print $1}')
  there=$(ssh "$HOST_B" "sha256sum $SERVE_TOKEN_FILE" | awk '{print $1}')
  [ -n "$here" ] && [ "$here" = "$there" ]
}
remove_token() {
  rm -f "$SERVE_TOKEN_FILE" 2>/dev/null
  ssh "$HOST_B" "rm -f $SERVE_TOKEN_FILE" 2>/dev/null
}

R0_PID=""
R1_PID=""

# TERM both ranks by PID, wait for exit, escalate to -9. Never touches
# system memory state.
teardown() {
  if [ -n "$R0_PID" ]; then
    kill -TERM "$R0_PID" 2>/dev/null
  fi
  if [ -n "$R1_PID" ]; then
    ssh "$HOST_B" "kill -TERM $R1_PID 2>/dev/null" 2>/dev/null
  fi
  for t in $(seq 1 15); do
    [ -z "$(serve_running)" ] && [ -z "$(remote_serve_running)" ] && break
    sleep 2
  done
  if [ -n "$R0_PID" ] && [ -n "$(serve_running)" ]; then
    kill -9 "$R0_PID" 2>/dev/null
    log "WARNING: rank0 needed SIGKILL"
  fi
  if [ -n "$R1_PID" ] && [ -n "$(remote_serve_running)" ]; then
    ssh "$HOST_B" "kill -9 $R1_PID" 2>/dev/null
    log "WARNING: rank1 needed SIGKILL"
  fi
  R0_PID=""
  R1_PID=""
}
trap 'log "guardian stopping"; teardown; remove_token; exit 0' TERM INT

if [ -n "$(serve_running)" ] || [ -n "$(remote_serve_running)" ]; then
  log "ERROR: a serve is already running on this pair; refusing to double up"
  exit 1
fi
[ -x "$SERVE_BIN" ] || { log "ERROR: SERVE_BIN is not executable here: $SERVE_BIN"; exit 1; }
ssh "$HOST_B" "test -x $SERVE_BIN" || { log "ERROR: SERVE_BIN is missing on $HOST_B: $SERVE_BIN"; exit 1; }
if [ ! -c /dev/tbstream0 ]; then
  log "ERROR: /dev/tbstream0 missing — run scripts/bringup.sh first"
  exit 1
fi
for g in /sys/kernel/config/thunderbolt/stream/*/gufo; do
  if [ -d "$g" ] && [ "$(cat "$g/busy_poll" 2>/dev/null)" != "1" ]; then
    log "ERROR: $g busy_poll=$(cat "$g/busy_poll" 2>/dev/null) (need 1); the heal-watch daemon should repair this — check systemctl status tbstream-heal@0"
    exit 1
  fi
done
if [ -n "$SERVE_CACHE_DISK" ]; then
  mkdir -p "$SERVE_CACHE_DISK"
  ssh "$HOST_B" "mkdir -p $SERVE_CACHE_DISK" || { log "ERROR: cannot create the cache directory on $HOST_B"; exit 1; }
fi
# Options of the fork that the main-line server does not have.
for gone in SERVE_PREFILL_CHUNK SERVE_DRAFT_VOCAB SERVE_CACHE_DISK_STAGING_BYTES; do
  if [ -n "${!gone:-}" ]; then
    log "note: $gone is set but has no effect on the main-line server; not passed"
  fi
done
# Speculative decoding, fixed before the first cycle starts anything.
case "${SERVE_SPEC:-mtp}" in
  mtp) SPEC="--speculative mtp --mtp-model $SERVE_MTP" ;;
  dspark)
    [ -n "$SERVE_DRAFT" ] || { log "ERROR: SERVE_SPEC=dspark needs SERVE_DRAFT"; exit 1; }
    SPEC="--speculative dspark --dspark-model $SERVE_DRAFT" ;;
  off) SPEC="--speculative off" ;;
  *) log "ERROR: SERVE_SPEC must be mtp, dspark or off, not '$SERVE_SPEC'"; exit 1 ;;
esac
log "guardian starting: binary $SERVE_BIN ($("$SERVE_BIN" --version 2>/dev/null | head -1)) stream $SERVE_USB4_STREAM bind $TBNET_BASE.1:$SERVE_BIND_PORT cache ${SERVE_CACHE_DISK:-none} spec ${SERVE_SPEC:-mtp}"

canary() { # $1 log label, $2 warmup flag (1 = unclassified warmup request)
  SERVE_PORT=$SERVE_PORT SERVE_CANARY_TPS=$SERVE_CANARY_TPS \
    SERVE_CANARY_TOKENS=$SERVE_CANARY_TOKENS SERVE_CANARY_LABEL="$1" \
    SERVE_CANARY_WARMUP="$2" SERVE_MODEL_NAME="$SERVE_MODEL_NAME" \
    bash "$_dir/serve-canary.sh"
}

wait_ready() {
  for t in $(seq 1 90); do
    body=$(curl -s -m 5 "http://127.0.0.1:$SERVE_PORT/ready" 2>/dev/null)
    case "$body" in *'"ready"'*) return 0 ;; esac
    sleep 3
  done
  return 1
}

cycle=0
while :; do
  cycle=$((cycle + 1))
  if ! write_token; then
    log "cycle $cycle: ERROR could not write the pair's token on both ranks"
    teardown
    sleep 3
    if [ "$cycle" -ge "$SERVE_MAX_RETRIES" ]; then
      log "giving up after $cycle cycles (logs: $LOG_DIR)"
      exit 1
    fi
    continue
  fi
  # What both ranks share. Rank 1 serves nothing: it runs rank 0's model
  # calls on its half.
  ARGS="llm --model $SERVE_MODEL $SPEC \
    --tp-world-size 2 --tp-token-file $SERVE_TOKEN_FILE \
    --usb4-stream $SERVE_USB4_STREAM \
    --context $SERVE_CONTEXT --sessions $SERVE_SESSIONS"
  [ -n "$SERVE_MODEL_NAME" ] && ARGS="$ARGS --served-model-name $SERVE_MODEL_NAME"
  [ -n "$SERVE_MM_PROJ" ] && ARGS="$ARGS --mmproj $SERVE_MM_PROJ"
  [ -n "$SERVE_CACHE_RAM_BYTES" ] && ARGS="$ARGS --cache-ram-bytes $SERVE_CACHE_RAM_BYTES"
  if [ -n "$SERVE_CACHE_DISK" ]; then
    ARGS="$ARGS --cache-disk $SERVE_CACHE_DISK"
    [ -n "$SERVE_CACHE_DISK_BYTES" ] && ARGS="$ARGS --cache-disk-bytes $SERVE_CACHE_DISK_BYTES"
  fi
  [ -n "${SERVE_NO_DOWNLOAD:-}" ] && ARGS="$ARGS --no-download"
  [ -n "${SERVE_EXTRA_ARGS:-}" ] && ARGS="$ARGS $SERVE_EXTRA_ARGS"

  # Rank 1 first (hostB), then rank 0 here. The log directory must exist on
  # both hosts (rank1's redirect happens remotely).
  ssh "$HOST_B" "mkdir -p $LOG_DIR"
  R1_PID=$(ssh "$HOST_B" "nohup prlimit --memlock=unlimited $SERVE_BIN serve $ARGS \
    --tp-rank 1 --tp-peer $TBNET_BASE.1:$SERVE_BIND_PORT \
    > $LOG_DIR/r1-c$cycle.log 2>&1 < /dev/null & echo \$!")
  sleep 3
  nohup prlimit --memlock=unlimited "$SERVE_BIN" serve --host "$BIND_HOST" \
    --port "$SERVE_PORT" $ARGS --tp-rank 0 \
    --tp-bind "$TBNET_BASE.1:$SERVE_BIND_PORT" \
    > "$LOG_DIR/r0-c$cycle.log" 2>&1 < /dev/null &
  R0_PID=$!

  verdict="ERROR"
  if ! wait_ready; then
    log "cycle $cycle: ERROR server never became ready (logs: $LOG_DIR)"
  else
    if canary warmup 1 >> "$LOG" 2>&1; then
      rc=0
      canary c1 0 >> "$LOG" 2>&1 || rc=$?
      if [ "$rc" -eq 0 ]; then
        verdict="FAST"
      elif [ "$rc" -eq 1 ]; then
        if [ "$SERVE_CONFIRM" = "1" ] && canary c2 0 >> "$LOG" 2>&1; then
          log "cycle $cycle: c1 measured SLOW but confirmation c2 passed — accepting"
          verdict="FAST"
        else
          verdict="SLOW"
        fi
      else
        log "cycle $cycle: canary ERROR (rc=$rc)"
      fi
    else
      log "cycle $cycle: warmup canary ERROR"
    fi
  fi

  if [ "$verdict" = "FAST" ]; then
    log "cycle $cycle: accepted (rank0 pid $R0_PID, rank1 pid $R1_PID, logs: $LOG_DIR); supervising"
    wait "$R0_PID"
    rank0_exit=$?
    # The per-cycle log is overwritten on every restart; preserve the crashed
    # pair's evidence (both rank logs, exit status, kernel tail) before the
    # next cycle reuses the filenames.
    crash="$LOG_DIR/crash-$(date +%Y%m%d-%H%M%S)"
    if mkdir -p "$crash"; then
      cp -a "$LOG_DIR/r0-c$cycle.log" "$crash/" 2>/dev/null || true
      scp -q "$HOST_B:$LOG_DIR/r1-c$cycle.log" "$crash/" 2>/dev/null || true
      {
        echo "time=$(date -Is) binary=$SERVE_BIN rank0_pid=$R0_PID rank1_pid=$R1_PID exit=$rank0_exit"
        dmesg | tail -n 50
      } > "$crash/meta.txt" 2>/dev/null || true
    fi
    log "rank0 exited (exit=$rank0_exit); evidence: $crash; restarting with a fresh retry budget"
    cycle=0
    teardown
    sleep 5
  elif [ "$verdict" = "SLOW" ]; then
    log "cycle $cycle: SLOW after warmup — warmed process below threshold; restarting"
    teardown
  else
    log "cycle $cycle: ERROR path — restarting"
    teardown
  fi

  sleep 3
  if [ "$cycle" -ge "$SERVE_MAX_RETRIES" ]; then
    log "giving up after $cycle cycles (raise SERVE_MAX_RETRIES or investigate; logs: $LOG_DIR)"
    remove_token
    exit 1
  fi
done
