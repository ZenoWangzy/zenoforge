# Unit lifecycle and merge-lane model

The lifecycle model checks that each ledger row has one declared stage and that every non-terminal stage can reach a terminal stage. The merge-lane model checks that the full tick, refill and station callers never run overlapping passes.

Run `bash engine/formal/unit-lifecycle/verify.test.sh` for the original real-code replay and table drift check. `bash engine/formal/unit-lifecycle/verify-model.test.sh` runs TLC and both replays; it exits successfully without TLC locally. In CI the test installs a pinned TLC release if necessary. Set `VERIFY_TRACE=1` to print TLC counterexample traces.

To run TLC, set `TLA_HOME` to a directory containing `jre/bin/java` and `tla2tools.jar`.

## Model to code

| Model | Code |
|---|---|
| `Stages`, `Initial`, `Escalation`, and `Edges` | `engine/state/scheduling-policy.json` `state_machine`; `gen-edges.sh` generates the TLA+ edge block and `table-drift.test.sh` checks it. |
| `Terminal` | `SCHEDULER_UNIT_TERMINAL_STAGES` in `engine/lib.d/dispatch-gates.sh`. |
| `ExactlyOneStage` | Ledger row shape and unique ids checked by `state_schema_ok` in `engine/mac-autopilot/scheduler.d/locks-views.sh`. |
| `Move` and `LegalEdge` | Stage table with escalation allowed from non-legacy stages. |
| `Try`, `Take`, `Skip`, `Release` | `run_merge_lane` flock and its tick, refill and station callers in `engine/mac-autopilot/scheduler.sh` and `engine/mac-autopilot/scheduler.d/merge-lane.sh`. `Release` covers both normal completion and process exit, which both release the flock. |
| `OnePass` | `run_merge_lane_pass` is called only inside the held lane lock. |
| `DispatchHeld`, `QueueWaits` | Hold reasons in `scheduler.d/dispatch.sh`, `self-check.sh`, `dispatch-queue.sh` and `aged-pr-reservations.sh`. The waiting replay compares the model to the logged literal reasons. |
| `WaitingFields` | Self-check and precheck processes, CI admission and deferred checks, dependency delivery, footprint and priority holds, handoffs, reviewer and advisor waits, refused PR creation, supervisor ruling waits, recuts and release bookkeeping in `scheduler.d/`. |
| `Parked` | The writers of `.stage="parked"`, `park_fields`, and the legacy classification in `scheduler.d/park-label-sweep.sh`. The replay checks literal park reasons against the model. |
| `gate-wait` | `engine/bin/luna` and `engine/bin/zc` create the marker; `engine/bin/worker` stops a worker whose queue deadline expires. |
| `self-fix-pending`, `self-fix-record-missing` | `self_check_harvest` admits from `session_ids.repair`; the missing-session repair path reads either `sessions.repair` or the legacy ID. The replay covers a missing file with a record, a present file, and the legacy shape with no record. |

## Waiting-state reachability

`WaitingStates.tla` extends `UnitLifecycle.tla` and carries a representative ledger stage for each waiting observation. It checks the original `ExactlyOneStage` invariant and uses `LegalEdge` for retirement and the missing-session repair transition. `BoundedExit` asks whether a progressing or terminal state is reachable from each waiting state within three modeled transitions. TLC enumerates combinations of session present or missing, command accepted or refused, PR open, closed or absent, the other hold condition available or blocked, and a deadline expired or not. A closed PR retires a unit only when its retirement route is available; handoffs and release bookkeeping have separate cases.

The invariant fails on the current engine. The missing-session replay requires the repair transition and its history event for both recorded and legacy IDs; the old repeated refusal fails the test. A separate configuration disables that transition to reproduce #2022 as an expected model counterexample. The size-recut `needs-advisor` state has a fixed handoff to the advisor and a negative configuration that reproduces its prior dead end (#2075). A legacy row with a present session file but no `sessions.repair` remains a known gap. The other known or conservatively unconfirmed gaps remain explicit in `KnownGap`; `NoUnexpectedGaps` fails on a new gap outside that baseline. In particular, the hard-token park can remain parked, and a legacy supervisor park lacks the recorded event required by the 24-hour sweep.

This is a finite abstraction of observed reasons and source-backed exits, not a proof that all concrete executions finish. Environment values stay fixed during a check, and a deadline is modeled separately before and after expiry: no fixed relationship between elapsed seconds and scheduler ticks is assumed. The bound counts modeled transitions, not a measured wall-clock or scheduler-tick guarantee. Generic hold and park exits represent a cleared condition; an unconfirmed park is not given such an exit. Successful ledger writes and scheduler invocations are assumed. The initial-state counterexamples identify a state and environment with no modeled bounded exit; the real-code replay checks both missing-session record shapes.

## Configurations and results

| Config | World | Expected TLC result |
|---|---|---|
| `lifecycle` | Current scheduling policy, two units | PASS |
| `merge-no-lock` | Three callers with the lane lock disabled | FAIL: two callers can enter a pass together |
| `merge-flock` | Three callers with the lane flock enabled | PASS |
| `waiting-missing-session` | Pending self-fix, missing session, #2022 fix present | PASS |
| `waiting-missing-session-bug` | The #2022 repair transition disabled in the model | FAIL: the old missing-session dead end |
| `waiting-missing-session-record` | A legacy self-fix without `sessions.repair` and with a missing session file | PASS: routes to repair (#2039) |
| `waiting-recovered-session` | Pending self-fix, present session and accepted command | PASS |
| `waiting-size-recut-needs-advisor` | A size-recut unit whose issue needs advisor and has no live worker | PASS: retires the scheduler unit for advisor handoff (#2075) |
| `waiting-size-recut-needs-advisor-bug` | The #2075 handoff disabled in the model | FAIL: the old no-exit state |
| `waiting-all` | Every waiting state and modeled environment | FAIL: current bounded-exit gaps (#2025) |
| `waiting-adverse` | The same state space, excluding the recorded gaps | PASS: no unrecorded gaps |

The lifecycle result reflects the current policy: #1053 made the four active worker stages non-legacy, so each has an allowed escalation path to a terminal stage. The older #1055 guide's expected `WayOut` finding no longer reproduces. The `merge-no-lock` failure is the model's intentional control case; the real callers use the lock.

## Scope

The replay covers the three `run_merge_lane` callers and the one call to `run_merge_lane_pass`. `engine_batch_land` runs after the station lane and is outside this model. The merge command's second lock is also outside scope.
