---
name: verify-dispatch-lease
description: Check a change to claim leases (coord.sh acquire, renew, release, expiry, the issue-pipeline feeder claim and batch claim helpers, scheduler dispatch claim use, worker expiry in harvest-workers.sh) against the TLA+ model and the real-code replay. Use when a diff touches the covered files listed below.
---

# Verify the dispatch lease

Property: a claim has one live owner, an expired lease is never revived, a failed batch gives back every member, and every claim ends in a worker or a release. Background, install, results and the open finding F1 (#3481): `README.md` in this directory.

## Covered files

- `engine/coord.sh`
- `engine/issue-pipeline.sh` (`pipeline_claim_*`, `pipeline_batch_claim_*`, `pipeline_batch_launch`, the claim calls in `dispatch()`)
- `engine/mac-autopilot/scheduler.d/dispatch.sh` (`dispatch_claim_prepare`, the claim steps of `dispatch()`)
- `engine/mac-autopilot/scheduler.d/harvest-workers.sh` (`coord_on_expire`, `coord_reconcile_scheduler_workers`)
- `engine/mac-autopilot/scheduler.d/harvest-station.sh` (`coord_reconcile_scheduler_worker_locked`)
- `engine/lib.d/dispatch-gates.sh` (`scheduler_issue_unit_inflight`)

All of them sit under the `^engine/` control-surface rule in `engine/state/risk-paths.json`; no separate entry is needed. `engine/related-tests.d/dispatch-lease.json` maps them to `verify-model.test.sh` and `verify.test.sh`.

Sync commit: 54b1cf8bea844d0ccce95d38233e18565b1ad6f3 (the model and replay matched the covered code there). `git diff 54b1cf8bea84 -- <covered files>` shows what changed since.

## Steps

1. If the diff touches no covered file, stop: not affected.
2. Run `engine/formal/dispatch-lease/verify.test.sh` for the CI-safe real-code replay, then `engine/formal/dispatch-lease/verify-model.sh` for TLC plus replay. CI runs `verify-model.test.sh` on the pinned v1.7.4 jar; local TLC setup is in the README.
3. Exit 0: the result equals the recorded expectations (this includes the open finding F1: `batch-keep-dropped-member` and `batch-keep-after-release` are `UNIT-CONTINUES`). If the diff changed what the model describes (a new claim step, a new exit path, a new renewal) but results still match, update `DispatchLease.tla` and `replay.sh` first, then re-run.
4. Exit 1: read the printed line.
   - A `REPLAY ... CHANGED` line where a guard result went to a bad value (`REVIVED`, `OWNED-TWICE`, `LEFT-RUNNING`, `STILL-OWNED`, `HELD rc=3`, `UNIT-KEPT`, `KEEP-DID-NOT-RUN`): the code now breaks the property. That is a bug: report it with the replay output as the reproduction. Do not edit the expectations to make it pass.
   - `batch-keep-dropped-member` and `batch-keep-after-release` went to `UNIT-STOPPED`: F1 was fixed. Confirm with `VERIFY_TRACE=1`, set `code-today` to PASS in `verify-model.sh` and `verify-model.test.sh`, update `EXPECTED_REPLAY` in `verify-model.sh` and `verify.test.sh`, and the README, in the same change.
   - `TLC ...: ERROR`: the model no longer parses or a constant is missing; fix the model.
   - Replay setup errors (unbound variable, missing function): the extraction in `replay.sh` no longer matches the code; fix the replay.
5. Report one of: in sync (no relevant change, checks pass), updated (model or replay changed with the code, checks pass), bug (code violates a property), blocked (TLC missing or model cannot be synced).
6. Move the sync commit above to the commit you verified only after step 3 or 4 confirms the model describes that code.

Read each TLC counterexample with the vendored `statechart` skill (`pstack_skill_md statechart` in `engine/matt-skills.sh`); copy none of its commands here.

## Break check

Copy `engine/` to a scratch directory and remove one guard per property, then run `FORMAL_AGENT_DIR=<scratch> engine/formal/dispatch-lease/verify.test.sh`. It must exit 1 with the named line:

- `coord_renew`: replace `if (( expires <= now )); then` (renew branch, `engine/coord.sh:449`) with `if false; then`: `renew-expired: REVIVED rc=0`.
- `_coord_expire_locked`: remove the `systemctl --user stop "$unit"` line (`engine/coord.sh:181`): `systemd-expiry-stops-unit: LEFT-RUNNING`.
- `pipeline_batch_claim_acquire`: remove the `coord_release_many` call on the unknown-status path (`engine/issue-pipeline.sh:204`): `batch-unknown-member: HELD rc=3`.
- `pipeline_claim_drop`: remove its `coord_release` call (`engine/issue-pipeline.sh:141`): `launch-failure-drop: STILL-OWNED`.

Nothing is edited in the repo.
