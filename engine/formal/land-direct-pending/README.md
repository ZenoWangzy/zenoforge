# Direct-main landing request model

Issue #3518. Property: a direct-pending-push request names the live lander, so recovery never cancels a landing whose push still arrives, and a lander is never told its own request is gone.

The model is `DirectPending.tla`: a lander (`land-direct-main.sh` without `--enqueue`) reserves a request, pushes and acknowledges; a recovery pass (`queue_recover_direct_pending` in `engine/land-queue-direct.sh`) scans, fetches origin/main and decides under `allocator.lock`. The actions are split where the code releases the world.

Before the fix, `land_register_post_push_range` passed `$BASHPID` and a start-ticks read inside `$(...)` subshells, so the recorded pid was a dead subshell and recovery cancelled a live landing from a main fetched before the push. The fix records `$$`. `PidIsLander` is that choice.

## Run

```bash
bash engine/formal/land-direct-pending/verify-model.sh        # TLC, all configs (needs TLC 1.7.4 under ~/.local/opt/tla)
bash engine/formal/land-direct-pending/verify-model.test.sh   # the CI wrapper: downloads the pinned jar when CI=true
bash engine/land-queue-direct-pending.test.sh          # the replay of the real functions, no TLC
```

TLC install: `~/.local/opt/tla/jre/bin/java` and `~/.local/opt/tla/tla2tools.jar` (v1.7.4, sha256 in `verify-model.test.sh`). CI caches the jar through `.github/workflows/engine-tests.yml`.

## Configs

| Config | Expected | Meaning |
|---|---|---|
| `real` | pass | the code after the fix |
| `before-fix` | `CancelNeverPushed` violated | the code before the fix (#3518) |
| `lander-refused` | `LanderAckAccepted` violated | the lander's `direct-landed` refused after recovery cancelled |
| `no-ancestor-check` | `LandedImpliesPushed` violated | mutant: recovery marks landed without reading origin/main |
| `no-recheck` | `CancelNeverPushed` violated | mutant: no recheck of pid and state under the lock |

## Reading a result

`verify-model.sh` prints one line per config and exits 1 when a result differs from the table. A failing `real` config is a bug in the code or the model: run it with `VERIFY_TRACE=1` for the trace. A broken config that passes means the invariant no longer detects its mutation: fix the model before trusting `real`.

The replay (`engine/land-queue-direct-pending.test.sh`) runs the real `land_register_post_push_range` in a live process, then the real `queue_recover_direct_pending`, and also covers `recover-direct`, the sweep every queued landing runs. The sweep only touches rows older than ten minutes (`ZF_LAND_QUEUE_DIRECT_MIN_AGE`), so a lander still running pre-fix code is not cancelled under its push. A cancelled row means this base..head never reached main, not that the change never landed: a rebased retry registers a new range.
