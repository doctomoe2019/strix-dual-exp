#!/usr/bin/env bash
# Which model the TP=2 pair holds: qwen (gufo-prod) or ds41 (gufo-ds41), and
# which of them is the default. One pair serves one model: the two need 71.5
# and 100-105 GiB of the same 120 GiB pool and share /dev/tbstream0, so
# bringing one up means stopping the other. Every transition ends with /ready
# answered by the unit that is meant to answer (unit, cgroup and model name
# checked) or, when the target never becomes ready, with the default back and
# exit status 1 (when the default itself fails, the other model stands in).
#
# The default is the pair's one setting: the model pair-router returns to and
# the one scripts/pair-default.sh enables at boot. It is read from the
# router unit's PAIR_ROUTER_DEFAULT, so the two cannot disagree.
#
# Usage: pair-residency.sh qwen|ds41|status|default|other KEY|unit KEY|port KEY
#                             model KEY|pattern KEY
#   READY_S     seconds to wait for the target's /ready (default 300)
#   FALLBACK_S  seconds to wait for the fallback's /ready after a failed swap
#               (default 300; it does not share READY_S)
#   PAIR_UNIT_QWEN, PAIR_UNIT_DS41, PAIR_PORT_QWEN, PAIR_PORT_DS41,
#   PAIR_MODEL_QWEN, PAIR_MODEL_DS41, PAIR_MODEL_PATH_QWEN, PAIR_MODEL_PATH_DS41
#   (a test substitutes other units)
#   PAIR_ROUTER_PORT  when pair-router listens there, it is told what the pair
#   holds as every swap ends (default 15010)
# pair-router.py calls this; scripts/pair-drill.sh exercises it.
set -u
set -o pipefail
export HOME=/root
_dir=$(dirname "$(readlink -f "$0")")
[ -f "$_dir/env.sh" ] && . "$_dir/env.sh"
: "${HOST_A:=hostA}" "${HOST_B:=hostB}" "${TBNET_BASE:=10.0.0}"
: "${READY_S:=300}"
: "${PAIR_UNIT_QWEN:=gufo-prod}" "${PAIR_UNIT_DS41:=gufo-ds41}"
: "${PAIR_PORT_QWEN:=15003}" "${PAIR_PORT_DS41:=15005}"
: "${PAIR_MODEL_QWEN:=Qwen3.8-Flash-Next}" "${PAIR_MODEL_DS41:=DeepSeek-V4.1-Flash-1214}"
: "${PAIR_MODEL_PATH_QWEN:=/models-ple-ab/Qwen3.8-Flash-Next-UD-Q5_K_XL-00001-of-00006.gguf}"
: "${PAIR_MODEL_PATH_DS41:=/models-ds41/deepseek41-q2/UD-Q2_K_XL/DeepSeek-V4.1-Flash-1214-UD-Q2_K_XL-00001-of-00007.gguf}"
: "${FALLBACK_S:=300}" "${PAIR_ROUTER_PORT:=15010}"
LOG=${PAIR_RESIDENCY_LOG:-$_dir/../evidence/pair-residency.log}
# A model's rank processes are told apart by the model file on their command
# line: rank 0's unit names its cgroup here, but rank 1 is started over ssh
# by that unit's guardian and has no unit of its own.

mkdir -p "$(dirname "$LOG")"
log() { echo "[$(date '+%F %T%z')] $*" | tee -a "$LOG" >&2; }

# Tell pair-router what the pair holds now, when it runs: a swap made outside
# it (by hand, a drill, a window) would otherwise be noticed only by the
# router's next request failing. The router on PAIR_ROUTER_PORT and the one on
# the standard port (a drill runs a second router with a short idle time).
notify_router() {
  local port
  for port in "$PAIR_ROUTER_PORT" 15010; do
    curl -s -m 10 -o /dev/null -X POST "http://127.0.0.1:$port/pair/rediscover" \
      2>/dev/null || true
  done
}
finish() { # STATUS: how every swap ends
  notify_router
  exit "$1"
}

unit_of() { [ "$1" = qwen ] && echo "$PAIR_UNIT_QWEN" || echo "$PAIR_UNIT_DS41"; }
port_of() { [ "$1" = qwen ] && echo "$PAIR_PORT_QWEN" || echo "$PAIR_PORT_DS41"; }
model_of() { [ "$1" = qwen ] && echo "$PAIR_MODEL_QWEN" || echo "$PAIR_MODEL_DS41"; }
other_of() { [ "$1" = qwen ] && echo ds41 || echo qwen; }
# The default model, from the router unit; qwen where no router says otherwise.
default_of() {
  local key
  key=$(systemctl show pair-router -p Environment --value 2>/dev/null | tr ' ' '\n' \
        | sed -n 's/^PAIR_ROUTER_DEFAULT=//p')
  case "$key" in ds41) echo ds41 ;; *) echo qwen ;; esac
}
pattern_of() { # KEY: the model's serve processes, rank 0 and rank 1
  local path
  path=$([ "$1" = qwen ] && echo "$PAIR_MODEL_PATH_QWEN" || echo "$PAIR_MODEL_PATH_DS41")
  echo "gufo[^ ]* serve.*--model ${path//./\\.}"
}

# The gufo serve process of a unit, here: its cgroup names the unit.
unit_serve_pid() {
  local p exe
  for p in /proc/[0-9]*; do
    p=${p#/proc/}
    grep -q "$1.service" "/proc/$p/cgroup" 2>/dev/null || continue
    exe=$(readlink "/proc/$p/exe" 2>/dev/null) || continue
    case "$exe" in
      *gufo-*/bin/.gufo-wrapped|*gufo-*/bin/gufo) echo "$p"; return 0 ;;
    esac
  done
  return 1
}

# pgrep prints the count and exits 1 when it is 0; "?" when the peer cannot
# be asked (a swap then refuses to go on).
serves_here() { pgrep -fc "$(pattern_of "$1")" 2>/dev/null || true; }
serves_there() { # KEY
  local out
  out=$(ssh -o BatchMode=yes -o ConnectTimeout=6 "root@$HOST_B" \
        "pgrep -fc '$(pattern_of "$1")' || true" 2>/dev/null) || true
  echo "${out:-?}"
}

# /ready answered on a port, with the model a target serves.
ready() { # KEY
  local out code
  out=$(curl -s -m 4 -w '\n%{http_code}' "http://127.0.0.1:$(port_of "$1")/ready" 2>/dev/null) \
    || return 1
  code=${out##*$'\n'}
  [ "$code" = 200 ] && [[ "$out" == *"\"model\":\"$(model_of "$1")\""* ]]
}

# The target whose unit is active, owns a serve process and answers /ready.
resident() {
  local key
  for key in qwen ds41; do
    if systemctl is-active --quiet "$(unit_of "$key")" \
       && unit_serve_pid "$(unit_of "$key")" >/dev/null && ready "$key"; then
      echo "$key"; return 0
    fi
  done
  return 1
}

wait_ready() { # KEY [SECONDS]
  local t=0 budget=${2:-$READY_S}
  while [ "$t" -lt "$budget" ]; do
    if systemctl is-active --quiet "$(unit_of "$1")" \
       && unit_serve_pid "$(unit_of "$1")" >/dev/null && ready "$1"; then
      return 0
    fi
    sleep 3; t=$((t + 3))
  done
  return 1
}

# Stop a target's unit and wait until that model's serve processes are gone
# from both ranks (the stop also cancels a pending automatic restart). The
# other model's processes are not this target's to wait for.
stop_target() { # KEY
  local key=$1 unit a b t
  unit=$(unit_of "$key")
  log "stop $key ($unit)"
  systemctl stop "$unit" || true
  for t in $(seq 1 30); do
    a=$(serves_here "$key"); b=$(serves_there "$key")
    [ "$a" = 0 ] && [ "$b" = 0 ] && return 0
    sleep 2
  done
  log "ERROR: $key's serve processes remain after stopping $unit (here=$a there=$b)"
  return 1
}

swap() { # KEY
  local key=$1 other unit t0 rc fallback
  if [ "$(resident)" = "$key" ]; then log "$key already resident"; finish 0; fi
  other=$(other_of "$key"); unit=$(unit_of "$key")
  t0=$(date +%s)
  stop_target "$other" || finish 2
  log "swap -> $key: systemctl start $unit"
  systemctl start "$unit" || { log "ERROR: systemctl start $unit failed"; rc=1; }
  if [ "${rc:-0}" = 0 ] && wait_ready "$key"; then
    log "swap -> $key ready in $(( $(date +%s) - t0 )) s"
    finish 0
  fi
  log "ERROR: $key never became ready in ${READY_S}s; stopping it"
  systemctl stop "$unit" 2>/dev/null || true
  journalctl -u "$unit" --no-pager -n 12 2>/dev/null | cut -c1-200 | tee -a "$LOG" >&2
  # Something serving beats nothing: the default, or the other model when the
  # default itself is what failed.
  fallback=$(default_of)
  if [ "$fallback" = "$key" ]; then
    fallback=$other
    log "ERROR: $key is the default and it failed; bringing up $other instead"
  else
    log "fallback -> $fallback"
  fi
  systemctl start "$(unit_of "$fallback")" || true
  if wait_ready "$fallback" "$FALLBACK_S"; then
    log "fallback -> $fallback ready in $(( $(date +%s) - t0 )) s (exit 1: $key failed)"
    finish 1
  fi
  log "CRITICAL: neither model is ready (exit 2); run $0 $(default_of)"
  finish 2
}

status() {
  local key
  for key in qwen ds41; do
    printf '%-5s unit=%-14s %-10s port=%s /ready=%s\n' "$key" "$(unit_of "$key")" \
      "$(systemctl is-active "$(unit_of "$key")")" "$(port_of "$key")" \
      "$(curl -s -m 3 "http://127.0.0.1:$(port_of "$key")/ready" || true)"
  done
  for key in qwen ds41; do
    echo "$key serve processes: here=$(serves_here "$key") there=$(serves_there "$key")"
  done
  echo "default: $(default_of)"
  echo "resident: $(resident || echo none)"
}

case "${1:-}" in
  qwen|ds41) swap "$1" ;;
  status) status ;;
  default) echo "$(default_of)" ;;
  other) echo "$(other_of "${2:?qwen|ds41}")" ;;
  unit) echo "$(unit_of "${2:?qwen|ds41}")" ;;
  port) echo "$(port_of "${2:?qwen|ds41}")" ;;
  model) echo "$(model_of "${2:?qwen|ds41}")" ;;
  pattern) echo "$(pattern_of "${2:?qwen|ds41}")" ;;
  *) echo "usage: $0 qwen|ds41|status|default|other KEY|unit KEY|port KEY|model KEY" >&2; exit 2 ;;
esac
