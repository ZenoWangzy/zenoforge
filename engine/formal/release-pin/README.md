# Release channel and pin model (#3469)

Two promises: the channel record (`engine/release/channel.sh`) never loses a promote or a rollback, and the engine pin (`tools/pin-vecta.sh --engine-pin`) is written only for a SHA that passed its build, check and preflight.
Harm: a lost rollback leaves a bad SHA live and hides that fact from the operator; an unchecked pin ships an engine that never built.

CI runs `bash engine/formal/release-pin/verify-model.test.sh` (TLC pinned to tla2tools v1.7.4, downloaded and checksum-checked as in `engine/formal/unit-lifecycle/verify-model.test.sh`, plus the replay) and `verify.test.sh` (replay only). `bash engine/formal/release-pin/verify-model.sh` runs the same locally; exit 0 means every result matches, 1 means one changed, 2 means TLC is missing. `VERIFY_TRACE=1` prints each counterexample's action list. Local TLC: set `TLA_HOME` to a directory with `jre/bin/java` and `tla2tools.jar` (default `~/.local/opt/tla`; v1.8.0 and v1.7.4 give the same results). Read counterexamples with the vendored `statechart` skill. How to use the result: `SKILL.md`.

## Model to code

Line numbers are at the sync commit in `SKILL.md`.

| Model | Real code |
|---|---|
| `Read` | `channel_read`, `channel_remote_oid`, `channel_fetch_record` (`engine/release/channel.sh:138-193`), called from `channel_promote` (:298) and `channel_rollback` (:309), outside the flock |
| `PreparePromote` | `channel_promote` + `channel_event` (:293-302, :237-248): from = the channel's value in the record just read |
| `PrepareRollback`, `RollbackRefused` | `channel_rollback` (:304-316): the promotion id selects a `promote` row; the target is that row's `from_sha`; no row means exit 2. `LiveGuard` is the proposed refusal when the channel is not on that promotion's `to_sha`; the code has none |
| `Lock` | `channel_lock_acquire` (:71-78), taken at the start of `channel_write` (:213); flock on `<state>/release-channel/<key>/repo.lock`, one per host state dir |
| `Push` | `git push --porcelain --force-with-lease=<channel_ref>:<expected> origin <new_oid>:<channel_ref>` (:219-220), then `channel_lock_release` (:221, :224); the origin compares the ref with the oid read, and the caller may lose the ack |
| `Verify` | after a failed push: `channel_remote_oid` + `channel_fetch_record`, ours in the remote is exit 0, a concurrent write is exit 1 (:225-232), an unreadable remote is exit 3 (:233-234) |
| `Finish`, `ReadBackStep` | the caller reads the exit status; after exit 3 `channel.sh show` (:288-291) reads the record |
| `CheckStep` | `tools/pin-vecta.sh` without `--engine-pin`: build, check, preflight (:437-461), refusal (:611-615), `result=prepared landed=no` (:625) |
| `PinPersist.Start` | selector to full SHA `engine-pin.sh resolve` (:46), published check for `--engine-pin` (:48-75) |
| `PinPersist.Build` | `run_bounded_step build`, `check`, `preflight` (:438, :450, :461); pass means all three exit 0 |
| `PinPersist.Finish` | refusal `exit 1` (:611-615); `persist_engine_pin_state` (:174-195, called at :620) writes `state/engine-pin` through `engine-pin.sh write` (`engine/engine-pin.sh:81`) |

## Invariants

| Invariant | Meaning |
|---|---|
| `PinnedPassedChecks` | the pin names a SHA whose build, check and preflight passed |
| `OneWriterPerHost` | at most one promote or rollback between lock acquire and release per host. A code-structure check on the write section of one host: `no-lock` fails by construction (the `Lock` action loses its guard), and the same config with `UseLease = TRUE` still keeps `NoLostUpdate`, so the lease, not the lock, carries data safety. Two hosts can overlap by design |
| `NoLostUpdate` | every event acknowledged with exit 0 is in the record, and each event's from_sha is the previous event's to_sha |
| `RollbackRestoresPrior` | a rollback writes the named promotion's recorded from_sha |
| `UnknownOutcomeSettles` | a candidate whose write ended with exit 3 (outcome unknown) has a step that settles it: `channel.sh show`. Not a liveness check: it does not prove every candidate ends promoted, rejected or rolled back |
| `TypeOK` | `pc` and the candidate states stay in their declared sets (checked in `real` and `real-samehost`) |
| `RollbackIsLive` | a rollback is written only while the channel is on the named promotion's to_sha (the "previous live SHA" reading) |

## Configs and results

Distinct states are from TLC 1.8.0 with `-workers 1`; a FAIL stops at the first violation, so its count is where TLC stopped.

| Config | Module | World | TLC | Distinct states |
|---|---|---|---|---|
| `real` | ReleasePin | promoter and rollbacker on separate hosts, lock, lease, recorded target | PASS | 5129 |
| `real-samehost` | ReleasePin | the same on one host (one flock) | PASS | 5093 |
| `no-lock` | ReleasePin | two operations on one host without repo.lock | FAIL `OneWriterPerHost` | 765 |
| `no-lease` | ReleasePin | plain push without `--force-with-lease` | FAIL `NoLostUpdate` (a promote and a rollback that read the same record overwrite each other) | 1576 |
| `wrong-target` | ReleasePin | rollback writes the current SHA instead of the recorded from_sha | FAIL `RollbackRestoresPrior` | 290 |
| `no-readback` | ReleasePin | nothing settles an exit-3 candidate | FAIL `UnknownOutcomeSettles` | 134 |
| `stale-rollback` | ReleasePin | code today | FAIL `RollbackIsLive` (open finding F1) | 1542 |
| `live-guard` | ReleasePin | proposed refusal of a rollback whose promotion is not live | PASS (all three channel invariants) | 4553 |
| `pin-real` | PinPersist | persist only after all three checks passed | PASS | 663 |
| `no-check-guard` | PinPersist | persist even when a check failed (pin-vecta.sh:611-615 removed) | FAIL `PinnedPassedChecks` | 28 |

## Replay on the real code

`replay.test.sh` runs the real `engine/release/channel.sh` as a subprocess against a local bare git store (no network) and the real `tools/pin-vecta.sh --engine-pin` with the real `engine/engine-pin.sh`. Stubbed: `systemd-run`, `gh` and the `engine-sync` build, check and preflight hook (external to these scripts); a `git` shim on `PATH` interleaves a competing writer before the first push, or applies the push and then reports failure.

| Replay line | Model step | Result |
|---|---|---|
| `rollback-restores-prior: RESTORED` | `PrepareRollback`, `Push` | promote then rollback puts the previous SHA back |
| `concurrent-promote-rollback: LOST rc=1 events=+1` | `Push` lease fails, `Verify` | a promote that raced a rollback exits 1 "lost a concurrent write"; only the rollback is in the record |
| `ack-lost: SETTLED` | `Push` ack lost, `Verify` | the push landed, the caller saw failure, `channel_write` finds its commit in the remote and exits 0 |
| `outcome-unknown: EXIT3-LANDED` | `Verify` unknown, `ReadBackStep` | the push landed and the remote cannot be read: exit 3, and `show` proves it landed |
| `stale-rollback: ACCEPTED live=initial newer-promotion-dropped` | finding F1 | see below |
| `pin-preflight-fail`, `pin-check-fail`: `REFUSED pin=unchanged` | `PinPersist.Finish` | exit 1 with the status triple, `state/engine-pin` unchanged |
| `pin-unpublished: REFUSED pin=unchanged` | `PinPersist.Start` | exit 2 "not published by origin" |
| `pin-pass: PINNED` | `PinPersist.Finish` | exit 0, `state/engine-pin` is the new SHA |

## Finding F1 (open, product code untouched): [#3489](https://github.com/ZenoWangzy/zenoforge/issues/3489)

`channel_rollback` restores the named promotion's `from_sha` without checking that promotion is still live. Promote c (b to c), promote d (c to d), then roll back the promotion of c: the channel goes from d to b, so the promotion of d is discarded and the previous live SHA c is skipped. `engine/release/channel.test.sh:88-94` repeats an earlier rollback on purpose (promote, rollback, promote a later SHA, roll back the same promotion again), so the issue asks the maintainer whether this is design or a bug. The `live-guard` refusal would refuse that repeat, because the channel then sits on the later SHA, not on the named promotion's to_sha: the refusal needs an explicit override for repeats or the test must change. `live-guard` shows the model passes with the refusal. When the code changes, set `stale-rollback` to PASS in `verify-model.sh` and `verify-model.test.sh`, and update `EXPECTED_REPLAY` in `verify-model.sh` and `verify.test.sh`.

## Scope

Verified: one channel key, one promoter and one rollbacker, two candidates, at most three operations, record-level compare-and-swap, one pin file, one pin-vecta run at a time (`tools/auto-pin.sh:359` holds a flock across its install; hand runs are not serialized). A promote or rollback of the other channel conflicts the same way, because both share one record.

Assumed (model strength): `UnknownOutcomeSettles` only checks that an unknown outcome has `ReadBackStep` enabled; `no-readback` fails by construction (`ReadBack = FALSE` removes the action), while the code always has `channel.sh show`. The issue rule "every candidate ends promoted, rejected or rolled back" is not checked: no liveness property, no fairness assumption, no stuck-state search. `new` and `checked` candidates can always be dry-run or promoted, and a promoted candidate later dropped by a stale rollback still counts as ended. The replay stubs `systemd-run`, `gh` and the `engine-sync` hook, so it proves the gate at `pin-vecta.sh:611-615` and the persist step, not the build, check and preflight themselves.

Assumed: the first pin passed its checks (`Init`), and so did a pin that already equals the selected SHA (`pin-vecta.sh:326-334` persists without a rebuild). An operator promotes only a new or checked candidate; `channel_promote` itself checks no build, check or preflight result, so a channel can point at a SHA that `pin-vecta.sh` then refuses. Red main CI never blocks a pin (`pin-vecta.sh:116`).

Not verified: concurrent `pin-vecta.sh` runs and a pin that resolves a channel just before a rollback (auto-pin re-resolves on its next refresh, `tools/auto-pin.sh:87-114`; a liveness property, no TLC check), `engine/release/rollback.sh` (remote hook and skill restore), the initialization race of `channel_init`, the pin config snapshot copy, and the `engine-pin.sh` legacy-file fallbacks.
