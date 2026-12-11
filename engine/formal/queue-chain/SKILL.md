---
name: verify-queue-chain
description: Check a change to the dependency queue flush, dependency wait cycles, hold rulings, recut rounds, self-fix attempts or repair rounds against their TLA+ models and real-code replay. Use when a diff touches the covered files listed below.
---

# Verify the queue chain

Rules: a queued dependency write is flushed at most once; a unit parked on a predecessor always has a releasing event, also in a wait cycle; a hold ruling that returns success leaves no hold; recut rounds, self-fix attempts and repair rounds are bounded. Models, results and scope: `README.md` in this directory.

## Covered files

- `engine/mac-autopilot/scheduler.d/dependencies.sh` (`dep_q_enqueue`, `dep_q_flush`, `dep_cycle_handoffs`, the pair path in `release_dependency_blocks_pass`)
- `engine/mac-autopilot/scheduler.d/units.sh` (`set_unit`, `units_update`)
- `engine/lib.d/recut.sh` (`route_to_recut`, `recut_loop_limit_reached`, `recut_loop_hold`)
- `engine/lib.d/hold-rule.sh` (`hold_rule_apply`)
- `engine/mac-autopilot/scheduler.d/self-check.sh` (`self_check_harvest`)
- `engine/mac-autopilot/scheduler.d/stop-loss.sh` (`repair_cap_admission`, `repair_rounds_since_ruling`)
- `engine/mac-autopilot/scheduler.d/dependencies-dead-root.sh` (`dep_predecessor_dead`)
- `engine/mac-autopilot/scheduler.d/no-human-wait.sh` (`supervisor_parked_unpark_sweeps`)
- `engine/mac-autopilot/scheduler.d/dead-park-salvage.sh` (`dead_park_exit_candidates`)

`engine/related-tests.d/queue-chain.json` maps each of them to this directory's tests. They sit under the `^engine/` control-surface rule in `engine/state/risk-paths.json`.

Sync commit: 54b1cf8bea844d0ccce95d38233e18565b1ad6f3
54b1cf8bea844d0ccce95d38233e18565b1ad6f3. `git diff 54b1cf8bea84 -- <covered files>` shows what changed since.

## Steps

1. If the diff touches no covered file, stop: not affected.
2. Run `engine/formal/queue-chain/verify.test.sh` for the real-code replay. Run `engine/formal/queue-chain/verify-model.test.sh` for TLC plus the replay (CI downloads the pinned tla2tools v1.7.4; locally set `TLA_HOME` as in `README.md`, or the test prints BLOCKED and exits 0).
3. Exit 0: every TLC result and every replay line equals the recorded expectations. This includes `park-dep-dead` FAIL (the design before the #3483 fix) and `dep-dead-repeat-park-dead-predecessor: stage=implement-pending ... triage_routes=1 triage_comments=1`. If the diff changed what the model describes (a new queue entry point, a new retry counter, another hold step) but the results still match, update the `.tla` and `replay.test.sh` first, then re-run.
4. Exit 1: read the printed line.
   - A `TLC <cfg>: ... (expected PASS ...)` line that now fails, or a replay line where a bound was lost (`rounds=3`, `batches=1`, a cycle with no handoff, a hold that stays): the code now breaks the rule. That is a bug: report it with the replay output as the reproduction and file an issue. Do not edit the expectations to make it pass.
   - `park-dep-dead` now passes, or the dead-predecessor replay line went back to `stage=parked` or lost its triage route: the #3483 exit changed. Update `EXPECTED_TLC`, `expected-replay.txt` and the README finding in the same change.
   - Another `FAIL` config that now passes, or a replay line that moved the other way: the code was fixed or hardened. Confirm with `VERIFY_TRACE=1` and the replay, then update `EXPECTED_TLC` in `verify-model.sh`, `expected-replay.txt` and the README tables in the same change.
   - A replay stub error (`unbound variable`, `command not found`): the stubs no longer match the function; fix `replay.test.sh`.
5. Report one of: in sync, updated, bug, blocked (TLC missing or model cannot be synced).
6. Move the sync commit above to the commit you verified only after step 3 or 4 confirms the model describes that code.

Read each TLC counterexample with the vendored `statechart` skill (`pstack_skill_md statechart` in `engine/matt-skills.sh`); copy none of its commands here.

## Break check

Edit the covered file in your clone, run `verify.test.sh`, then restore it with `git checkout -- <file>`. Breaks that must be caught, one changed replay line each (run on 2026-12-11, all six exit 1): in `dep_q_enqueue` replace the `if [[ -n "${DEP_ROWS_TOUCHED[$1]:-}" ]]; then dep_q_flush; fi` line with `:` (`flush-accepted: batches=1`); in `route_to_recut` replace `if recut_loop_limit_reached "$n"; then` with `if false; then` (`recut-round-3: needs-recut kind=none rounds=3`); in `self_check_harvest` change `fixes < 2` to `fixes < 9` (`self-fix-2-fixes`); in `repair_cap_admission` change `rounds >= 2` to `rounds >= 9` (`repair-2-rounds-no-plan`); in `dep_cycle_visit` change `> 2` to `> 9` (`cycle-handoff-3: none`); in `hold_rule_apply` replace the final `state_requeue` with `true` (`hold-stop-loss-approve-keeps-hold: ... on_hold=true`).
