# Scheduler lock model

Issue #3516. Property: two processes never hold the scheduler lock at once, and so the read-modify-write of `units.json` and `workers.json` under it cannot lose an update.

The bug: `scheduler_lock_try` read the holder pid, judged it stale or reused, and then ran `rm -rf -- "$SCHED_LOCK"` without checking that the directory was still the one it had judged. Trace A (no crash, three processes): a holder yields the lock but stays alive; another waiter takes the lock and writes its own `start` file; the first waiter compares that `start` with the old holder's ticks, calls the old holder "reused" and deletes the new live lock. Trace B (stale lock): two waiters read the same dead pid; the first reclaims and creates a fresh lock, the second's `rm -rf` deletes it.

The fix: the lock directory is made, reclaimed or removed as stale only while the process holds a kernel `flock` on `$SCHED_LOCK.guard` (opened and closed inside `scheduler_lock_try`, so no long-lived child can keep it after the holder dies; the kernel frees it when its owner dies). A busy lock with a live holder is still answered without a fork. Everything else takes the guard and judges the directory again on what is on disk then. A holder that is alive is never reclaimed, a reused or dead pid still is (#113, #944), a lock with no pid still waits out its grace (#1168), and the ticket queue and `phase_yield_lock` are unchanged.

The model is `SchedLock.tla`: three processes (a full-tick waiter, a refill waiter that jumps the queue, and a direct caller or a second waiter), the lock directory with its `pid` and `start` files, the guard, the ticket queue, and a ledger read-modify-write under the lock. `UseGuard = FALSE` is the code before the fix.

Not modelled: the harvest compare-and-set (`units.sh` `harvest_unit_cas_check`), the `write_state` shape check beyond a version counter, real pid reuse by another program.

## Run

```bash
bash engine/formal/scheduler-lock/verify-model.sh        # TLC, all configs (needs TLC 1.7.4 under ~/.local/opt/tla)
bash engine/formal/scheduler-lock/verify-model.test.sh   # the CI wrapper: downloads the pinned jar when CI=true
bash engine/mac-autopilot/scheduler.d/locks-views-reclaim-race.test.sh   # the replay of the real functions, no TLC
```

TLC install: `~/.local/opt/tla/jre/bin/java` and `~/.local/opt/tla/tla2tools.jar` (v1.7.4, sha256 in `verify-model.test.sh`). CI caches the jar through `.github/workflows/engine-tests.yml`.

## Configs

| Config | Expected | Meaning |
|---|---|---|
| `real` | pass | the code after the fix, one crash allowed, every invariant and `Progress` |
| `real-q3` | pass | after the fix, three queued waiters, no crash (trace A shape) |
| `real-ghost-q3` | pass | after the fix, starting from a dir left by a dead pid (trace B shape) |
| `before-fix-mutex` | `MutualExclusion` violated | the code before the fix |
| `before-fix-lostupdate` | `NoLostUpdate` violated | before the fix: a ledger update is lost |
| `before-fix-holderrec` | `HolderRecordIntact` violated | before the fix: a live holder's pid file is gone |
| `before-fix-startmatch` | `StartMatchesPid` violated | before the fix: the `start` file names another process |
| `before-fix-ghost` | `NoLostUpdate` violated | before the fix, trace B |
| `mut-noreread` | `MutualExclusion` violated | mutant: the guard is taken but staleness is not judged again under it |
| `mut-noreclaim` | `Progress` violated | mutant: a dead holder is never reclaimed |
| `mut-norelease` | `Progress` violated | mutant: release never removes the directory |

## Reading a result

`verify-model.sh` prints one line per config and exits 1 when a result differs from the table. A failing `real*` config is a bug in the code or the model: run it with `VERIFY_TRACE=1` for the trace. A broken config that passes means the invariant no longer detects its mutation: fix the model before trusting `real`.

The replay (`engine/mac-autopilot/scheduler.d/locks-views-reclaim-race.test.sh`) runs the real `acquire_scheduler_lock` in separate processes and lets a rival act at the exact moment the waiter has judged the holder (a live holder that yielded, or a dead pid). It expects the waiter to be refused and the rival's lock to stay intact.
