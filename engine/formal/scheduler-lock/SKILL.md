---
name: verify-scheduler-lock
description: Check a change to the scheduler lock (scheduler_lock_try, scheduler_lock_take, release_scheduler_lock) against the TLA+ model and the real-code replay. Use when a diff touches the covered files.
---

# verify scheduler lock

Property: at most one process holds the scheduler lock, and a waiter that judged the lock stale or reused never deletes a lock a rival took in between (#3516). Background and configs: `README.md` in this directory.

## Covered files

- `engine/mac-autopilot/scheduler.d/locks-views.sh (scheduler_lock_try, scheduler_lock_take, release_scheduler_lock, scheduler_lock_pid_reused)`

`engine/related-tests.d/scheduler-lock.json` maps them to `verify-model.test.sh` and `engine/mac-autopilot/scheduler.d/locks-views-reclaim-race.test.sh`.

## Steps

1. If the diff touches no covered file, stop: not affected.
2. Run `engine/mac-autopilot/scheduler.d/locks-views-reclaim-race.test.sh` (replay of the real functions), then `engine/formal/scheduler-lock/verify-model.sh` (TLC).
3. Exit 0: results equal the table in the README. If the diff changed what the model describes (a new state, a new writer of the lock dir), update the `.tla` and the replay first.
4. Exit 1: read the printed line. A failing `real*` config or a replay FAIL is a bug in the change; do not edit the expectation to make it pass. A broken config that passes means the model lost the invariant.
5. Report one of: in sync, updated, bug, blocked (TLC missing).
