#!/usr/bin/env bash
# Port the DEPLOYED module generation (kernel/candidate-b) onto another
# kernel's thunderbolt sources, file by file, by three-way merge.
#
#   kernel/port.sh <name> <pristine drivers/thunderbolt dir of the target kernel>
#   e.g. kernel/port.sh port-7.3.7 /path/to/linux-hwe-7.3/drivers/thunderbolt
#
# Creates kernel/<name>: the target kernel's whole driver directory with our
# four files (nhi.c, stream.c, tb.c, xdomain.c) merged in. Conflicts are left
# marked in place - finish them by hand, build with kernel/build-deploy.sh on a
# host that has the target kernel's headers, gate on the pair, then record the
# srcversions in kernel/baselines.txt and add the kernel release to
# source_tree_for() in kernel/build-deploy.sh.
#
# Always build on the TARGET kernel's own source directory: the site sources
# alone, built on older headers, export stale symbol CRCs and the distro's
# thunderbolt_net then refuses to load ("disagrees about version of symbol").
#
# Merge base: vanilla 7.3.0-rc3 (RC3_SRC), the tree candidate-b was written
# against. ours = kernel/candidate-b. theirs = the target kernel.
set -euo pipefail

_dir=$(dirname "$(readlink -f "$0")")
NAME=${1:?usage: kernel/port.sh <name> <pristine drivers/thunderbolt dir>}
TARGET=${2:?usage: kernel/port.sh <name> <pristine drivers/thunderbolt dir>}
RC3_SRC=${RC3_SRC:-/root/kernel-src-7.3rc3/drivers/thunderbolt}
OURS=$_dir/candidate-b
FILES="nhi.c stream.c tb.c xdomain.c"

[ -d "$TARGET" ] || { echo "ERROR: no such dir: $TARGET" >&2; exit 2; }
[ -d "$RC3_SRC" ] || { echo "ERROR: vanilla rc3 tree missing: $RC3_SRC (set RC3_SRC)" >&2; exit 2; }
[ -e "$_dir/$NAME" ] && { echo "ERROR: $_dir/$NAME already exists" >&2; exit 2; }

OUT=$_dir/$NAME
mkdir -p "$OUT"
cp "$TARGET"/* "$OUT"/
rc=0
for f in $FILES; do
  [ -f "$TARGET/$f" ] || { echo "ERROR: $f is not in the target tree" >&2; exit 2; }
  if git merge-file -p "$OURS/$f" "$RC3_SRC/$f" "$TARGET/$f" > "$OUT/$f"; then
    echo "  $f: merged clean"
  else
    echo "  $f: $(grep -c '^<<<<<<<' "$OUT/$f") CONFLICT(S) left marked in $OUT/$f" >&2
    rc=1
  fi
done
[ $rc = 0 ] || {
  cat >&2 <<'EOM'
Known conflict - xdomain.c, XDOMAIN_STATE_ENUMERATED block: newer kernels drop
the keep-alive re-probe that our self-heal re-adds. Keep OUR side (the block
ending in queue_delayed_work(tb_xd_state_wq, &xd->state_work, ...)).
EOM
  exit 1
}
echo "ported into $OUT"
echo "next: add the kernel release to source_tree_for() in kernel/build-deploy.sh,"
echo "      build + gate on the pair, then record the srcversions in kernel/baselines.txt"
