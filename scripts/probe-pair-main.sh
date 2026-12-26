#!/usr/bin/env bash
# Candidate-pair window driver for the main-line build (gufo-org main with the
# USB4 stream transport): park the pair, launch the candidate TP=2 pair with
# --usb4-stream on PAIR_PORT, and restore the pair's default model with a
# verified /ready.
#
# The pair holds one model, so parking stops both model units (whichever is
# up), and restore() brings back the default (pair-residency.sh default) and
# checks that whoever answers its port is that model's unit. The candidate
# never serves on a model unit's port.
#
# Usage: probe-pair-main.sh park|restore|status|start [TAG]|stop [TAG]|args
#   BIN              candidate binary inside its nix store output
#                    (default: readlink -f /root/gufo-main/result-main/bin/gufo)
#   PAIR_PORT        default 15005
#   MAIN_CACHE_DIR   the candidate's disk cache on each rank (default
#                    /root/gufo-cache-main); never production's directory
#   MAIN_TOKEN       the pair's token file (default /root/gufo-main-tp.token),
#                    created here and mirrored to the peer with identical bytes
#   MAIN_EXTRA_ARGS  appended to both ranks, word-split
#   MAIN_SERVE_ARGS  when set, the whole `llm ...` argument string for both
#                    ranks (another model on the same pair); it replaces the
#                    Qwen arguments, MAIN_CACHE_DIR and MAIN_EXTRA_ARGS
#   EV               evidence directory (default .../evidence/main-probe)
#   READY_POLLS      start() /ready polls, 3 s apart (default 120)
set -u
. /root/strix-dual-exp/scripts/env.sh
: "${HOST_A:=hostA}" "${HOST_B:=hostB}" "${TBNET_BASE:=10.0.0}"
: "${PAIR_PORT:=15005}" "${MAIN_CACHE_DIR:=/root/gufo-cache-main}"
: "${MAIN_TOKEN:=/root/gufo-main-tp.token}"
: "${MAIN_BIND_PORT:=18515}" "${READY_POLLS:=120}"
: "${EV:=/root/strix-dual-exp/evidence/main-probe}"
BIN="${BIN:-$(readlink -f /root/gufo-main/result-main/bin/gufo 2>/dev/null)}"
MODEL=/models-ple-ab/Qwen3.8-Flash-Next-UD-Q5_K_XL-00001-of-00006.gguf
MTP=/models/mtp-Qwen3.8-Flash-Next-shared-Q8_0.gguf
MMPROJ=/models-ple-ab/mmproj-BF16.gguf
R=/root/strix-dual-exp/scripts/pair-residency.sh
STATE=/tmp/opencode/ple-p3-pair
REMOTE_LOGS=/root/main-probe
# Both model units' ranks and the candidate's have `serve` before `llm`, but
# rank 0 may put --host/--port between them. Match both forms.
SERVE_PAT='gufo[^ ]* serve.*llm'
# The candidate's ranks use the probe token file; the model units use another
# token file. The bracket keeps an ssh carrier shell from matching its own
# command line, and the pattern is independent of the candidate's version.
PAIR_PAT='gufo[^ ]*/bin/gufo.*gufo-main-tp[.]token'
mkdir -p "$EV" "$STATE"

stamp() { date '+%F %T%z'; }
log() { echo "[$(stamp)] $*"; }

pair_here() { pgrep -f "$PAIR_PAT" 2>/dev/null | wc -l; }
pair_there() { ssh root@$HOST_B "pgrep -f '$PAIR_PAT' | wc -l" 2>/dev/null; }
serves_here() { echo $(( $(pgrep -f "$SERVE_PAT" 2>/dev/null | wc -l) + $(pair_here) )); }
serves_there() { echo $(( $(ssh root@$HOST_B "pgrep -f '$SERVE_PAT' | wc -l") + $(pair_there) )); }

park() {
  log "PARK systemctl stop gufo-prod gufo-ds41 (the pair holds one model)"
  systemctl stop gufo-prod gufo-ds41
  local a=1 b=1 t code_p code_d
  for t in $(seq 1 30); do
    a=$(serves_here)
    b=$(serves_there)
    [ "$a" = "0" ] && [ "$b" = "0" ] && break
    sleep 2
  done
  log "park: rankA procs=$a rankB procs=$b"
  code_p=$(curl -s -o /dev/null -w '%{http_code}' -m 3 "http://127.0.0.1:$("$R" port qwen)/ready" || true)
  code_d=$(curl -s -o /dev/null -w '%{http_code}' -m 3 "http://127.0.0.1:$("$R" port ds41)/ready" || true)
  log "park: /ready on the model ports: $code_p $code_d (expected 000 000)"
  [ "$code_p" = "000" ] && [ "$code_d" = "000" ] && [ "$a" = "0" ] && [ "$b" = "0" ] || return 1
}

restore() {
  # A leftover candidate still holds the GPU; no model could load beside it.
  if [ "$(pair_here)" != "0" ] || [ "$(pair_there)" != "0" ]; then
    log "restore: a candidate pair is still running; stopping it first"
    stop || return 1
  fi
  # The default model, brought up and verified by the swap command.
  local default unit port t code body
  default=$("$R" default 2>/dev/null || echo qwen)
  unit=$("$R" unit "$default"); port=$("$R" port "$default")
  log "RESTORE -> $default ($unit on $port)"
  "$R" "$default" 2>&1 | tail -3
  for t in $(seq 1 120); do
    code=$(curl -s -o /dev/null -w '%{http_code}' -m 3 "http://127.0.0.1:$port/ready" || true)
    body=$(curl -s -m 3 "http://127.0.0.1:$port/ready" 2>/dev/null || true)
    if [ "$code" = "200" ]; then
      if systemctl is-active --quiet "$unit" \
         && [ "$("$R" status 2>/dev/null | sed -n 's/^resident: //p')" = "$default" ]; then
        log "restore poll $t: /ready http_code=200 body='$body' responder=$unit (unit, cgroup and model name verified)"
        return 0
      fi
      log "ERROR restore: $port answers 200 but NOT from the $unit unit; run: $0 stop"
      return 1
    fi
    sleep 3
  done
  log "RESTORE FAILED: /ready never 200 on $port"
  return 1
}

args() {
  # Another model on the same pair: the caller supplies the whole `llm` string.
  if [ -n "${MAIN_SERVE_ARGS:-}" ]; then
    echo "$MAIN_SERVE_ARGS"
    return
  fi
  echo "llm --model $MODEL --speculative mtp --mtp-model $MTP --mmproj $MMPROJ \
 --context 262144 --sessions 4 --served-model-name Qwen3.8-Flash-Next \
 --cache-disk $MAIN_CACHE_DIR --cache-disk-bytes 274877906944 \
 --cache-disk-staging-bytes 17179869184 --cache-ram-bytes 34359738368 \
 --tp-world-size 2 --tp-token-file $MAIN_TOKEN --usb4-stream /dev/tbstream0 \
 ${MAIN_EXTRA_ARGS:-}"
}

# The pair's shared secret: one file, identical on both ranks, mode 0600.
ensure_token() {
  if [ ! -s "$MAIN_TOKEN" ] || [ "$(stat -c %a "$MAIN_TOKEN")" != "600" ]; then
    (umask 077; head -c 32 /dev/urandom > "$MAIN_TOKEN")
  fi
  ssh root@$HOST_B "umask 077; cat > $MAIN_TOKEN && chmod 600 $MAIN_TOKEN" < "$MAIN_TOKEN" || return 1
  local here there
  here=$(sha256sum "$MAIN_TOKEN" | awk '{print $1}')
  there=$(ssh root@$HOST_B "sha256sum $MAIN_TOKEN" | awk '{print $1}')
  [ "$here" = "$there" ] || { log "ERROR token differs across ranks"; return 1; }
}

# The candidate runs from its nix store output on both hosts.
ensure_peer_binary() {
  local out; out=$(dirname "$(dirname "$BIN")")
  case "$out" in
    /nix/store/*-gufo-*) ;;
    *) log "ERROR BIN is not inside a nix store gufo output: $BIN"; return 1 ;;
  esac
  if ssh root@$HOST_B "test -x $BIN"; then
    log "peer already has $out"
  else
    log "nix copy $out -> $HOST_B"
    nix copy --to "ssh://root@$HOST_B" "$out" > "$EV/nix-copy.log" 2>&1 || {
      log "ERROR nix copy failed (see $EV/nix-copy.log)"; return 1; }
  fi
  local here there
  here=$(sha256sum "$BIN" | awk '{print $1}')
  there=$(ssh root@$HOST_B "sha256sum $BIN" | awk '{print $1}')
  [ "$here" = "$there" ] || { log "ERROR candidate binary differs across ranks"; return 1; }
  log "candidate binary identical on both ranks ($here)"
}

start() {
  local tag="${1:-main}"
  if [ "$(serves_here)" != "0" ] || [ "$(serves_there)" != "0" ]; then
    log "ERROR: a serve is already running on the pair (production not parked, or a leftover pair); refusing to double up"
    return 1
  fi
  [ -x "$BIN" ] || { log "ERROR: candidate binary missing: $BIN"; return 1; }
  [ -c /dev/tbstream0 ] || { log "ERROR: /dev/tbstream0 missing"; return 1; }
  for g in /sys/kernel/config/thunderbolt/stream/*/gufo; do
    if [ -d "$g" ] && [ "$(cat "$g/busy_poll" 2>/dev/null)" != "1" ]; then
      log "ERROR: $g busy_poll != 1"; return 1
    fi
  done
  ensure_token || return 1
  ensure_peer_binary || return 1
  local r0="$EV/serve-$tag-r0.log" r1="$REMOTE_LOGS/serve-$tag-r1.log"
  local common; common=$(args)
  log "START tag=$tag port=$PAIR_PORT cache=$MAIN_CACHE_DIR"
  log "  common args: serve $common"
  # The communicator pins host windows: production's unit sets MEMLOCK
  # unlimited, a shell does not.
  ssh root@$HOST_B "mkdir -p $REMOTE_LOGS $MAIN_CACHE_DIR; nohup prlimit --memlock=unlimited $BIN serve $common \
    --tp-rank 1 --tp-peer $TBNET_BASE.1:$MAIN_BIND_PORT > $r1 2>&1 < /dev/null & echo \$!" \
    > "$STATE/rank1-$tag.pid"
  sleep 3
  nohup prlimit --memlock=unlimited "$BIN" serve --port "$PAIR_PORT" --host 0.0.0.0 $common \
    --tp-rank 0 --tp-bind "$TBNET_BASE.1:$MAIN_BIND_PORT" > "$r0" 2>&1 < /dev/null &
  echo $! > "$STATE/rank0-$tag.pid"
  cp "$STATE/rank1-$tag.pid" "$STATE/rank1.pid"
  cp "$STATE/rank0-$tag.pid" "$STATE/rank0.pid"
  log "rank1 pid $(cat "$STATE/rank1-$tag.pid") on $HOST_B, rank0 pid $(cat "$STATE/rank0-$tag.pid")"
  local t body
  for t in $(seq 1 "$READY_POLLS"); do
    body=$(curl -s -m 5 "http://127.0.0.1:$PAIR_PORT/ready" 2>/dev/null)
    case "$body" in *'"ready"'*) log "READY after ~$((t*3))s (tag=$tag)"; return 0 ;; esac
    if ! kill -0 "$(cat "$STATE/rank0-$tag.pid")" 2>/dev/null; then
      sleep 2
      log "RANK 0 EXITED during start (tag=$tag)"
      tail -8 "$r0" | cut -c1-220
      stop "$tag"
      return 1
    fi
    sleep 3
  done
  log "NEVER-READY (tag=$tag); killing the half-launched pair before returning failure"
  tail -5 "$r0" | cut -c1-200
  ssh root@$HOST_B "tail -5 $r1" 2>/dev/null | cut -c1-200
  stop "$tag"
  return 1
}

stop() {
  local tag="${1:-main}"
  local f="$STATE/rank0-$tag.pid"
  [ -s "$f" ] && kill -TERM "$(cat "$f")" 2>/dev/null
  if [ -s "$STATE/rank1-$tag.pid" ]; then
    ssh root@$HOST_B "kill -TERM $(cat "$STATE/rank1-$tag.pid") 2>/dev/null" || true
  fi
  local a=1 b=1 t
  for t in $(seq 1 20); do
    a=$(pair_here)
    b=$(pair_there)
    [ "$a" = "0" ] && [ "$b" = "0" ] && break
    sleep 2
  done
  pkill -9 -f "$PAIR_PAT" 2>/dev/null
  ssh root@$HOST_B "pkill -9 -f '$PAIR_PAT'" 2>/dev/null
  for t in $(seq 1 30); do
    a=$(pair_here)
    b=$(pair_there)
    [ "$a" = "0" ] && [ "$b" = "0" ] && break
    sleep 2
  done
  if [ "$a" != "0" ] || [ "$b" != "0" ]; then
    log "ERROR stop (tag=$tag): pair processes REMAIN (rankA=$a rankB=$b)"
    return 1
  fi
  log "pair stopped (tag=$tag) rankA=$a rankB=$b"
  if scp -q "root@$HOST_B:$REMOTE_LOGS/serve-$tag-r1.log" "$EV/serve-$tag-r1.log" 2>/dev/null; then
    log "rank1 log archived to $EV/serve-$tag-r1.log"
  fi
  rm -f "$STATE/rank0.pid" "$STATE/rank1.pid"
  return 0
}

status() {
  pgrep -af "$SERVE_PAT" | cut -c1-140 || echo "rankA production: none"
  pgrep -af "$PAIR_PAT" | cut -c1-140 || echo "rankA candidate: none"
  ssh root@$HOST_B "pgrep -af '$SERVE_PAT'; pgrep -af '$PAIR_PAT'" 2>/dev/null | cut -c1-140 || echo "rankB: none"
  "$R" status 2>/dev/null | sed 's/^/  /'
  echo "pair /ready: $(curl -s -m 3 "http://127.0.0.1:$PAIR_PORT/ready" || true)"
}

case "${1:-}" in
  park) park ;;
  restore) restore ;;
  status) status ;;
  start) shift; start "${1:-main}" ;;
  stop) shift; stop "${1:-main}" ;;
  args) echo "serve $(args)"; echo ;;
  *) echo "usage: $0 park|restore|status|start [TAG]|stop [TAG]|args" >&2; exit 2 ;;
esac
