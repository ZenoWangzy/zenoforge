# Main-red revert hold model

Issue #3517. Property `NoStuck`: a red head with no revert PR and no landed fix eventually gets a revert PR, unless a newer red head replaces it.

The model is `RevertHold.tla`: one red head, one culprit, and one `Tick` per run of `tools/main-red-revert.sh`. A claim line in `main-red-revert.hold` (or an open PR naming the culprit) holds the revert; the hold expiring is an environment action, not a clock. `DecideOnHold = TRUE` is the code before the fix: the hold branch called `decided`, which wrote the red SHA to `main-red-revert.last` (non-pin) or the culprit to `pin-fail-revert.decided`, so the same head was "already decided" once the hold ended. The fix records "alerted for this hold" in `main-red-revert.hold-alerted` (`pin-fail-revert.hold-alerted` for pin mode), which is not a decision.

## Run

```bash
bash engine/formal/main-red-revert-hold/verify-model.sh        # TLC, all configs (needs TLC 1.7.4 under ~/.local/opt/tla)
bash engine/formal/main-red-revert-hold/verify-model.test.sh   # the CI wrapper: downloads the pinned jar when CI=true
bash tools/main-red-revert.test.sh                             # the replay of the real script (cases k, k2, k3)
```

## Configs

| Config | Expected | Meaning |
|---|---|---|
| `real` | pass | the code after the fix: hold alerts, no decision recorded |
| `safety-real` | pass | same, with the stop file enabled: hold and stop are respected |
| `before-fix` | `NoStuck` violated | the code before the fix (#3517) |
| `mut-ignore-hold` | `HoldRespected` violated | mutant: the hold file is ignored |
| `mut-ignore-stop` | `StopRespected` violated | mutant: the stop file is ignored |

## Reading a result

`verify-model.sh` prints one line per config and exits 1 when a result differs from the table. A failing `real` config is a bug in the code or the model. A broken config that passes means the invariant no longer detects its mutation: fix the model before trusting `real`.

The replay (`tools/main-red-revert.test.sh` cases k2 and k3) runs the real script with a fresh claim, then with the claim expired or removed on the same red head, and expects the revert PR on the second pass.
