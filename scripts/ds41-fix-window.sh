#!/usr/bin/env bash
# Validation window for the DeepSeek first-token fix. It parks production,
# runs the sampled-request matrix on the binary production serves (the
# baseline), builds the patched tree, runs the same matrix and the gold, smoke
# and thinking checks on the patched pair, then stops the candidate, restores
# production and verifies it. The EXIT trap does that stop, restore and proof
# however the script ends. Run it detached:
#   systemd-run --unit=ds41-fix-window --setenv=HOME=/root \
#     /bin/bash scripts/ds41-fix-window.sh BUILD_DIR TAG SESSIONS CONTEXT
#
#   BUILD_DIR  a clean git tree of gufo that carries the fix; nix builds its
#              flake there (the release package, built as production was)
#   TAG        names the rank logs and result files under $EV
#
# Checks, in order:
#   baseline  ds41-sample-matrix.py --expect unpatched, on gufo-prod's binary
#   build     nix build .#release in BUILD_DIR (no link; the path is logged)
#   patched   ds41-sample-matrix.py --expect patched; gold r1,r2 against the
#             hashes in w2-dspark-s4-gold.jsonl; smoke 7/7; think 7/7
# Every check runs even if an earlier one failed. rc is 0 only when all pass
# and production verifies at the end.
set -u
set -o pipefail
export HOME=/root
export PATH=/root/.nix-profile/bin:$PATH
. /root/strix-dual-exp/scripts/env.sh
S=/root/strix-dual-exp/scripts
EV=/root/strix-dual-exp/evidence/ds41-probe
DS_DIR=/models-ds41/deepseek41-q2
NAME=DeepSeek-V4.1-Flash-1214
TOKEN=/root/gufo-main-tp.token
GOLD_REF=$EV/w2-dspark-s4-gold.jsonl

BUILD_DIR=${1:?build directory}; TAG=${2:?tag}; SESSIONS=${3:?sessions}
CONTEXT=${4:?context}
FIRST="$DS_DIR/UD-Q2_K_XL/DeepSeek-V4.1-Flash-1214-UD-Q2_K_XL-00001-of-00007.gguf"
DRAFT="$DS_DIR/DeepSeek-V4.1-Flash-1214-DSpark-draft-Q2K-Q4K.gguf"
MMPROJ="$DS_DIR/mmproj-BF16.gguf"
BASELINE_BIN=${BASELINE_BIN:-$(systemctl show gufo-prod -p Environment --value \
  | tr ' ' '\n' | sed -n 's/^SERVE_BIN=//p')}

export EV PAIR_PORT=15005 READY_POLLS=600 DS41_MODEL=$NAME
export MAIN_SERVE_ARGS="llm --model $FIRST --mmproj $MMPROJ --context $CONTEXT \
  --sessions $SESSIONS --served-model-name $NAME --cache-ram-bytes 4294967296 \
  --no-download --tp-world-size 2 --tp-token-file $TOKEN --usb4-stream /dev/tbstream0 \
  --speculative dspark --dspark-model $DRAFT"

mkdir -p "$EV"
LOG="$EV/window-$TAG.log"
OUT=$EV/window-$TAG-out
mkdir -p "$OUT"
log() { echo "[$(date '+%F %T%z')] $*" | tee -a "$LOG"; }
rc=0
note() { # RC NAME
  if [ "$1" = 0 ]; then log "PASS $2"; else log "FAIL $2 (rc=$1)"; rc=1; fi
}

mem_report() {
  awk -v gtt=$(( $(cat /sys/class/drm/card0/device/mem_info_gtt_used 2>/dev/null || echo 0) / 1048576 )) \
    '/MemAvailable/ { printf "gtt_used=%d MiB mem_available=%d MiB", gtt, $2 / 1024 }' /proc/meminfo
}
snapshot() {
  log "memory[$1] rank0: $(mem_report)"
  log "memory[$1] rank1: $(ssh root@$HOST_B "$(declare -f mem_report); mem_report" 2>&1)"
}

# The ranks refuse to start on differing files, and a start without them
# would only park production for nothing: check both hosts first.
preflight() {
  local f here there
  for f in "$FIRST" "$DRAFT" "$MMPROJ"; do
    [ -s "$f" ] || { log "PREFLIGHT ERROR: $f missing on rank 0"; return 1; }
  done
  here=$(cd "$DS_DIR" && find . -name '*.gguf' -printf '%P %s\n' | sort)
  there=$(ssh root@$HOST_B "cd '$DS_DIR' && find . -name '*.gguf' -printf '%P %s\\n' | sort")
  [ -n "$here" ] && [ "$here" = "$there" ] || {
    log "PREFLIGHT ERROR: model files differ between ranks"; return 1; }
  [ -c /dev/tbstream0 ] || { log "PREFLIGHT ERROR: /dev/tbstream0 missing"; return 1; }
  [ "$("$S/pair-residency.sh" status 2>/dev/null | sed -n 's/^resident: //p')" \
    = "$("$S/pair-residency.sh" default 2>/dev/null)" ] || {
    log "PREFLIGHT ERROR: the default model is not in residence"; return 1; }
  [ -x "$BASELINE_BIN" ] || { log "PREFLIGHT ERROR: baseline binary $BASELINE_BIN"; return 1; }
  [ -d "$BUILD_DIR/.git" ] || [ -f "$BUILD_DIR/.git" ] || {
    log "PREFLIGHT ERROR: $BUILD_DIR is not a git tree"; return 1; }
  [ -z "$(git -C "$BUILD_DIR" status --porcelain)" ] || {
    log "PREFLIGHT ERROR: $BUILD_DIR has uncommitted paths"; return 1; }
  command -v nix >/dev/null || { log "PREFLIGHT ERROR: nix is not on PATH"; return 1; }
  log "preflight ok: baseline $BASELINE_BIN ($("$BASELINE_BIN" --version 2>/dev/null | head -1))"
  log "  build tree $BUILD_DIR at $(git -C "$BUILD_DIR" rev-parse --short HEAD) on $(git -C "$BUILD_DIR" rev-parse --abbrev-ref HEAD)"
}

candidate=""
cleanup() {
  # Restore and prove production whatever ended the script; the window's own
  # failures (rc) stay in its exit status.
  local status=$? verify
  trap - EXIT
  if [ -n "$candidate" ]; then
    "$S/probe-pair-main.sh" stop "$candidate" 2>&1 | tee -a "$LOG"
  fi
  if "$S/probe-pair-main.sh" restore 2>&1 | tee -a "$LOG"; then
    "$S/prod-verify.sh" "$TAG" > "$OUT/prod-verify.txt" 2>&1; verify=$?
    tail -5 "$OUT/prod-verify.txt" | tee -a "$LOG"
    note "$verify" "production verify after the window"
  else
    note 1 "production restore (run $S/probe-pair-main.sh restore)"
  fi
  [ "$status" = 0 ] || rc=1
  if [ "$rc" = 0 ]; then log "WINDOW PASS: $TAG"; else log "WINDOW FAILED: $TAG (status=$status)"; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

matrix() { # LABEL EXPECT
  local status
  log "CHECK matrix $1 ($2)"
  timeout 1500 python3 "$S/ds41-sample-matrix.py" --port "$PAIR_PORT" \
    --out "$EV/$TAG-$1-matrix.jsonl" --expect "$2" > "$OUT/matrix-$1.txt" 2>&1; status=$?
  sed -n '/^matrix on port/,$p' "$OUT/matrix-$1.txt" | tee -a "$LOG"
  grep -E '^    (FAIL|repeat)' "$OUT/matrix-$1.txt" | head -12 | tee -a "$LOG"
  note "$status" "matrix $1"
}

log "window $TAG: build=$BUILD_DIR sessions=$SESSIONS context=$CONTEXT"
log "serve args: $MAIN_SERVE_ARGS"
preflight || exit 1

log "PARK production"
"$S/probe-pair-main.sh" park 2>&1 | tee -a "$LOG" || { log "PARK FAILED"; exit 1; }

# ---- baseline: the binary production serves, with the drafter
candidate="$TAG-baseline"
if ! BIN="$BASELINE_BIN" "$S/probe-pair-main.sh" start "$TAG-baseline" 2>&1 | tee -a "$LOG"; then
  candidate=""
  log "BASELINE START FAILED: see $EV/serve-$TAG-baseline-r0.log"
  exit 1
fi
snapshot baseline
matrix baseline unpatched
"$S/probe-pair-main.sh" stop "$TAG-baseline" 2>&1 | tee -a "$LOG"
candidate=""

# ---- build the patched tree (production is parked: the GPU stays idle)
log "BUILD nix build .#release in $BUILD_DIR"
build_start=$(date +%s)
if ! (cd "$BUILD_DIR" && timeout 2700 nix build .#release --no-link --print-out-paths \
      --cores 30 --max-jobs 1 --accept-flake-config) \
      > "$OUT/build.out" 2> "$EV/$TAG-build.log"; then
  log "BUILD FAILED after $(( $(date +%s) - build_start )) s: see $EV/$TAG-build.log"
  grep -vE '^\s*$' "$EV/$TAG-build.log" | tail -12 | cut -c1-200 | tee -a "$LOG"
  exit 1
fi
PATCHED_OUT=$(tail -1 "$OUT/build.out")
log "BUILD done in $(( $(date +%s) - build_start )) s: $PATCHED_OUT"
[ -x "$PATCHED_OUT/bin/gufo" ] || { log "BUILD OUTPUT has no bin/gufo"; exit 1; }
log "  version: $("$PATCHED_OUT/bin/gufo" --version 2>/dev/null | head -1)"
# The patched output is the evidence of what ran: keep its path with the window.
printf '%s\n' "$PATCHED_OUT" > "$EV/$TAG-built-path.txt"

# ---- patched pair
candidate="$TAG-patched"
if ! BIN="$PATCHED_OUT/bin/gufo" "$S/probe-pair-main.sh" start "$TAG-patched" 2>&1 | tee -a "$LOG"; then
  candidate=""
  log "PATCHED START FAILED: see $EV/serve-$TAG-patched-r0.log"
  exit 1
fi
snapshot patched
matrix patched patched

log "CHECK gold (battery r1,r2 against the hashes of $(basename "$GOLD_REF"))"
timeout 1500 python3 "$S/ds41-battery.py" --arm BF16 --replicate 1 --port "$PAIR_PORT" \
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
note "${PIPESTATUS[0]}" "gold hashes"

log "CHECK smoke (thinking off; 7/7 expected on the patched pair)"
timeout 1200 python3 "$S/main-probe-smoke.py" --port "$PAIR_PORT" --model "$NAME" \
  --reasoning-effort none --out "$OUT/smoke" 2>&1 | sed 's/\x1b\[[0-9;]*m//g' > "$OUT/smoke.txt"
grep -E 'FAIL|smoke:' "$OUT/smoke.txt" | tee -a "$LOG"
grep -q 'smoke: 7/7 passed' "$OUT/smoke.txt"; note $? "smoke"

log "CHECK think (thinking on; 7/7 expected on the patched pair)"
timeout 1200 python3 "$S/ds41-think.py" --port "$PAIR_PORT" \
  --out "$EV/$TAG-think.jsonl" > "$OUT/think.txt" 2>&1
grep -E 'FAIL|think:' "$OUT/think.txt" | tee -a "$LOG"
grep -q 'think: 7/7 passed' "$OUT/think.txt"; note $? "think"

snapshot patched-tested
"$S/probe-pair-main.sh" stop "$TAG-patched" 2>&1 | tee -a "$LOG"
candidate=""

log "rank 0 log (patched), key lines:"
grep -E 'tp_paired|tp_communicator|load_completed|\[ERROR\]' \
  "$EV/serve-$TAG-patched-r0.log" | tail -12 | cut -c1-220 | tee -a "$LOG"
grep -c 'first-token preview disagrees' "$EV/serve-$TAG-patched-r0.log" \
  | sed 's/^/  preview disagreements in the patched rank 0 log: /' | tee -a "$LOG"
exit "$rc"
