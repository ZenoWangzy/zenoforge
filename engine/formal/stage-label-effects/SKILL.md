---
name: verify-stage-label-effects
description: Check a change to issue_transition, the guarded_write label path, the closing writers or the reopen sweep against the stage-label-effects TLA+ model and its real-code replay. Use when a diff touches the covered files listed below.
---

# Verify stage label effects

Property: failed, partial and retried GitHub label writes, hand edits, closes and reopens never leave a ticket with two stage labels after a pipeline attempt, a lost terminal record, or a false trip through the reopen sweep. Background, install and results: `README.md` in this directory.

## Covered files

- `engine/lib.d/issue-state.sh` (`issue_transition`, `issue_transition_allowed`, `issue_transition_live_label_state`, `issue_transition_rollback_snapshot`, `state_requeue`, `issue_reconcile_closed_state`)
- `engine/lib.d/guarded-write.sh` (the `issue edit` path and REST fallback)
- `engine/lib.d/transport.sh` (the `gh` wrapper's post-success stage record)
- `engine/lib.d/sweeps.sh` (`sweep_reopened_issues`)
- `engine/lib.d/blocker-recovery.sh` (`blocker_close_not_planned`)
- `engine/lib.d/conclude-run.sh` (deployed close, final close)
- `engine/lib.d/main-red.sh` (`main_red_reopen_ticket`)
- `engine/run-triage.sh` (close then `closed_by_pipeline`)
- `engine/lib.sh` (`ISSUE_TRANSITION_TABLE`, `ALL_STATE_LABELS`)

All of them sit under the `^engine/` control-surface rule in `engine/state/risk-paths.json`; no separate entry is needed. `engine/related-tests.d/stage-label-effects.json` maps them to this model's tests.

Sync commit: 9b7f42615ab269e6cc9538522addfa8a1769433f (the base of the #3497/#3498 fix; `replay.test.sh` and `verify.test.sh` matched the covered code there). `git diff 6fcac00edc63 -- <covered files>` shows what changed since.

## Steps

1. If the diff touches no covered file, stop: not affected.
2. Run `bash engine/formal/stage-label-effects/replay.test.sh` (no TLC). Then run `bash engine/formal/stage-label-effects/verify-model.sh` (TLC plus replay, about 75 seconds); CI runs `verify.test.sh` on the pinned jar.
3. Exit 0: results equal the recorded expectations, including the open finding F1 #3496 (F2 #3497, F3 #3498 and F4 #3506 are fixed; their configs pass). If the diff changed what the model describes (a new write step, a new close path, a new reopen path) but results still match, update `StageLabelEffects.tla` and `replay.test.sh` first, then re-run.
4. Exit 1: read the printed line or diff.
   - `TLC ...: FAIL (expected PASS)` or a replay line where a guard that held now fails: the code now breaks a property. That is a bug: report it with the replay output as the reproduction. Do not edit the expectations to make it pass.
   - A finding config turned PASS, or a finding's replay line changed to the good value: the code was fixed. Confirm with `VERIFY_TRACE=1` and the replay, then update the expected block in `replay.test.sh`, the config tables in `verify-model.sh` and `verify.test.sh`, the README tables and the open-finding list in the same change.
   - `allowed-table: DRIFTED`: `ISSUE_TRANSITION_TABLE` or a reason guard changed. Run `bash gen-allowed.sh`, replace the `Allowed` block in `StageLabelEffects.tla` with its output, re-run TLC, and check whether a result changed.
   - A replay line prints `unexpected fake gh call`: the fake `gh` in `replay.test.sh` no longer covers a call the real functions make; extend the fake.
5. Report one of: in sync (no relevant change, checks pass), updated (model or replay changed with the code, checks pass), bug (code violates a property), blocked (TLC missing or model cannot be synced).
6. Move the sync commit above to the commit you verified only after step 3 or 4 confirms the model describes that code.

Read each TLC counterexample with the vendored `statechart` skill (`pstack_skill_md statechart` in `engine/matt-skills.sh`); copy none of its commands here.

## Break check

Copy `engine/` to a scratch directory under `$HOME`, edit the copy of `lib.d/issue-state.sh` so the label write never removes the old stage label (replace `[ "$keep" = 1 ] || edit_args+=(--remove-label "$label")` with `[ "$keep" = 1 ] || true`), then run the copy's `formal/stage-label-effects/replay.test.sh`. It must exit 1 with a diff on `write-replaces-labels` and the labels after the sweep lines. Nothing is edited in the repo. Last run 2026-12-11: exit 1.
