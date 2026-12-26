#!/usr/bin/env bash
# Window that moves the DeepSeek unit to a build whose USB4 stream
# communicator blocks in its host waits, and turns on the unit's disk cache.
# The EXIT trap puts the previous binary back, without the cache, if the new
# build does not prove out, and leaves the default model up and verified
# however the window ends. Run it detached:
#   systemd-run --unit=ds41-blocksync --wait --setenv=HOME=/root \
#     /bin/bash scripts/ds41-blocksync-window.sh TAG
#
# Stages, in order:
#   park     both model units (the pair holds one model)
#   build    nix build .#release in BUILD_DIR, a clean tree that carries the
#            change; the output is copied to the peer's store
#   install  the unit's binary drop-in (the previous one kept as a copy under
#            /root) and a drop-in with the disk cache; daemon-reload
#   restore  the default model, from its unit
#   prove    rank 0's log names the transport's blocking waits; unit, cgroup,
#            model name, smoke 7/7 and the three gold hashes (prod-verify);
#            the sampled-request matrix (the first-token fix); thinking 7/7
#   measure  ds41-power-sample.sh: power, temperature and thread use under a
#            fixed decode request, and three cold prefills
#   cache    ds41-cache-accept.py: a 38K-token session, both ranks restarted,
#            the same session again from disk, and a follow-up turn
#   verify   the default model again
# A cache that fails its acceptance is dropped and the unit restarts without
# it; a build that fails to prove out is rolled back. Run the before-half of
# the measurement (ds41-power-sample.sh TAG-before) before parking.
set -u
set -o pipefail
export HOME=/root
export PATH=/root/.nix-profile/bin:$PATH
. /root/strix-dual-exp/scripts/env.sh
S=/root/strix-dual-exp/scripts
EV=/root/strix-dual-exp/evidence/ds41-probe
R=$S/pair-residency.sh
TAG=${1:?tag}
BUILD_DIR=${BUILD_DIR:-/root/gufo-ds41}
CACHE_DIR=${CACHE_DIR:-/root/gufo-cache-ds41}
CACHE_BYTES=${CACHE_BYTES:-206158430208}   # 192 GiB on each host
PORT=15005
DROPIN=/etc/systemd/system/gufo-ds41.service.d
BIN_CONF=$DROPIN/50-binary.conf
CACHE_CONF=$DROPIN/60-disk-cache.conf
CHANGE=src/runtime/distributed/usb4_stream_communicator.cpp
mkdir -p "$EV"; LOG=$EV/window-$TAG.log; OUT=$EV/window-$TAG-out; mkdir -p "$OUT"
log() { echo "[$(date '+%F %T%z')] $*" | tee -a "$LOG"; }
rsh() { ssh -o BatchMode=yes -o ConnectTimeout=6 root@$HOST_B "$@" < /dev/null; }
resident() { "$R" status 2>/dev/null | sed -n 's/^resident: //p'; }
unit_env() { systemctl show gufo-ds41 -p Environment --value | tr ' ' '\n' | sed -n "s/^$1=//p"; }
r0_log() { ls -t "$S"/../evidence/serve-guardian-ds41/*/r0-c*.log 2>/dev/null | head -1; }
free_gib() { df -BG --output=avail "$1" | tail -1 | tr -dc '0-9'; }
rc=0; PROVED=0; INSTALLED=0; OLD_BIN=""; OLD_KEEP=""; NEW_BIN=""; NEW_OUT=""
note() { if [ "$1" = 0 ]; then log "PASS $2"; else log "FAIL $2 (rc=$1)"; rc=1; fi; }
ready() {  # /ready on the port, answered by the unit and by the default model
  local t
  for t in $(seq 1 "${1:-160}"); do
    if [ "$(curl -s -o /dev/null -w '%{http_code}' -m 3 "http://127.0.0.1:$PORT/ready" || true)" = 200 ] \
       && systemctl is-active --quiet gufo-ds41 && [ "$(resident)" = ds41 ]; then
      log "  ready after $(( t * 3 )) s: $(curl -s -m 3 "http://127.0.0.1:$PORT/ready")"
      return 0
    fi
    sleep 3
  done
  log "  the unit did not come ready on $PORT"
  return 1
}

preflight() {
  local last need
  [ "$(resident)" = ds41 ] || { log "PREFLIGHT ERROR: DeepSeek is not in residence"; return 1; }
  last=$(grep 'event=completed' "$(r0_log)" 2>/dev/null | tail -1 | cut -c12-19)
  if [ -n "$last" ] && [ $(( $(date +%s) - $(date -d "$(date +%F) $last" +%s) )) -lt 60 ]; then
    log "PREFLIGHT ERROR: a request ended at $last; the model is in use"; return 1
  fi
  OLD_BIN=$(unit_env SERVE_BIN)
  [ -x "$OLD_BIN" ] || { log "PREFLIGHT ERROR: the unit names no binary ($OLD_BIN)"; return 1; }
  [ -d "$BUILD_DIR/.git" ] || [ -f "$BUILD_DIR/.git" ] || {
    log "PREFLIGHT ERROR: $BUILD_DIR is not a git tree"; return 1; }
  [ -z "$(git -C "$BUILD_DIR" status --porcelain)" ] || {
    log "PREFLIGHT ERROR: $BUILD_DIR has uncommitted paths"; return 1; }
  git -C "$BUILD_DIR" grep -q 'UseBlockingSync();' HEAD -- "$CHANGE" || {
    log "PREFLIGHT ERROR: $(git -C "$BUILD_DIR" rev-parse --short HEAD) carries no blocking waits"; return 1; }
  command -v nix >/dev/null || { log "PREFLIGHT ERROR: nix is not on PATH"; return 1; }
  rsh true || { log "PREFLIGHT ERROR: the peer does not answer"; return 1; }
  need=$(( CACHE_BYTES / 1073741824 + 60 ))
  [ "$(free_gib /root)" -ge "$need" ] && [ "$(rsh "df -BG --output=avail /root | tail -1 | tr -dc '0-9'")" -ge "$need" ] || {
    log "PREFLIGHT ERROR: a host has less than $need GiB free"; return 1; }
  log "preflight ok: from $OLD_BIN ($("$OLD_BIN" --version 2>/dev/null | head -1)); build tree $BUILD_DIR at $(git -C "$BUILD_DIR" rev-parse --short HEAD), $(git -C "$BUILD_DIR" log -1 --format=%s | cut -c1-70)"
}

cleanup() {
  # The default model ends up and verified, whatever ended the window.
  local status=$? verify
  trap - EXIT
  if [ "$INSTALLED" = 1 ] && [ "$PROVED" != 1 ]; then
    log "ROLLBACK to $OLD_BIN, without the disk cache"
    rm -f "$CACHE_CONF"
    if [ -n "$OLD_KEEP" ] && [ -f "$OLD_KEEP" ]; then cp -p "$OLD_KEEP" "$BIN_CONF"; else rm -f "$BIN_CONF"; fi
    systemctl daemon-reload
    "$S/probe-pair-main.sh" park > /dev/null 2>&1
    "$S/probe-pair-main.sh" restore 2>&1 | tail -3 | tee -a "$LOG"
  fi
  if ! curl -s -m 4 "http://127.0.0.1:$PORT/ready" 2>/dev/null | grep -q '"ready"'; then
    "$S/probe-pair-main.sh" restore 2>&1 | tail -3 | tee -a "$LOG"
  fi
  "$S/prod-verify.sh" "$TAG" > "$OUT/prod-verify.txt" 2>&1; verify=$?
  tail -5 "$OUT/prod-verify.txt" | tee -a "$LOG"
  note "$verify" "the default model verified after the window"
  [ "$status" = 0 ] || rc=1
  if [ "$rc" = 0 ]; then log "WINDOW PASS: $TAG"; else log "WINDOW FAILED: $TAG (status=$status)"; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

log "window $TAG: build tree $BUILD_DIR; disk cache $CACHE_DIR of $(( CACHE_BYTES / 1073741824 )) GiB on each host"
preflight || exit 1

log "PARK production"
"$S/probe-pair-main.sh" park 2>&1 | tee -a "$LOG" || { log "PARK FAILED"; exit 1; }

log "BUILD nix build .#release in $BUILD_DIR"
build_start=$(date +%s)
if ! (cd "$BUILD_DIR" && timeout 2700 nix build .#release --no-link --print-out-paths \
      --cores 30 --max-jobs 1 --accept-flake-config) \
      > "$OUT/build.out" 2> "$EV/$TAG-build.log"; then
  log "BUILD FAILED after $(( $(date +%s) - build_start )) s: see $EV/$TAG-build.log"
  grep -vE '^\s*$' "$EV/$TAG-build.log" | tail -12 | cut -c1-200 | tee -a "$LOG"
  exit 1
fi
NEW_OUT=$(tail -1 "$OUT/build.out"); NEW_BIN=$NEW_OUT/bin/gufo
[ -x "$NEW_BIN" ] || { log "BUILD OUTPUT has no bin/gufo: $NEW_OUT"; exit 1; }
printf '%s\n' "$NEW_OUT" > "$EV/$TAG-built-path.txt"
log "BUILD done in $(( $(date +%s) - build_start )) s: $NEW_OUT ($("$NEW_BIN" --version 2>/dev/null | head -1))"

log "COPY the output to the peer's store"
if ! nix copy --to "ssh://root@$HOST_B" "$NEW_OUT" > "$OUT/copy.out" 2>&1; then
  log "COPY FAILED: $(tail -3 "$OUT/copy.out" | tr '\n' ' ' | cut -c1-200)"; exit 1
fi
rsh "test -x $NEW_BIN" || { log "COPY: $NEW_BIN is not on the peer"; exit 1; }

log "INSTALL the unit's drop-ins: the binary and the disk cache"
OLD_KEEP=/root/50-ds41-binary.conf.$("$OLD_BIN" --version 2>/dev/null | sed -E 's/.*\((.*)\).*/\1/')
[ -f "$OLD_KEEP" ] || cp -p "$BIN_CONF" "$OLD_KEEP"
mkdir -p "$CACHE_DIR"; rsh "mkdir -p $CACHE_DIR"
printf '[Service]\nEnvironment=SERVE_BIN=%s\n' "$NEW_BIN" > "$BIN_CONF"
printf '[Service]\n# The disk cache keeps sessions across restarts and model swaps (window %s).\nEnvironment=SERVE_CACHE_DISK=%s\nEnvironment=SERVE_CACHE_DISK_BYTES=%s\n' \
  "$TAG" "$CACHE_DIR" "$CACHE_BYTES" > "$CACHE_CONF"
systemctl daemon-reload
INSTALLED=1
log "  the unit now carries: $(systemctl show gufo-ds41 -p Environment --value | tr ' ' '\n' | grep -E '^SERVE_(BIN|CACHE_DISK)=' | tr '\n' ' ')"

log "RESTORE the default model from its unit"
"$S/probe-pair-main.sh" restore 2>&1 | tee -a "$LOG" || exit 1

line=$(grep 'event=tp_communicator' "$(r0_log)" | tail -1)
echo "$line" | grep -q 'sync=blocking'; t1=$?
note "$t1" "the communicator blocks in its host waits: ${line:0:220}"
conf=$(grep 'event=configured' "$(r0_log)" | tail -1)
echo "$conf" | grep -qE 'disk_capacity_bytes=[1-9]'; t2=$?
note "$t2" "the disk cache is on: $(echo "$conf" | grep -oE 'sessions=[0-9]+|capacity_bytes=[0-9]+|disk_capacity_bytes=[0-9]+' | tr '\n' ' ')"
log "  load: $(grep 'event=load_completed' "$(r0_log)" | tail -1 | grep -oE 'elapsed_ms=[0-9]+|disk_cache=[a-z]+' | tr '\n' ' ') | [ERROR] lines so far: $(grep -c '\[ERROR\]' "$(r0_log)")"

log "PROVE unit, cgroup, model name, smoke and gold hashes"
"$S/prod-verify.sh" "$TAG-new" > "$OUT/prod-verify-new.txt" 2>&1; v1=$?
grep -E 'smoke:|FAIL|ERROR|VERIFIED' "$OUT/prod-verify-new.txt" | head -6 | cut -c1-170 | tee -a "$LOG"
note "$v1" "unit, cgroup, model name, smoke and gold"

log "CHECK matrix (the sampled-request matrix: the first-token fix)"
timeout 1500 python3 "$S/ds41-sample-matrix.py" --port "$PORT" --out "$EV/$TAG-matrix.jsonl" \
  --expect patched > "$OUT/matrix.txt" 2>&1; v2=$?
sed -n '/^matrix on port/,$p' "$OUT/matrix.txt" | head -16 | cut -c1-170 | tee -a "$LOG"
note "$v2" "sampled-request matrix"

log "CHECK think (thinking on; 7/7 expected)"
timeout 1200 python3 "$S/ds41-think.py" --port "$PORT" --out "$EV/$TAG-think.jsonl" > "$OUT/think.txt" 2>&1
grep -E 'FAIL|think:' "$OUT/think.txt" | head -8 | cut -c1-170 | tee -a "$LOG"
grep -q 'think: 7/7 passed' "$OUT/think.txt"; v3=$?
note "$v3" "thinking checks"

[ "$t1" = 0 ] && [ "$t2" = 0 ] && [ "$v1" = 0 ] && [ "$v2" = 0 ] && [ "$v3" = 0 ] && PROVED=1

if [ "$PROVED" = 1 ]; then
  log "MEASURE power, temperature and thread use under the fixed request"
  SEEDS="3201 3202 3203" "$S/ds41-power-sample.sh" "$TAG-after" > "$OUT/power.txt" 2>&1
  cat "$EV/power-$TAG-after.txt" 2>/dev/null | cut -c1-400 | tee -a "$LOG" || tail -5 "$OUT/power.txt" | tee -a "$LOG"

  log "CACHE a 38K-token session, cold"
  timeout 1500 python3 "$S/ds41-cache-accept.py" cold --port "$PORT" --state "$EV/cache-$TAG" 2>&1 | tee -a "$LOG"
  c1=${PIPESTATUS[0]}
  log "CACHE restart both ranks (systemctl restart gufo-ds41)"
  systemctl restart gufo-ds41; sleep 8
  ready || c1=1
  log "CACHE the same session again, from disk"
  timeout 1500 python3 "$S/ds41-cache-accept.py" warm --port "$PORT" --state "$EV/cache-$TAG" 2>&1 | tee -a "$LOG"
  c2=${PIPESTATUS[0]}
  note "$(( c1 + c2 ))" "disk cache acceptance"
  log "  the server's record of the restored request: $(grep 'event=completed' "$(r0_log)" | tail -1 | grep -oE 'prompt_tokens=[0-9]+|cached_tokens=[0-9]+|cache=[a-z]+|cache_restore_ms=[0-9.]+|duration_ms=[0-9.]+' | tr '\n' ' ')"
  log "  cache directory: rank0 $(du -sh "$CACHE_DIR" 2>/dev/null | cut -f1), rank1 $(rsh "du -sh $CACHE_DIR 2>/dev/null | cut -f1")"
  if [ "$c1" != 0 ] || [ "$c2" != 0 ]; then
    log "the cache failed its acceptance: dropping it; the unit restarts without it"
    rm -f "$CACHE_CONF"; systemctl daemon-reload
    systemctl restart gufo-ds41; sleep 8
    ready
  fi
fi
exit "$rc"
