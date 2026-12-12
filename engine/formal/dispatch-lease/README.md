# Dispatch lease formal model (#3468)

Property: a ticket's claim has one live owner at a time, an expired lease is never revived, a failed batch gives back every member it took, and every claim ends in a worker or a release.
Harm: two workers on one ticket (duplicate PRs, wasted workers) or a claim nobody frees (a ticket stuck until its lease runs out). The sibling model for the open-PR guard is `../dispatch-claim/README.md`.

CI runs `bash engine/formal/dispatch-lease/verify-model.test.sh` (TLC on the pinned tla2tools v1.7.4 jar, then the replay) and `bash engine/formal/dispatch-lease/verify.test.sh` (replay only, no TLC). Locally, `bash engine/formal/dispatch-lease/verify-model.sh` runs TLC from `TLA_HOME` plus the replay (about 1 min); exit 0 means every result matches, 1 means a result changed, 2 means TLC is not installed. `VERIFY_TRACE=1` prints each counterexample's action list. Read counterexamples with the vendored `statechart` skill (`pstack_skill_md statechart`). How to use the result: `SKILL.md`.

## TLC install (user-local, no sudo)

```sh
mkdir -p ~/.local/opt/tla && cd ~/.local/opt/tla
curl -sSL -o jre.tgz "https://api.adoptium.net/v3/binary/latest/21/ga/linux/x64/jre/hotspot/normal/eclipse"
mkdir jre && tar -xzf jre.tgz -C jre --strip-components=1 && rm jre.tgz
curl -sSL -o tla2tools.jar https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar
```

`TLA_HOME` overrides the install path. CI downloads v1.7.4 (sha256 936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88) into `~/.cache/zenoforge/`, as `../unit-lifecycle/verify-model.test.sh` does. The passing config has 64816 distinct states on both v1.7.4 and v1.8.0 (2026-12-11, Temurin 21).

## What "live owner" means

A claimant is a live owner once its worker has started and the renewal that follows the launch has succeeded (`dispatch claim=owned`, `pipeline_claim_keep`). A worker started after its lease was lost is not an owner: the renewal fails and the claimant stops it (`late-launch-keep` in the replay). The window between launch and renewal is a transient overlap, not a violation. A claimant whose process died while its worker lives still counts as an owner.

## Model to code

One ticket, two keys (`k1`, `k2`), three claimants: `f` (feeder, one key), `s` (scheduler dispatch, one key), `b` (batch over both keys). Each claimant makes one attempt. Time is a countdown `ttl` per key, saturating at 0; `Lease` = 2 ticks stands for `COORD_LEASE_SECONDS` (900). One flock section in `coord.sh` is one action; everything between two of them interleaves with the clock and the other claimants.

| Model action | Real code |
|---|---|
| `Tick`, `Lease` | `coord_now_s` `engine/coord.sh:18`, `COORD_LEASE_SECONDS` `engine/coord.sh:8`. A tick is held back while an expired claim is unswept: the scheduler tick sweeps first (`engine/mac-autopilot/scheduler.sh:629`, `:696`; `scheduler.d/harvest-station.sh:158`; feeder `engine/issue-pipeline.sh:308`). |
| `Reap(k)` | `coord_reap_expired` `engine/coord.sh:632`, `_coord_expire_locked` `engine/coord.sh:169`. It stops the owner's worker before it frees the claim: systemd unit `engine/coord.sh:181`, scheduler worker `coord_on_expire` `scheduler.d/harvest-workers.sh:659` (stop at `:701`), called from `engine/coord.sh:195`. |
| `Acquire(c,k)` | `coord_acquire` `engine/coord.sh:229` (expiry inline). Feeder: `pipeline_claim_begin` `engine/issue-pipeline.sh:115`. Scheduler: `dispatch_claim_prepare` `scheduler.d/dispatch.sh:264` (acquire `:288`), `dispatch()` `scheduler.d/dispatch.sh:646`. Fastlane (a claim with no worker: acquire, assert, requeue, release): `coord_acquire_feeder` `engine/coord.sh:332`, `engine/issue-pipeline.sh:2082`. Batch: `pipeline_batch_claim_acquire` `engine/issue-pipeline.sh:156` (member acquire `:199`; a held member is dropped, `:204`). |
| `CloseAcquire` | end of the member loop in `pipeline_batch_claim_acquire`; an empty remainder is a no-op. |
| `AcquireUnknown` | `coord_acquire` answers 3 (unreadable claim): `coord_release_many` `engine/coord.sh:360` gives back every member taken (`engine/issue-pipeline.sh:204`). |
| `Assert` | `coord_assert_owned` `engine/coord.sh:555`: `dispatch_claim_prepare` `scheduler.d/dispatch.sh:295`, `dispatch()` `scheduler.d/dispatch.sh:655` (claim-lost-before-launch `:658`), feeder `engine/issue-pipeline.sh:710`, `:1067`, batch confirm loop `engine/issue-pipeline.sh:220`. The confirm loop is one step here. |
| `Launch`, `LaunchFail` | worker start `scheduler.d/dispatch.sh:698` (failure releases, `:704`, `:717`); `systemd-run` in `engine/issue-pipeline.sh:717` (failure `pipeline_claim_drop` `:139`); batch launch `pipeline_batch_launch` `engine/issue-pipeline.sh:786` (failure `pipeline_batch_claim_drop` `:260`). |
| `KeepOK` | `coord_renew` `engine/coord.sh:420` after launch: `scheduler.d/dispatch.sh:724`, `pipeline_claim_keep` `engine/issue-pipeline.sh:145`, `pipeline_batch_claim_keep` `engine/issue-pipeline.sh:264`. |
| `KeepStop` | renewal failed: `dispatch.sh:724` stops the worker (`claim-lost-after-launch` `:730`); `pipeline_claim_keep` stops the unit. |
| `KeepKilled`, `KeepDrop` | batch only: `engine/issue-pipeline.sh:271` drops the failed member and continues. `coord_renew` refuses an expired lease and runs the expiry (`engine/coord.sh:449`), which stops the unit (`KeepKilled`); when another owner holds the member the unit is not stopped (`KeepDrop`, finding F1). |
| `RenewLive` | `coord_reconcile_systemd_workers` `engine/coord.sh:385`, `coord_reconcile_scheduler_workers` `scheduler.d/harvest-workers.sh:733`, `coord_reconcile_scheduler_worker_locked` `scheduler.d/harvest-station.sh:69`. |
| `ReconcileRelease` | `coord_reconcile_systemd_workers` `engine/coord.sh:385` frees a systemd-worker claim whose unit is inactive and whose `renewed_at` is 120 s old or more (feeder and batch claims, not scheduler claims). The feeder runs it at tick start, `engine/issue-pipeline.sh:309`, and the scheduler runs it too (`engine/mac-autopilot/scheduler.sh:630`, `:697`; `scheduler.d/harvest-station.sh:160`). |
| `Finish` | harvest releases the claim of an exited worker: `coord_release` `engine/coord.sh:467` from `coord_reconcile_scheduler_worker_locked` and `coord_reconcile_systemd_workers`. Harvest and reconcile are one step here. |
| `Crash` | the claiming process dies; the claim stays until its lease runs out. |

## Invariants

| Invariant | Meaning | Broken by |
|---|---|---|
| `OneLiveOwner` | at most one claimant per key has a started, confirmed worker | `expiry-keeps-worker` (expiry frees the claim without stopping the worker); `code-today` (finding F1) |
| `ExpiredStaysDead` | no renewal ever succeeds on a lease that has already expired | `renew-revives` (the `expires <= now` branch in `coord_renew`, `engine/coord.sh:449`, removed) |
| `BatchRollsBackWhole` | a claimant that aborts holds no live claim | `no-rollback` (`coord_release_many` skipped on abort) |
| `ClaimedUnitReachesWorkerOrRelease` | a claimant that ends (launch failed, worker exited) holds no live claim | `no-release-on-exit` (claim not released on launch failure or exit) |
| `OrphanClaimBounded` | a claim whose owner is gone and has no worker lasts at most one lease | `no-expiry` (expired claims never freed) |

## Configs and results

Every broken config flips one switch of `fixed` and checks only the invariant it targets.

| Config | World | TLC | Real code |
|---|---|---|---|
| `fixed` | code as it is, plus the F1 fix (a failed member renewal stops the batch unit and gives back the rest) | passes, 64816 distinct states, all five invariants | not implemented (F1) |
| `code-today` | `fixed` (code has the F1 fix, #3503) | passes, 64816 distinct states, `OneLiveOwner` | `replay.sh`: `batch-keep-after-release: UNIT-STOPPED`, `batch-keep-dropped-member: UNIT-STOPPED` (F1 fixed) |
| `renew-revives` | renewal accepts an expired lease | violated: `ExpiredStaysDead` | `renew-expired: REFUSED` (guard present) |
| `expiry-keeps-worker` | expiry frees the claim but leaves the worker | violated: `OneLiveOwner` | `systemd-expiry-stops-unit: STOPPED`, `scheduler-expiry-stops-worker: STOPPED` |
| `no-rollback` | an aborted claimant keeps its members | violated: `BatchRollsBackWhole` | `batch-unknown-member: ROLLED-BACK` |
| `no-release-on-exit` | launch failure and worker exit keep the claim | violated: `ClaimedUnitReachesWorkerOrRelease` | `launch-failure-drop: RELEASED` |
| `no-expiry` | expired claims are never freed | violated: `OrphanClaimBounded` | `renew-expired-claim: FREED` |
| `launch-crash` | `fixed`, plus the claimant may die between launch and renewal | violated: `OneLiveOwner` | not replayed (see Scope) |

`replay.sh` (a helper run by `verify.test.sh` and `verify-model.sh`; it asserts nothing itself, the expected result lines are in those two) runs the real `coord.sh`, the real `pipeline_claim_*` and `pipeline_batch_claim_*` functions of `issue-pipeline.sh`, the real `scheduler_issue_unit_inflight` and the real `coord_on_expire`. Stubbed: `systemctl`, the clock file (`ZF_COORD_CLOCK_FILE`, lease 2 s), the worker process, and the scheduler helpers `say`, `jqf` (plain `jq`), `unit_field`, `set_unit`, `workers_update` and `stuck_worker_stop` (a plain `kill`). So `scheduler-expiry-stops-worker` shows that `coord_on_expire` finds the worker and calls the stop; the real `stuck_worker_stop` logic is not run. Results: `one-owner-held`, `expired-takeover`, `late-owner-renew`, `renew-expired`, `renew-expired-claim`, `systemd-expiry-stops-unit`, `scheduler-expiry-stops-worker`, `launch-failure-drop`, `keep-lost-claim`, `keep-owned`, `late-launch-keep`, `batch-held-member`, `batch-unknown-member`, `batch-keep-dropped-member`, `batch-dropped-member-owner`, `prelaunch-reconcile-release`, `batch-keep-after-release`.

## Finding F1 (fixed in #3503, from #3481)

`pipeline_batch_claim_keep` (`engine/issue-pipeline.sh:264`) drops a member whose renewal failed and leaves the batch unit running on it (`engine/issue-pipeline.sh:271`). The batch runners do not check claims themselves (`run-triage-batch.sh`, `run-advisor-batch.sh` have no `coord_assert_owned`/`coord_enter`; `coord_assert_write_scope` does nothing unless `ZF_COORD=on`, `engine/coord.sh:590`), so the unit goes on working every issue it was launched with. Two ways in, both replayed on the real functions:

1. A concurrent feeder tick or scheduler tick runs `coord_reconcile_systemd_workers` (`engine/coord.sh:385`, run at `engine/issue-pipeline.sh:309`, `engine/mac-autopilot/scheduler.sh:630` and `:697`, `scheduler.d/harvest-station.sh:160`) while the batch has taken its claims but the unit is not active yet (admission wait): once a claim is 120 s old with an inactive unit, reconcile releases it. Shortest TLC trace (before the fix, `BatchStopsOnDrop = FALSE`): `b` takes `k1` and `k2`, confirms, reconcile releases both, `b` launches, keep drops both and continues (`kept no member claims`), `s` takes `k1`, launches and keeps: two live workers on `k1`. Replay: `prelaunch-reconcile-release: RELEASED`, `batch-keep-after-release: UNIT-STOPPED` (was `UNIT-CONTINUES` before #3503).
2. A stall longer than the lease between two member claims and the keep step lets one member expire and another owner take it before the unit exists (if the unit is already active, the expiry stops it). Replay: `batch-keep-dropped-member: UNIT-STOPPED`, `batch-dropped-member-owner: OTHER-OWNER` (issue 41 owned by the other owner).

Both replay lines require keep's own log line (`batch claim renewal failed for #41` with `issues=42`, or `kept no member claims`), and flip to `UNIT-STOPPED` when keep stops the unit before it drops a member (checked on a scratch copy of `issue-pipeline.sh`). The model passes with that stop (`fixed`, `BatchStopsOnDrop`). Rate: needs an admission or launch wait of 120 s or more for route 1 (any tick that reaches the sweep, feeder or scheduler, can do it), longer than the lease for route 2. When the code changes, set `code-today` to PASS in `verify-model.sh`, update the expectations in `replay.sh`, `verify.test.sh` and `verify-model.sh`, and rewrite this section.

## Scope

Verified: one ticket, two keys, three claimants (one attempt each), lease of 2 ticks, one flock section per action, expiry sweep before the clock moves on, worker stop on expiry always succeeds.

Not verified:
- The `launch-crash` counterexample: a claimant whose lease expired between assert and launch, then dies between launch and renewal, leaves a late worker beside the new owner's. It needs a stall past the lease plus a crash in a one-statement window; no real-code replay exists, so it is a scope limit and not a filed finding. Systemd refusing a second unit with the same name blocks only a feeder against a feeder; it does not block a feeder against a scheduler claimant (the scheduler worker is not a systemd unit of that name). TLC with `launch-crash.cfg` and `PreLaunchReconcile=FALSE` (run once by hand, not a CI config) still violates `OneLiveOwner` through that mix: `s` claims `k1` and its lease expires, `f` takes `k1`, `s` launches late and dies, `f` launches and renews.
- A failed worker stop on expiry (`coord_expire: could not stop stale unit`, `claim expiry worker still alive`): the claim is retained, never freed, so the model leaves it out.
- A feeder process cannot expire a scheduler-worker claim (`engine/coord.sh:191`, answers 3 and fails closed); the model lets any claimant take an expired claim, a superset of the real behaviour.
- The scheduler `dispatch()` claim sequence (acquire, assert, launch, renew) is mapped to the model but not replayed; `../dispatch-claim/replay.test.sh` runs the real `dispatch()` for the open-PR guard, and `scheduler-expiry-stops-worker` here covers its expiry path.
- `ZF_COORD=on` remote claims (under it the batch launch scopes writes to the first member only, `engine/issue-pipeline.sh:846`), intents and effects (`engine/coord/`), the footprint and placement admission around `dispatch_claim_prepare`, `coord/renewd.sh`, the open-PR guard and slow-tick census staleness (see `../dispatch-claim/README.md`), and the PR-lane versus direct-main difference in `dispatch()`: the claim path is the same for both lanes.
- The batch confirm loop and the keep loop run member by member in the code; the model runs each as one step. The per-member order is modeled only for acquire.
