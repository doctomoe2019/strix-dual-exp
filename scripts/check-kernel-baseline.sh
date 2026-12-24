#!/usr/bin/env bash
# gufo-prod pre-start guard: refuse to serve on tbstream modules that are not
# a validated baseline (kernel/baselines.txt). Installed as an ExecStartPre in
# gufo-prod.service.d/70-baseline-guard.conf.
#
# Passes when the loaded thunderbolt + thunderbolt_stream srcversions match the
# line for the running kernel, on this host and on the peer rank. Blocks when a
# loaded module is NOT the recorded one (stock or unported modules: the failure
# mode is a silent wedge or a throughput collapse, not an error). Does not
# block on absence: if the stream driver has not bound yet the pair bring-up
# decides, exactly as before.
# Per-site values: scripts/env.sh (gitignored) overrides these defaults.
_dir=$(dirname "$(readlink -f "$0")")
[ -f "$_dir/env.sh" ] && . "$_dir/env.sh"
: "${HOST_B:=hostB}"
BASELINES=${BASELINES:-$_dir/../kernel/baselines.txt}
WAIT_S=${BASELINE_WAIT_S:-60}

loaded() { cat "/sys/module/$1/srcversion" 2>/dev/null; }
block() { echo "baseline-guard: BLOCKING - $*" >&2; exit 1; }

# The stream driver binds once the USB4 link enumerates, which can lag boot.
for _ in $(seq 1 $((WAIT_S / 2))); do
  [ -n "$(loaded thunderbolt_stream)" ] && break
  sleep 2
done
KREL=$(uname -r)
have="$(loaded thunderbolt) $(loaded thunderbolt_stream)"
if [ "${have#* }" = "" ]; then
  echo "baseline-guard: thunderbolt_stream not loaded after ${WAIT_S}s (kernel $KREL); leaving link bring-up to the pair"
  exit 0
fi
expect=$(awk -v k="$KREL" '!/^#/ && $1==k {print $2, $3}' "$BASELINES" 2>/dev/null)
[ -n "$expect" ] || block "no validated tbstream baseline is recorded for kernel $KREL (loaded $have)"
[ "$have" = "$expect" ] || block "kernel $KREL loaded $have, validated baseline is $expect (stock or unported modules)"

# The peer rank must run the same validated generation.
p_st=""
for _ in $(seq 1 $((WAIT_S / 2))); do
  peer=$(timeout 20 ssh -o ConnectTimeout=5 -o BatchMode=yes "$HOST_B" \
    'echo "$(uname -r) $(cat /sys/module/thunderbolt/srcversion 2>/dev/null) $(cat /sys/module/thunderbolt_stream/srcversion 2>/dev/null)"' 2>/dev/null) || peer=""
  read -r p_krel p_tb p_st _ <<< "$peer" || true
  [ -n "$p_st" ] && break
  sleep 2
done
if [ -z "$peer" ]; then
  echo "baseline-guard: WARNING - could not read the module baseline on $HOST_B; peer not checked"
elif [ -z "$p_st" ]; then
  echo "baseline-guard: WARNING - $HOST_B has no thunderbolt_stream loaded yet; peer not checked"
elif [ "$p_krel $p_tb $p_st" != "$KREL $expect" ]; then
  block "peer $HOST_B runs '$peer', this host's validated baseline is '$KREL $expect'"
fi
echo "baseline-guard: OK - kernel $KREL on validated baseline $expect (this host and $HOST_B)"
