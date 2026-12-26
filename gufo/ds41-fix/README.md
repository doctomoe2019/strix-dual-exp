# The DeepSeek first-token fix for the main-line pair

One commit on top of production's series, for the DeepSeek unit only. It is
not on `prod/tbstream-on-main` and was not pushed to any gufo remote.

| Item | Value |
| --- | --- |
| Patch | `0001-fix-deepseek41flash-draw-a-pair-s-first-DSpark-ancho.patch` |
| Base | `83048da6`, the head of `prod/tbstream-on-main` in `/root/gufo-main` (the source of production's binary) |
| Commit | `137b9d35` on `prod/ds41-preview-fix`, a worktree of `/root/gufo-main` at `/root/gufo-ds41` |
| Artifact | `/nix/store/wc99igd6vklkhlvh2b4jb63rn3sxiicb-gufo-0.45.0`, reported as `gufo version 0.45.0 (588c580)`, on both hosts. It carries this fix and, as commit `588c5804` on top of it, the USB4 stream communicator's blocking host waits (main-line `0004`). The fix alone was `/nix/store/9v0krs0s7bs4nsz0c42a5wxnd5nxkdiv-gufo-0.45.0`, `0.45.0 (137b9d3)` |
| Used by | `gufo-ds41.service` (its drop-in `50-binary.conf`). Qwen production keeps `/nix/store/fh4s37ksnabzwz5ab09pllaf0zrjhbya-gufo-0.45.0` |

## The defect

With the DSpark drafter on a TP=2 pair, a sampled request at plain softmax
sampling (temperature above 0, `top_p` 1, which is the DeepSeek model's
default in gufo) can fail with HTTP 500, `first-token preview disagrees with
decoding`.

- Before its first decode step the scheduler publishes a preview of the first
  token (`PreviewFirstToken` in `src/models/deepseek41flash/runner.cpp`): for
  such a request the device's draw, a Gumbel value keyed by the sampler's RNG
  state (`ds41_session_draw`, `kernels/rocm/ds41_draw.hpp`).
- On one host the first DSpark cycle draws its anchor with the same keyed
  draw (`prepare()` in `runtime/v41_session.cpp`, `c.keyed`).
- On a pair the cycle is never keyed (`!s->engine->tp`), so the anchor was a
  host sampler draw (`DsparkSamplerBridge::Sample`, an inverse-CDF draw): a
  different sample from the same distribution. When the two differed, the
  scheduler threw.

The defect is in gufo v0.45.0 and on upstream `main`. Nothing in our USB4
stream series is involved.

## The fix

`prepare()` decides the anchor's draw by what the request draws from
(`DrawTemperature`) instead of by `c.keyed`: on a pair the anchor is now the
keyed device draw as well, the one the preview took. The rows after the
anchor keep the pair's sampled-block design. On one host nothing changes: the
two conditions coincide there. Both ranks draw the same token because a pair's
activations are bit-identical on both ranks and to one host (upstream's
"TP2 exactness").

## Measured, 2026-12-25, `UD-Q2_K_XL` with the drafter, four sessions

`scripts/ds41-sample-matrix.py`: two routes (`/v1/chat/completions`,
`/v1/messages`) x four prompts x seeds 1-3 per sampling setting.

| Requests per route | Binary in production | Patched |
| --- | ---: | ---: |
| Default sampling (temperature 1, top_p 1) | 3 of 12 fail | 0 of 12 |
| temperature 0.7 | 3 of 12 fail | 0 of 12 |
| top_p 0.95 | 0 of 12 fail | 0 of 12 |
| temperature 0 | 0 of 4 fail | 0 of 4 |
| Default sampling, thinking off | 0 of 4 fail | 0 of 4 |

Before the fix the failures fell on one seed out of three: the preview's
Gumbel noise depends on the key and the token alone, so for one seed it
favours the runner-up token across prompts with similar openings. Over the
two sampled plain-softmax settings that is 6 failures in 32 requests.

After the fix: 86 requests, none failed; the same seed repeats its text
exactly; the three greedy gold contents hash as before (`r1-0`
`f51906043f753552`, `r1-1` `9a2cafecc3673bf0`, `r2-0` `d265daf817d3831e`);
smoke 7/7 and the thinking checks 7/7. Evidence (local):
`evidence/ds41-probe/window-w5-fix.log`.

## Without the fix

Send `temperature: 0`, or any `top_p` below 1 (both draws are then the host
sampler's), or run without the drafter.

## Build

With production parked, in `/root/gufo-ds41`:

```sh
nix build .#release --no-link --print-out-paths --cores 30 --max-jobs 1 --accept-flake-config
```

334 s on 2026-12-25. `scripts/ds41-fix-window.sh` runs the whole validation:
the baseline matrix on production's binary, the build, and the matrix, gold,
smoke and thinking checks on the patched pair, restoring production at the
end. After any change regenerate this directory:
`git -C /root/gufo-ds41 format-patch -q <base>..HEAD -o gufo/ds41-fix`, update
the table above, secret-scan, commit, push. When production moves to a newer
main, cherry-pick `137b9d35` onto that base and build it again in a parked
window. Never push this branch.
