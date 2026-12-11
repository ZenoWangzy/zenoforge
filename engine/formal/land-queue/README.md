# Land queue request model

Issue #3519. Property: a request whose lander may have pushed is never recorded failed while origin/main cannot be read; the outcome is unknown, so it is retried.

The model is `LandQueue.tla`: `queue_run` processes (one per ticket, split at fetches, the lander and the verification fetch) and a recover tick. `queue_push_possible` (engine/land-queue-direct.sh) is the evidence: the range file is written before the push, so no range file means nothing was pushed.

The fix has three parts in `queue_run` and `queue_retry_transient_lander_failure`: a failed verification fetch retries when the range file exists, a failed first fetch does the same, and retry exhaustion does not become `failed` while it exists. `FailWhenUnverified` and `ExhaustKeepsPushed` are those choices.

Out of scope: the recover tick writing `queued` over a request that just finished (unfiled, it self-heals), so the `real` config sets `RecoverOn = FALSE`.

## Run

```bash
bash engine/formal/land-queue/verify-model.sh        # TLC, all configs (needs TLC 1.7.4 under ~/.local/opt/tla)
bash engine/formal/land-queue/verify-model.test.sh   # the CI wrapper: downloads the pinned jar when CI=true
bash engine/land-queue-direct-pending.test.sh          # the replay of the real functions, no TLC
```

TLC install: `~/.local/opt/tla/jre/bin/java` and `~/.local/opt/tla/tla2tools.jar` (v1.7.4, sha256 in `verify-model.test.sh`). CI caches the jar through `.github/workflows/engine-tests.yml`.

## Configs

| Config | Expected | Meaning |
|---|---|---|
| `real` | pass | the code after the fix (`MaxAttempts = 1` so the first retry exhausts) |
| `before-fix` | `NoFalseFailed` violated | the code before the fix (#3519) |
| `exhaust-fails` | `NoFalseFailed` violated | mutant: retries run out into failed |
| `trust-range` | `LandedImpliesPushed` violated | mutant: recovery completes a request on the range file alone |
| `no-flock` | `AtMostOneLander` violated | mutant: no request lock and no unit-name guard |

## Reading a result

`verify-model.sh` prints one line per config and exits 1 when a result differs from the table. A failing `real` config is a bug in the code or the model: run it with `VERIFY_TRACE=1` for the trace. A broken config that passes means the invariant no longer detects its mutation: fix the model before trusting `real`.

The replay (`engine/land-queue-direct-pending.test.sh`) runs the real `queue_run` with a stub lander that pushes to a local bare repository, removes it and exits 3, then retries past `ZF_LAND_QUEUE_TRANSIENT_MAX_ATTEMPTS` and expects the request never to be `failed`.
