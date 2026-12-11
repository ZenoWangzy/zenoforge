# Queue-chain formal model (#3471)

Properties checked, each with the harm it prevents:

| Rule | Harm if it breaks |
|---|---|
| A queued dependency write is flushed at most once, and a batch holds at most one stage write per unit (`FlushOnce`, `OneStagePerBatch`) | a refused batch is replayed on top of a committed one: counters double, history duplicates |
| A unit parked in `blocked-external` always has a releasing event, including when the waits form a cycle (`EveryCycleBroken`). A `dep-dead-repeat` park does not: its only exit is delivery of a predecessor proved dead (`ParkedHasExit`, open finding F1, #3483) | two or more units wait on each other forever, or a unit stays parked with nothing to release it |
| A hold ruling that reports success leaves no hold, and a hold released before the ruling is recorded (`RuleReleasesHold`, `ReleaseRecorded`) | the ruling returns 0 and the issue stays on-hold, or a release leaves no trace |
| Recut rounds, self-fix attempts and repair rounds are bounded between rulings (`RecutBounded`, `SelfFixBounded`, `RepairBounded`) | a ticket loops through recut, self-fix or repair without end |

`WaitingStates.tla` in `engine/formal/unit-lifecycle/` bounds the exits per wait reason. This directory models the commands and their side effects that sit behind those exits.

Run `bash engine/formal/queue-chain/verify.test.sh` for the real-code replay (about 45 s, no TLC). Run `bash engine/formal/queue-chain/verify-model.test.sh` for TLC plus the replay; it exits 0 with a BLOCKED line when TLC is missing outside CI. In CI the test installs the pinned tla2tools v1.7.4 (sha256 checked), the same way `engine/formal/unit-lifecycle/verify-model.test.sh` does. `bash engine/formal/queue-chain/verify-model.sh` is the same check without the CI jar download: exit 0 means every result matches, 1 means a result changed, 2 means TLC is not installed. `VERIFY_TRACE=1` prints each counterexample. Read counterexamples with the vendored `statechart` skill. How to use the result: `SKILL.md`.

To run TLC locally set `TLA_HOME` to a directory with `jre/bin/java` and `tla2tools.jar` (default `~/.local/opt/tla`); install steps are in `engine/formal/dispatch-claim/README.md`.

## Model to code

`FlushQueue.tla`

| Model | Code |
|---|---|
| `Enqueue` | `set_unit` queue branch (`scheduler.d/units.sh:116`) calls `dep_q_enqueue` (`scheduler.d/dependencies.sh:289`); the queue is on between `dependencies.sh:454` (`SET_UNIT_QUEUE=1`) and `dependencies.sh:583` (`SET_UNIT_QUEUE=0`) |
| flush first (`FlushFirst`, `touched`) | `dependencies.sh:290-293`: a stage write to a unit in `DEP_ROWS_TOUCHED` calls `dep_q_flush` before it is appended |
| `FlushAll` | `dep_q_flush` (`dependencies.sh:296`) called at `dependencies.sh:480`, `491`, `572`, `582` and from `dep_now` (`dependencies.sh:330`) |
| `Flushed`, batch accepted | `units_update -f` (`dependencies.sh:312`, `scheduler.d/units.sh:136`): one transactional write under the scheduler lock |
| `Flushed`, batch refused, replay one by one | `dependencies.sh:315-318`: `set_unit` per write with `SET_UNIT_QUEUE=0`; each can be refused again |
| `CommitThenFail` (broken variant only) | a batch that commits and still returns non-zero. `write_state` (`scheduler.d/reports.sh:55`) returns non-zero only before `mv` or when `mv` fails, so the real code cannot do this; the variant shows why `FlushOnce` depends on it |

`WaitCycle.tla`

| Model | Code |
|---|---|
| `blockedOn` | `.blocked_on` of each `blocked-external` unit (`park_blocked`, `dependencies.sh:36`) |
| `Pass` pair path (`PairBreak`) | `DEP_BLOCKED_PAIR_COUNTS` at `dependencies.sh:394-398`, used at `dependencies.sh:516-524`: `unblock_unit`, or `to_supervisor` for the higher issue when the wait is real. Covered by `engine/mac-autopilot/dependencies-onepass.test.sh` (latched cycle cases) |
| `Pass` handoff (`CycleHandoff`) | `dep_cycle_handoffs` (`dependencies.sh:367`) and Tarjan `dep_cycle_visit` (`dependencies.sh:335`, components of three or more at line 360); the highest issue of the component goes to `to_supervisor` at `dependencies.sh:509-513` |

`RetryBound.tla`

| Model | Code |
|---|---|
| `RouteRecut` | `route_to_recut` (`engine/lib.d/recut.sh:455`): `recut_loop_limit_reached` (`recut.sh:475`, `486`) then `.recut_rounds + 1` (`recut.sh:479`), limit `RECUT_LOOP_LIMIT` default 3 |
| `RouteRecut` at the limit | `recut_loop_hold` (`recut.sh:496`): `hold_issue --kind recut-loop --expires 168h --stage-before ready-for-agent` (`recut.sh:503`) |
| `HoldExpires` | `hold_sweep` expiry path (`engine/lib.d/holds.sh:644`, `704-715`): the issue resumes at `stage_before` and `recut_rounds` is not cleared. Read from the code, not replayed: `hold_sweep` is not run by `replay.test.sh` (see `recut-after-hold-expiry` below) |
| `RecutRuling` | a size waiver (`scheduler.d/locks-views.sh` `rule_entry`) or a completed split (`complete_recut_parent`) clears `recut_rounds` (comment at `recut.sh:495`) |
| `SelfFix` | `self_check_harvest` (`scheduler.d/self-check.sh:380-383`): `self_check_fixes < 2` sets `self_fix_pending`, otherwise `self_check_red_to_repair` (`self-check.sh:347`); the counter rises at dispatch (`self-check.sh:435`) |
| `ReviewReset` | `.self_check_fixes=0` on a review or re-review transition (`self-check.sh:741`) |
| `RepairStart`, `HardStart`, `ToSupervisor` | `repair_cap_admission` (`scheduler.d/stop-loss.sh:398-433`) with `repair_rounds_since_ruling` (`stop-loss.sh:386`); called from dispatch for repair work but not for a self-fix resume (`self-check.sh:543`) |
| `SupervisorRuling` | the ruling stages in `stop-loss.sh:388` (`supervisor-arbiter`, `supervisor-requeue`, `supervisor-approve`, `advisor-ruling`, `review-approve`) |

`ParkExit.tla`

| Model | Code |
|---|---|
| `Die` | `dep_predecessor_dead` (`scheduler.d/dependencies-dead-root.sh:2`): closed undelivered, no open PR, no live worker, no live child |
| `ReleaseOnce` | `dep_dead_sweep` second branch: `dep_stop_waiting` (`dependencies.sh:630-631`, `239-242`) |
| `BlockAgain` | the worker reports `BLOCKED-ON` the same predecessor; `park_blocked` (`dependencies.sh:10-38`) |
| `ParkRepeat` | `dep_dead_sweep` third branch: `.stage="parked" | .parked_reason="dep-dead-repeat"` and a line in `alerts/events.md`, no `to_supervisor` (`dependencies.sh:633-635`); `EscalateOnRepeatPark` is the design that adds the request |
| `ReleaseDelivered` | `dep_dead_unpark` first branch (`dependencies.sh:647-652`) and the release loop (`dependencies.sh:505-508`) |

`HoldRule.tla`

| Model | Code |
|---|---|
| `Pre` | `hold_rule_apply` pre-release (`engine/lib.d/hold-rule.sh:108-110`) when `HOLD_RULE_ALLOW_RELEASE=1` (`hold-rule.sh:45`) or the action is `recut`; the release record is built at `hold-rule.sh:105-107` and lands in the same `state_requeue` patch |
| `Rule` | `bash scheduler.sh --rule` (`hold-rule.sh:112`) |
| `Final` | re-read and second `state_requeue` (`hold-rule.sh:115-120`), skipped after a pre-release because `state` is cleared at `hold-rule.sh:110` |

## Configs and results

TLC results below are from tla2tools v1.8.0 (local); the CI test runs v1.7.4. `verify-model.sh` prints each result with its distinct state count.

| Config | World | TLC | Distinct states |
|---|---|---|---|
| `flush-queue` | code today | PASS | 837 |
| `flush-no-flush-first` | `dep_q_enqueue` never flushes before a second stage write | FAIL `OneStagePerBatch` | 20 |
| `flush-commit-then-fail` | a refused batch had already committed; not reachable in the real code (`write_state` is atomic), so `FlushOnce` is an assumption check, not a check of a reachable break | FAIL `FlushOnce` | 7 |
| `wait-cycle` | code today, four issues, every wait graph | PASS | 381 |
| `wait-no-handoff` | `dep_cycle_handoffs` removed | FAIL `EveryCycleBroken` | 297 |
| `wait-no-pair-break` | pair path removed | FAIL `EveryCycleBroken` | 272 |
| `retry-bound` | code today, eight steps | PASS | 245 |
| `retry-no-recut-check` | `recut_loop_limit_reached` removed | FAIL `RecutBounded` | 12 |
| `retry-no-fix-check` | `self_check_fixes < 2` removed | FAIL `SelfFixBounded` | 22 |
| `retry-no-repair-cap` | `repair_cap_admission` removed | FAIL `RepairBounded` | 45 |
| `park-dep-dead` | code today: the repeat park is released only by delivery | FAIL `ParkedHasExit` (open finding F1, #3483) | 7 |
| `park-dep-dead-escalate` | the repeat park also asks the supervisor | PASS | 7 |
| `hold-rule-allowlisted` | allowlisted hold, pre-release then ruling | PASS | 6 |
| `hold-rule-stop-loss` | ruling that leaves the hold, released by the final step | PASS | 6 |
| `hold-no-final-release` | final step removed | FAIL `RuleReleasesHold` | 5 |
| `hold-no-release-record` | pre-release writes no `hold_release_rulings` entry | FAIL `ReleaseRecorded` | 2 |

## Replay of the real code

`replay.test.sh` sources the real `scheduler.sh` in library mode and the real `lib.d/hold-rule.sh`; the real `dep_q_enqueue`, `dep_q_flush`, `set_unit`, `units_update`, `write_state`, `dep_cycle_handoffs`, `repair_cap_admission`, `self_check_harvest`, `route_to_recut`, `recut_loop_limit_reached`, `recut_loop_hold` and `hold_rule_apply` run on a scratch ledger. Only external calls are stubbed: GitHub label and state writes (`state_read`, `state_requeue`, `issue_transition`, `hold_issue`, `state_merge`), the supervisor inbox (`to_supervisor`), provider quota (`hard_implementer_fields`, `provider_runtime_ready`), and `scheduler.sh --rule` in the hold case. `dep_predecessor_dead` is real too: only its GitHub reads are stubbed (`scheduler_issue_state`, `tick_prs`, `gh_issue_subissues_cached`, `gh_key_cache_repo`, `gh`). Not run, only simulated: `hold_sweep` expiry (`recut-after-hold-expiry` uses a stub `implement_failed` that sets the state back to `ready-for-agent`, and the stubs `hold_issue`, `issue_transition`, `state_merge`). `units_update` is wrapped to count batches and to refuse them on demand. The expected lines are in `expected-replay.txt`.

| Line | What it pins |
|---|---|
| `flush-accepted` | three writes for one unit (one plain, two stage writes): two batches, so the second stage write flushed first; each counter is 1 |
| `flush-batch-refused` | every batch refused: replay one by one still applies each write exactly once; queue empty after the flush |
| `cycle-handoff-3`, `cycle-handoff-4` | the highest issue of a 3-cycle and of a 4-cycle is handed off; `cycle-handoff-2` is none (the pair path owns it) |
| `repair-1-round` ... `repair-after-hard-tier` | one failed round admits; two with no plan go to the supervisor; two with a plan escalate to the hard tier; after a hard-tier failure the supervisor gets it |
| `self-fix-0-fixes` ... `self-fix-2-fixes` | a red self-check with 0 or 1 fixes sets `self_fix_pending`; with 2 it routes to `repair-pending` |
| `recut-round-1` ... `recut-after-hold-expiry` | rounds 1 and 2 route to `needs-recut`; round 3 holds with kind `recut-loop`; `recut-after-hold-expiry` simulates the expiry (a stub puts the state back to `ready-for-agent`; `hold_sweep` does not run) and shows only that `route_to_recut` at 2 rounds holds again. That `recut_rounds` survives a real expiry is read from `holds.sh`, not replayed: if `hold_sweep` started to clear it, this line would not notice |
| `dep-dead-repeat-park-dead-predecessor` | the real sweeps park a unit on a dead predecessor, and three rounds of `dep_dead_sweep`, `dep_dead_unpark`, `dep_hold_parked`, `supervisor_parked_unpark_sweeps` leave it parked with `supervisor_calls=0` and no `dead_park_exit_candidates` row (finding F1) |
| `dep-dead-repeat-park-delivered-predecessor` | the same park is released once the predecessor is delivered |
| `hold-allowlisted-requeue` | the hold is released before the ruling and a release record exists |
| `hold-stop-loss-approve-keeps-hold` | a ruling that leaves the hold is followed by the final release |
| `hold-pre-release-refused` | a failed pre-release returns 1 and `scheduler.sh --rule` is not run |
| `hold-rule-refused-after-release` | observed behavior, not a promise: when `--rule` fails after the pre-release, the hold stays released, no ruling is applied, `hold_rule_apply` returns 1 and the release is recorded. `hold_rule_decide` runs `--rule-check` first (`hold-rule.sh:90-95`), so only a race between check and apply reaches it. Recut rounds persist, so a re-entered recut stops at the limit again |

## Findings

**F1 (open, #3483, product code untouched).** A unit parked as `dep-dead-repeat` has one releasing event, delivery of its predecessor, and the park only happens after `dep_predecessor_dead` proved that predecessor can never deliver. No sweep releases it or asks the supervisor. Counterexample (`park-dep-dead`): the predecessor dies, the unit is released once, blocks on it again, parks. The replay reproduces it on the real functions: `stage=parked ... supervisor_calls=0`. `park-dep-dead-escalate` shows the fix design passes. `engine/formal/unit-lifecycle/WaitingStates.tla` lists `parked/dep-dead-repeat` in `KnownParks` as a baseline gap, so `NoUnexpectedGaps` does not report it. The dashboard text for this park (`engine/mac-autopilot/dashboard_ready_queue.py:16`) calls it a terminal park: it is released only when the predecessor is later delivered, and otherwise stays parked. `token-hard-park` is worded the same way (permanent, no automatic release). So the missing exit may be a design choice, not an oversight. #3483 asks to escalate it to the supervisor, which changes that design; its decision owner must confirm that, so read F1 as a request to change the design and not as a defect proven against the code. When #3483 is fixed, set `park-dep-dead` to PASS in `verify-model.sh`, update `expected-replay.txt`, and remove F1 here.

No other counterexample on the current code: every other rule above holds, and each of those invariants fails on its broken variant.

Not modeled, so no claim: a 3-cycle whose highest issue is skipped by an earlier `continue` in the pass (`size_recut_pending`, an undeclared stack, an awaiting-release wait) keeps its handoff for the next pass, and those states leave `blocked-external` by their own route. Other park reasons (`supervisor-park`, `main-red-guard`, `token-hard-park` and the rest) are in `engine/formal/unit-lifecycle/WaitingStates.tla`; only `dep-dead-repeat` is modeled here.

## Scope

Verified: one ledger, the queue between its first enqueue and a flush, up to 4 writes and 2 units; wait graphs over 4 issues with one predecessor each; the three retry counters over 8 steps; one `dep-dead-repeat` unit and one predecessor that is live, dead or delivered; one `hold_rule_apply` call with each step failing in turn.

Not verified: lock contention between the tick, refill and station passes; a pass that exits between `dependencies.sh:454` and `583` (the code has no early return there, so no queue is left behind, which the model does not prove); delivery and dead-predecessor release (`dep_dead_sweep`, `dep_dead_unpark`); the hold sweep's owner liveness and renewal rules; `park_label_sweep`; a hard-tier repair that fails before its first write-start (`hard_attempts` stays 0, so admission repeats); `GUARDED_RECUT_RESUME_MAX` round trips (`scheduler.d/recut-reopen.sh:335`); the `write_state` atomicity that `FlushOnce` assumes. The invariant that guards the real code against a replayed batch is `OneStagePerBatch`; `FlushOnce` only holds because of that atomicity.
