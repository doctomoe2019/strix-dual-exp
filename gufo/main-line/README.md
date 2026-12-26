# The main-line delta: gufo-org main plus the USB4 stream transport

Production runs `gufo-org/gufo` release tag `v0.45.0` (`3b440f24`, 2026-12-24)
plus this series, which lets `gufo serve` carry a TP=2 pair's tensor exchanges
over Linux's `thunderbolt_stream` (`/dev/tbstream*`). Upstream's own TP=2 is
RDMA-only.

The fork (branch `feat/tp2-tbstream`, `gufo/0001-feat-tp2-tbstream-wip.patch`)
is frozen as of 2026-12-24. None of its line commits are in main, and main
covers what it carried: its TP2 kernels, chunked HTTP and `100-continue`, a
chunked disk cache with a rank-1 peer store, BF16 PLE tables and vision on a
pair.

| Patch | What it adds |
| --- | --- |
| `0001` | The OS leaf `src/platform/os/usb4_stream.*` over `/dev/tbstream*`, and its CPU test |
| `0002` | `src/runtime/distributed/usb4_stream_communicator.*` and its single-host GPU test |
| `0003` | `--usb4-stream PATH` on `gufo serve`, from the CLI through to `CreatePairCommunicator`; the exchange bench's `--usb4-stream`, docs and tests |
| `0004` | The communicator's host waits block instead of spinning, as the RDMA communicator's do |

`0002` is `gufo-org/gufo#2032` (open and unreviewed; an outside contribution
that is in part our own earlier tbstream code) rebased onto
`src/runtime/distributed`: namespace and include paths only. `0004` is ours.

## Built artifacts in production

Two builds of this tree are in use, each on both hosts (`nix copy --to
ssh://<peer> <output>`):

- Qwen's unit, `gufo-prod.service`: `/nix/store/fh4s37ksnabzwz5ab09pllaf0zrjhbya-gufo-0.45.0`,
  reported as `gufo version 0.45.0 (83048da)`, built with
  `nix build .#release --cores 30 --max-jobs 1 --accept-flake-config -o result-main`
  from the tree that is now the local commits `789e4910`, `6321704e`,
  `83048da6` on `prod/tbstream-on-main` in `/root/gufo-main`. It does not
  carry `0004`.
- DeepSeek's unit, `gufo-ds41.service`: `/nix/store/wc99igd6vklkhlvh2b4jb63rn3sxiicb-gufo-0.45.0`,
  reported as `gufo version 0.45.0 (588c580)`, built the same way from
  `prod/ds41-preview-fix` in `/root/gufo-ds41`: the three commits above, the
  first-token fix `137b9d35` (`gufo/ds41-fix/`) and `588c5804`, which is
  `0004`.

The 0.45.0 rebase retains both
upstream's UTF-8 console sources and the USB4 sources in
`src/platform/os/CMakeLists.txt`; `83048da6` also records the USB4 refusal cases
in `text_scenarios.golden`. Results of the test and deployment are in
`HANDOVER-TBSTREAM.md` and, locally, in `evidence/main-probe/` and
`evidence/ds41-probe/`.

## Moving to a newer main

1. In `/root/gufo-main`: `git fetch upstream`, `git rebase upstream/main` onto
   the commit chosen (a release tag when one is due), fix conflicts. The
   interface is `TpCommunicator` in `src/runtime/distributed/`; the serve
   plumbing mirrors `--tp-rdma-device` through the CLI, `GufoTextLaunch`,
   `TpServeOptions`, `TpPair` and `CreatePairCommunicator`.
2. Run upstream's static gates on the changed files: `clang-format`,
   `rustfmt`, `tools/ci/check-docs.py`, `check-source-layout.py`,
   `check-runtime-libraries.py`, `check-dependencies.py`,
   `check-devlab-rules.py`, `check-extension-api.py`.
3. Build and test with production parked, never beside it:
   `scripts/probe-pair-main.sh` (park, start, stop, restore) drives a candidate
   on port 15005; `scripts/main-probe-smoke.py`, `scripts/perf-battery-common.py`
   and `scripts/main-probe-cache.py` are the checks. Gate on the gold content
   hashes in `HANDOVER-TBSTREAM.md`.
4. Regenerate this directory:
   `git -C /root/gufo-main format-patch -q <new-base>..HEAD -o /root/strix-dual-exp/gufo/main-line`
   (an absolute path: a relative one lands inside `/root/gufo-main`), then
   update the base and the artifacts above, secret-scan, commit, push.
