#!/usr/bin/env bash
# Build and deploy the validated thunderbolt + thunderbolt_stream modules
# for ONE kernel release (default: the running one).
#
#   kernel/build-deploy.sh [KREL]           build + deploy on this host
#   PEER=1 kernel/build-deploy.sh [KREL]    also mirror to $HOST_B (scripts/env.sh)
#   FORCE=1 kernel/build-deploy.sh [KREL]   skip the baseline check (new baseline only)
#
# The source tree is selected by kernel release, never by hand:
#   7.3.0-070300rc3-generic -> kernel/candidate-b   (baseline-B, full sources)
#   7.3.0-23-generic        -> kernel/port-7.3.7    (baseline-B on Ubuntu 7.3.7;
#                              delta recorded in kernel/patches-port-7.3.7)
#
# kernel/build-tree is the ABANDONED TX-coalescer generation. Deploying it on
# 7.3.0-23 cost a ~7x prefill regression on 2026-12-24, so it is deliberately
# not selectable here. See kernel/README.md.
#
# Modules land in /lib/modules/<KREL>/updates/thunderbolt/: depmod resolves
# that directory before the kernel's own, and kernel package updates cannot
# overwrite it. A build is deployed only when its srcversions match
# kernel/baselines.txt.
set -euo pipefail

_dir=$(dirname "$(readlink -f "$0")")
# Per-site values: scripts/env.sh (gitignored) overrides these defaults.
[ -f "$_dir/../scripts/env.sh" ] && . "$_dir/../scripts/env.sh"
: "${HOST_B:=hostB}"
KREL=${1:-$(uname -r)}
FORCE=${FORCE:-0}
PEER=${PEER:-0}
BASELINES=$_dir/baselines.txt
UPDATES=/lib/modules/$KREL/updates/thunderbolt
MODS="thunderbolt thunderbolt_stream"

source_tree_for() {
  case "$1" in
    7.3.0-070300rc3-generic) echo "$_dir/candidate-b" ;;
    7.3.0-23-generic)        echo "$_dir/port-7.3.7" ;;
    *) return 1 ;;
  esac
}

TREE=$(source_tree_for "$KREL") || {
  echo "ERROR: no validated module generation for kernel '$KREL'." >&2
  echo "       Port first with kernel/port.sh, gate it on the pair, then record it" >&2
  echo "       in kernel/baselines.txt and source_tree_for() above." >&2
  exit 2
}
[ -d "$TREE" ] || { echo "ERROR: source tree $TREE is missing" >&2; exit 2; }
[ -e "/lib/modules/$KREL/build/Makefile" ] || {
  echo "ERROR: no build headers for $KREL (apt install linux-headers-$KREL)" >&2
  exit 2
}

# Build in a scratch copy so the source tree stays free of artifacts.
mkdir -p /tmp/opencode
BUILD=$(mktemp -d /tmp/opencode/tbmod-build.XXXXXX)
KEEP=0
trap '[ "$KEEP" = 1 ] && echo "kept $BUILD" >&2 || rm -rf "$BUILD"' EXIT
cp -a "$TREE" "$BUILD/src"
echo "building $(basename "$TREE") for $KREL ..."
if ! make -C "/lib/modules/$KREL/build" "M=$BUILD/src" modules > "$BUILD/build.log" 2>&1; then
  grep -E 'error:|Error [0-9]' "$BUILD/build.log" | head -20 >&2 || true
  echo "ERROR: build failed (full log: $BUILD/build.log)" >&2
  KEEP=1
  exit 1
fi

SV_TB=$(modinfo -F srcversion "$BUILD/src/thunderbolt.ko")
SV_ST=$(modinfo -F srcversion "$BUILD/src/thunderbolt_stream.ko")
expect=$(awk -v k="$KREL" '!/^#/ && $1==k {print $2, $3}' "$BASELINES")
if [ "$expect" = "$SV_TB $SV_ST" ]; then
  echo "baseline check: OK ($SV_TB / $SV_ST)"
elif [ "$FORCE" = 1 ]; then
  echo "WARNING: FORCE=1 - deploying a build that is NOT the recorded baseline for $KREL" >&2
  echo "         built $SV_TB / $SV_ST, recorded ${expect:-nothing}" >&2
else
  echo "ERROR: refusing to deploy: built $SV_TB / $SV_ST but baselines.txt" >&2
  echo "       records '${expect:-nothing}' for $KREL. Gate the build on the pair" >&2
  echo "       first, then update baselines.txt (FORCE=1 overrides)." >&2
  exit 3
fi

run() {  # run <target> <command string>  (empty target = this host)
  local t=$1; shift
  if [ -n "$t" ]; then ssh "$t" "$@"; else bash -c "$@"; fi
}
deploy() {  # deploy <target>
  local t=$1 m path
  if [ -z "$t" ]; then
    mkdir -p "$UPDATES"
    for m in $MODS; do zstd -q -f "$BUILD/src/$m.ko" -o "$UPDATES/$m.ko.zst"; done
    run "" "depmod -a $KREL"
    run "" "update-initramfs -u -k $KREL"
  else
    run "$t" "mkdir -p $UPDATES"
    scp -q "$BUILD/src/thunderbolt.ko" "$BUILD/src/thunderbolt_stream.ko" "$t:$UPDATES/"
    run "$t" "set -e; for m in $MODS; do zstd -q -f $UPDATES/\$m.ko -o $UPDATES/\$m.ko.zst; rm -f $UPDATES/\$m.ko; done; depmod -a $KREL; update-initramfs -u -k $KREL"
  fi
  # Proof of what a boot of KREL will load: must resolve from updates/.
  for m in $MODS; do
    path=$(run "$t" "modinfo -k $KREL $m" | awk '/^filename:/ {print $2}')
    case "$path" in
      */updates/thunderbolt/*) ;;
      *) echo "ERROR: on ${t:-this host} $m resolves to '$path', not updates/ - not deployed safely" >&2; exit 4 ;;
    esac
    echo "  ${t:-this host}: $m -> $path ($(run "$t" "modinfo -k $KREL $m" | awk '/^srcversion:/ {print $2}'))"
  done
}

deploy ""
if [ "$PEER" = 1 ]; then deploy "$HOST_B"; fi
echo "deployed: thunderbolt $SV_TB, thunderbolt_stream $SV_ST"
echo "  -> $UPDATES on this host$( [ "$PEER" = 1 ] && echo " and $HOST_B") - a reboot loads them"
