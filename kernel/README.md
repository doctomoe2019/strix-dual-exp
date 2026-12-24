# kernel/ — tbstream modules: which source is which

The TP2 pair runs on patched `thunderbolt` + `thunderbolt_stream` modules that
this repo carries. There is more than one generation of them in here and they
are **not** interchangeable. On 2026-12-24 the wrong one was deployed on both
hosts and cost a ~7x prefill collapse (canary 319 tok/s instead of ~2200)
while output stayed correct — nothing errored.

| Path | What it is | Status |
| --- | --- | --- |
| `candidate-b/` | **Baseline-B.** Full driver-directory sources as deployed on the mainline `7.3.0-rc3` kernel since 2026-10-05. The source of truth for "ours". | deployed (rc3) |
| `port-7.3.7/` | Baseline-B merged onto Ubuntu's 7.3.7 sources for the `7.3.0-23-generic` kernel. Local build tree, reproducible from `patches-port-7.3.7/`. | deployed (7.3.0-23) |
| `patches-port-7.3.7/` | The tracked delta of `port-7.3.7` against pristine 7.3.7 (`linux-hwe-7.3`, four files). | record |
| `patches/` | Delta of the **abandoned TX-coalescer generation** (`build-tree/`). Historical only. | do not deploy |
| `build-tree/` | That abandoned generation. `build-deploy.sh` no longer builds it. | do not deploy |
| `baselines.txt` | The validated module srcversions per kernel release. | gate |

`candidate-b` differs from the abandoned generation in `stream.c` (a newer
stream driver with RX polling and the busy-poll lock fix) and in `nhi.c` (a
backport of upstream `4d84caebab18`: push the next descriptor when a slot frees
on a no-interrupt ring). Without that `nhi.c` change bulk sends stall under
busy-polling — which is exactly the prefill collapse.

## Where modules live

`/lib/modules/<krel>/updates/thunderbolt/*.ko.zst`. depmod resolves `updates/`
before the kernel's own directory, and a kernel package update cannot overwrite
it. The stock copies stay untouched in `kernel/drivers/thunderbolt/`.

## Adopting a new distro kernel release

1. Get that kernel's own sources (`apt-get source linux-hwe-7.3` with `deb-src`
   enabled) and port: `kernel/port.sh port-<x> <pristine drivers/thunderbolt>`.
   Resolve any marked conflict (the known one is in `xdomain.c`; keep ours).
2. Add the kernel release to `source_tree_for()` in `build-deploy.sh`, then on a
   host with that kernel's headers: `PEER=1 kernel/build-deploy.sh <krel>`.
   It rebuilds in a scratch copy and deploys to `updates/` on both hosts.
3. Boot the kernel on both hosts, bring the stream up, and gate on the pair:
   ours-gold content hashes plus a FAST canary.
4. Record the srcversions in `baselines.txt`. Until then `build-deploy.sh`
   refuses to deploy the build and the baseline guard blocks `gufo-prod`.

## Rules that were learned the hard way

- **Build on the target kernel's own source directory.** Site sources built on
  older headers export stale symbol CRCs and the distro's `thunderbolt_net`
  refuses to load (`disagrees about version of symbol tb_ring_*`).
- **After a peer reboot, re-bring-up both sides.** One side attaching does not
  refresh the other side's configfs entry; its device node goes stale (`ENXIO`).
- **The boot default is a hard GRUB pin, and the kernel packages are marked
  manually installed.** Otherwise a newer ABI is autoremoved or booted with
  stock modules. `scripts/check-kernel-baseline.sh` is the safety net: it stops
  `gufo-prod` from starting on modules that are not in `baselines.txt`.

The Linux kernel is a read-only upstream. Nothing here is ever pushed to it.
