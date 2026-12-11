---
name: verify-release-pin
description: Check a change to the shared release channel (promote, rollback, compare-and-swap write) or to the pin persist step of pin-vecta against the TLA+ models and the real-code replay. Use when a diff touches the covered files listed below.
---

# Verify the release channel and the pin

Properties: the channel record never loses an acknowledged promote or rollback; a rollback restores the recorded prior SHA; an exit-3 candidate can be settled by `channel.sh show` (not a liveness check); the pin names only a SHA that passed build, check and preflight. Background, results and the open finding: `README.md` in this directory.

## Covered files

- `engine/release/channel.sh` (`channel_read`, `channel_event`, `channel_write`, `channel_promote`, `channel_rollback`, the flock)
- `tools/pin-vecta.sh` (resolve, publication check, build/check/preflight, refusal, `persist_engine_pin_state`)
- `engine/engine-pin.sh` (`write`, `record-selection`, `resolve`)
- `engine/lib.d/transport.sh` (`git_fetch_bounded`, used by `channel_fetch_record`)

Not covered: `engine/release/rollback.sh`, `tools/auto-pin.sh` scheduling. `engine/related-tests.d/release-pin.json` maps the covered files to `verify-model.test.sh` and `verify.test.sh`.

Sync commit: 54b1cf8bea844d0ccce95d38233e18565b1ad6f3 (the model, the replay and the line numbers in the README match the covered code there). `git diff 54b1cf8bea84 -- <covered files>` shows what changed since.

## Steps

1. If the diff touches no covered file, stop: not affected.
2. Run `bash engine/formal/release-pin/verify.test.sh` (replay only, no TLC), then `bash engine/formal/release-pin/verify-model.sh` (TLC on ten configs plus the replay).
3. Exit 0: every result equals the recorded expectation, including the open finding F1 (`stale-rollback` FAIL, replay `stale-rollback: ACCEPTED`). If the diff changed what the model describes (a new step, a new check, a changed order) but results still match, update the `.tla` files and `replay.test.sh` first, then re-run.
4. Exit 1: read the printed line.
   - `TLC <cfg>: FAIL (expected PASS)` for `real`, `real-samehost`, `live-guard` or `pin-real`, or a replay line that went from REFUSED/LOST/SETTLED/RESTORED to something else: the code now breaks a property. That is a bug: report it with the replay output as the reproduction, open an issue, and do not edit the expectations.
   - `stale-rollback` became PASS or the replay line became REFUSED: F1 was fixed. Confirm with `VERIFY_TRACE=1` and the replay, then update `EXPECTED_TLC` and `EXPECTED_REPLAY` in `verify-model.sh`, `EXPECTED_REPLAY` in `verify.test.sh`, the asserted lines in `verify-model.test.sh`, and the README tables in the same change.
   - A broken-variant config (`no-lock`, `no-lease`, `wrong-target`, `no-readback`, `no-check-guard`) became PASS: the invariant lost its power; fix the model.
   - Replay prints `CHANGED`: the stubs or the shim no longer match the script; fix the replay.
5. Report one of: in sync, updated, bug, blocked (TLC missing or the model cannot be synced).
6. Move the sync commit above only after step 3 or 4 confirms the model describes that code.

Read each TLC counterexample with the vendored `statechart` skill (`pstack_skill_md statechart` in `engine/matt-skills.sh`); copy none of its commands here.

## Break check

Copy `engine/release`, `engine/lib.d`, `engine/engine-pin.sh`, `engine/git-fetch-measure.sh` and `tools/pin-vecta.sh` to a scratch directory inside a clone (not /tmp), keeping those relative paths (`lib.d/transport.sh` runs `engine/git-fetch-measure.sh` from the copy or, failing that, from the surrounding clone's top level; without it the first `channel.sh init` dies with `shared store fetch failed`), then change `channel_write` to push without the lease (replace `--force-with-lease="$channel_ref:$expected"` with `--force`). Run `FORMAL_REPO_DIR=<scratch> bash engine/formal/release-pin/verify.test.sh`. It must exit 1 with `concurrent-promote-rollback: CHANGED`. A second scratch change: delete the `if ((build_status != 0 || check_status != 0 || preflight_status != 0)); then` block in `tools/pin-vecta.sh`; the replay must exit 1 with `pin-preflight-fail: CHANGED`. Nothing is edited in the repo.
