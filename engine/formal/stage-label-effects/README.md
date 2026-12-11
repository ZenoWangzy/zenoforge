# Stage label effects model (#3472)

Property: a ticket's stage labels and local state stay consistent when GitHub writes fail or are retried, when a person edits labels by hand, and when an issue is closed or reopened.
Harm: an issue with two stage labels or none drops out of its lane; a ticket the pipeline closed is sent back to triage by the reopen sweep.
The sibling model `engine/formal/github-stage-labels/` checks the transition graph and stale reads; this one adds failed and partial writes, hand edits, closes and reopens. It uses 6 of the 18 stages and one issue, so the 190-edge table is not copied: `gen-allowed.sh` asks the real `issue_transition_allowed` for every (from, to, reason) triple of the model, and `replay.test.sh` fails when `StageLabelEffects.tla` and the real answer differ.

CI runs `bash engine/formal/stage-label-effects/verify.test.sh` (TLC pinned to tla2tools v1.7.4 with a cached, checksummed download, as `unit-lifecycle/verify-model.test.sh` does; it fails in CI when TLC is missing). Locally: `bash engine/formal/stage-label-effects/verify-model.sh` (exit 0 as expected, 1 a result changed, 2 TLC missing; `VERIFY_TRACE=1` prints each counterexample). `replay.test.sh` alone needs no TLC. Read counterexamples with the vendored `statechart` skill. How to use the result: `SKILL.md`.

## TLC install

Same as `engine/formal/dispatch-claim/README.md`: user-local JRE and `tla2tools.jar` under `~/.local/opt/tla` (`TLA_HOME` overrides). Run on 2026-12-11 with TLC 2026.10.30 (v1.8.0 tools) and with the pinned v1.7.4 jar (sha256 936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88): same results, same state counts. `verify.test.sh` takes about 75 seconds with one TLC worker (default; `TLA_WORKERS` raises it, which was slower on this 12-core host); the engine suite timeout is 600 seconds.

## Model to code

Line numbers are at the sync commit in `SKILL.md`.

| Model | Real code |
|---|---|
| `Transition(to, reason, "ok")` | `issue_transition` (`engine/lib.d/issue-state.sh:669-904`): per-issue lock `:696-698` (`state_lock_take`, `:83-100`), state read `:700`, guard `:734` (`issue_transition_allowed`, `:497-569`), state write `:832-840`, label write `:892-896`. The label write removes every stage label not being added (`:859-868`), so `remote` becomes `{to}`. |
| `Origin` (adopt the live label) | drift reconcile on refusal, `:741-749`; it needs exactly one live stage label (`issue_transition_live_label_state`, `:483-495`). `AdoptLive` switches it off. |
| `Transition(..., "fail-none")` | `gh issue edit` fails with no effect; `issue_transition` restores the state snapshot and returns 1 (`:897-901`, `issue_transition_rollback_snapshot` `:659-666`). |
| `"fail-applied"` | the edit lands but the call reports failure, for example the wrapper's "changed stage but transition could not be recorded" return (`engine/lib.d/transport.sh:441-444`), or a timeout after the request. Local state is rolled back, labels are not. |
| `"fail-add-only"`, `"fail-remove-only"` (`PartialFailure`) | `gh issue edit` sends the add and the remove as separate mutations (gh v2.98.0 `pkg/cmd/pr/shared/editable_http.go:12-33`, an errgroup); one can fail while the other lands. REST fallback (`guarded-write.sh:226-250`, `issue-state.sh:571-653`) is one PUT: modeled as ok or fail-none. |
| `Refuse` | `issue_transition: refused` (`issue-state.sh:747-748`): no write, no rollback needed. |
| `HandEdit` | an actor outside `issue_transition` adds or removes one stage label (the 2026-11-03 arbiter case, comment at `issue-state.sh:471-482`). Bounded to two labels. |
| `Transition` with a close reason and a terminal target | `issue_transition ... conclude:deployed` / `close-not-planned` with `closed_by_pipeline = true` in the patch (`conclude-run.sh:444-445`, `blocker-recovery.sh:63`). |
| `CloseIssue`, `CloseFails` | `guarded_write gh issue close` (`conclude-run.sh:450`, `blocker-recovery.sh:65-66`, `run-triage.sh:872`); a failed close returns 1 and the function ends. A person can also close. |
| `CloseFirst` (fix) | the order already used by `run-triage.sh:872-875` and `conclude-run.sh:529-530`: close, then write `closed_by_pipeline`. |
| `ReopenSweep` | `sweep_reopened_issues` (`engine/lib.d/sweeps.sh:213-258`, decision `:244-255`): an open issue with `closed_by_pipeline` goes to needs-triage with reason `reopened-by-human` and the flag is deleted. |
| `HumanReopen` | a person reopens a closed issue. |
| terminal exit reopens first (`CallerReopens`) | `main_red_reopen_ticket` reopens, then requeues (`main-red.sh:727-740`); the sweep acts only on OPEN issues (`sweeps.sh:248-252`). |
| `ReconcileClosed` | `issue_reconcile_closed_state` (`issue-state.sh:908-948`; callers `sweeps.sh:136`, `closed-ready-sweep.sh:19`, `holds.sh:493`). |
| `Transition(..., "unlabeled-rescue")` | `sweep_unlabeled_issues` (`sweeps.sh:489-658`, call `:624`) and `intake_admit_unlabeled_issues` (`sweeps.sh:674`, call `:735`; reason `intake-unlabeled`) move an open issue with no stage label to needs-triage through `issue_transition`; the guard reads the cached stage. The model uses one reason for both. |
| `ClearFlagOnReopen` (fix) | `state_requeue` (`issue-state.sh:995-1023`) deletes `closed_by_pipeline` in the same write; `pipeline-system.sh:339` passes the same delete for the `state_merge` branch of `scheduler_requeue_issue`. |

## Invariants and configs

| Invariant | Statement |
|---|---|
| `CleanMeansCacheEqualsLabel` | after a successful write, and until a failed write or a hand edit, the labels are exactly the cached stage |
| `HandEditAdopted` | a refused transition is never refused while exactly one live label would allow it |
| `ClosedKeepsTerminalRecord` | a closed issue holds a terminal stage, unless it was closed while live and not yet reconciled |
| `NoDualAfterRefusal` | a refused pipeline attempt leaves at most one stage label |
| `NoFalseRetriage` | the reopen sweep never fires on an issue no person reopened |
| `ZeroLabelRescuable` | an open issue with no stage label is one the unlabeled rescue is allowed to move to needs-triage |

| Config | World | TLC | Real code |
|---|---|---|---|
| `effects` | code today (close first, requeue clears the flag); checks the first three invariants | passes (9,832 distinct states) | all `replay.test.sh` lines |
| `break-write-adds-only` | the label write only adds, never removes | `CleanMeansCacheEqualsLabel` violated (2 labels after an ok write) | `write-replaces-labels`: removes the old stage label and keeps `bug` |
| `break-no-adopt` | drift reconcile removed | `HandEditAdopted` violated | `hand-edit-single-label`: adopted |
| `break-terminal-exit-closed` | terminal exit without a reopen | `ClosedKeepsTerminalRecord` violated | `write-order: main-red=reopen-first` |
| `finding-dual-label-refusal` | code today | `NoDualAfterRefusal` violated | F1 #3496: `hand-edit-two-labels` |
| `finding-close-state-first` | close first, flag cleared on reopen (fixed F2 #3497) | passes (9,832 distinct states) | `not-planned-close-failed`: `cache=needs-triage closed_by_pipeline=absent`; `write-order: blocker-close-not-planned=close-first` |
| `finding-close-race` | close first, the sweep may run at any time (`SweepWaitsForCloser = FALSE`; fixed F2 #3497) | passes (9,832 distinct states) | `write-order: conclude-deployed=close-first`; the race itself is not replayed, it needs two processes |
| `finding-requeue-keeps-flag` | close first, requeue clears the flag (fixed F3 #3498) | passes (9,832 distinct states) | `main-red-reopen: closed_by_pipeline=absent`, `sweep-after-main-red-reopen: cache=ready-for-agent` |
| `finding-unlabeled-rescue` | code today (`Allowed` has the three `unlabeled-rescue` rows to needs-triage; fixed F4 #3506) | passes (35,700 distinct states) | `unlabeled-rescue-awaiting-release`, `unlabeled-rescue-concluded`, `unlabeled-rescue-wontfix`: `rc=0` |
| `fixed` | refusal rewrites labels to the cached stage, close first (so the sweep needs no lock: `SweepWaitsForCloser = FALSE` gives the same 6,948 states), reopen clears the flag, rescue from any stage; all six invariants | passes (6,948 distinct states) | all but F1 |

`ZeroLabelRescuable` holds in `fixed` by the `RescueFromAnyStage` constant, not by an action, so that row is a statement of the fix. Each invariant fails on a broken or finding config; the finding configs pair with `fixed`. The expected `Invariant X is violated` line of each FAIL row is what `verify-model.sh` greps for.

Rule 1 of #3472 (one stage label after failed and retried writes) is checked as "a successful write restores exactly one label and the cached stage" (`CleanMeansCacheEqualsLabel`). The model proves safety only (no liveness): a remove-only failure leaves zero stage labels and an unchanged cache (`failed-write-remove-only`: `labels=` `cache=needs-triage`). What repairs that issue was traced in code: the caller may retry the same transition (`retry-after-remove-only` heals it), and an open issue with no stage label is picked up every tick by `intake_admit_unlabeled_issues` (`issue-pipeline.sh:2585`, `sweeps.sh:674`, after `ZF_INTAKE_UNLABELED_MIN_AGE_SECONDS`, default 600) and by `sweep_unlabeled_issues` (`issue-pipeline.sh:1416`, `sweeps.sh:489`), both calling `issue_transition ... needs-triage`. `replay.test.sh` runs that call (`unlabeled-rescue-*`): it heals a cache of `needs-triage`, `ready-for-agent`, `needs-advisor`, and also heals `awaiting-release`, `concluded`, `wontfix` since #3506 (`ZeroLabelRescuable`). The wrappers around the call (listing, grace age, hold and tracker skips) are not replayed.

## Findings (F1 open; F2, F3, F4 fixed in code)

- F1 #3496: a refused transition leaves two stage labels. With two live labels the drift reconcile never fires (`issue-state.sh:493`), so `hand-edit-two-labels` stays refused with both labels. A failed edit can create the second label (`failed-write-add-only`: labels `needs-triage,ready-for-agent`, cache `needs-triage`); the next allowed transition heals it (`retry-after-add-only`).
- F2 #3497 (fixed: `blocker_close_not_planned` and the deployed branch of `conclude_run` now close first, then write `wontfix`/`concluded` with `closed_by_pipeline`): `blocker_close_not_planned` used to write `wontfix` and `closed_by_pipeline` before `gh issue close`, so a failed close left the issue OPEN with the flag and the sweep sent it to needs-triage. `conclude_run` had the same order, with a comment post between the state write and the close; not replayed (`write-order` line only). The sweep does not need a failure: it takes no ticket lock (`sweeps.sh:213-258`; other sweeps use `coord_with_ticket`, for example `sweeps.sh:136`), reads the state at `:245`, checks OPEN at `:248-249` and locks only inside `issue_transition`. A tick can therefore run it while a detached worker is between the two writes. `finding-close-race` models that (`SweepWaitsForCloser = FALSE`: the sweep may fire while the close is pending); no closer holds a lock the sweep waits on that was found (#3497 comment).
- Not a finding, caller contract: `issue_transition` does not look at the issue state. `closed-terminal-adopt` shows a pipeline-closed, concluded ticket with a stray live label moving to needs-triage while the issue stays CLOSED. `ClosedKeepsTerminalRecord` therefore holds only because callers act on open issues or reopen first: `main-red.sh:727-740`, `sweeps.sh:248-252`, and the blocker sweep reads `--state open` (`blockers.sh:593-608`). The close reconcile (`sweeps.sh:70-84`) heals recently closed tickets only. Traced, no caller that breaks the contract: `main-red.sh:727-740`; `sweeps.sh:248-252`; the blocker sweep (`blockers.sh:593-608`) and its four `conclusion-requeue` sites (`blockers.sh:193`, `:401`, `:470`, `:476`), which act on open issues, and a concluded open ticket there has no `closed_by_pipeline` because the flag is written only with a close, except after F2 (state first, close failed or not yet done) (`conclude-run.sh:444`, `:530`; the pipeline-system close at `conclude-run.sh:492` and `:496` closes first); `pipeline-system.sh:334-340` reopens first (but see F3). The `open` argument path (`issue-state.sh:869-891`, one PATCH that reopens and writes labels; the only caller is `night/node-health-rules.sh:411`, reason `prod-anomaly-recurred`) keeps the flag, so the sweep later re-triages the ticket to the same needs-triage with an extra comment. Not traced: callers outside `engine/` and any caller that passes a closed issue without reopening it. `break-terminal-exit-closed` shows what it would cost.
- F3 #3498 (fixed: `state_requeue` deletes `closed_by_pipeline`; the `culprit-reverted` patch deletes it too): `main_red_reopen_ticket` requeued without clearing `closed_by_pipeline`, so the sweep sent the ready-for-agent ticket to needs-triage. Same shape at `pipeline-system.sh:334-340` (`culprit-reverted`): `gh issue reopen`, then `scheduler_requeue_issue` (`holds.sh:858-960`, ends in `state_requeue` or `state_merge`; neither clears the flag, and the patch at `:339` only sets `.last_failure_reason`). Read, not replayed; added to #3498.
- F4 #3506 (fixed by #3512; this change syncs `Allowed` and the replay lines): the unlabeled rescue was refused when the cached stage is `awaiting-release`, `concluded` or `wontfix` (`unlabeled-rescue-awaiting-release`, `unlabeled-rescue-concluded`), so an open issue with no stage label stays unlabeled. It can arise from a hand edit or a `fail-remove-only` write.

When product code changes, set the matching config to PASS in `verify-model.sh` and `verify.test.sh`, update the expected block in `replay.test.sh`, and update this table in the same change.

## Scope

Verified: one issue, six stages (needs-triage, ready-for-agent, needs-advisor, awaiting-release, concluded, wontfix), six pipeline reasons (`pipeline-advance` is a placeholder for any reason the table does not restrict; `merged-pr`, `conclude:deployed`, `close-not-planned`, `main-red-revert`, `unlabeled-rescue` are real) plus the sweep's `reopened-by-human` and the reconcile's `close-reconcile:completed`, at most two stage labels from hand edits (partial failures can add a third), every interleaving of the actions above. A pass covers that bound.

Assumptions: the per-issue lock serializes `issue_transition` calls (two concurrent writers are in `github-stage-labels`); gh's add and remove are separate mutations (read from the v2.98.0 source, not run against GitHub); terminal exits are preceded by a reopen (traced for the callers listed under the caller contract above); the reopen sweep is modeled as running only after a closer finishes in the default configs, which is not guaranteed by any lock, so `finding-close-race` drops that assumption (it passes since close-first). The replay replaces only the `gh` binary (a stateful fake), `ensure_state_labels` and `roadmap_ensure_issue_parent`, which exist only to call GitHub.

Mapped by reading only, not replayed: the REST fallback, `fail-applied` (`transport.sh:441-444`), and the `conclude_run` close order. A failing rollback (`issue_transition_rollback_snapshot` returning non-zero, `issue-state.sh:659-666`) is not modeled. The branch was cut from `6fcac00e`; on 2026-12-11 `origin/main` was 16 commits ahead with no change to the covered files or to `pipeline-system.sh`, `holds.sh`, `blockers.sh` and `night/node-health-rules.sh`, which the caller-contract trace reads.

Not modeled: the `on-hold` overlay and hold guard, `in-progress` and `evidence-gate`, `tracker` parents, the `ready-for-human` clear path, non-stage labels, comments, dry-run mode, bounded `gh` retries (a retry is another `Transition`), the state file's content beyond `.state` and `.closed_by_pipeline`, other stages' reason guards.
