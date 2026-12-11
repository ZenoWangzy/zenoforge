# Coordination effect intents model

Issue #3520. Machine: the effect intents in a claim record (`engine/coord/effects.sh`, `engine/coord/reconcile.d/*.sh`, `engine/coord/ctl.sh effect clear`), live when `ZF_COORD=on`.

Properties: `Resolved` (every wanted effect ends done) and `OnceAtMostOnce` (a once effect runs a second time only after an operator accepted the risk with `ctl.sh effect clear`).

## Rules the code now follows

- `reconcile.d/*.sh` exit 0 (done, result on stdout), 1 (not executed and still wanted: an open PR, or a comment marker absent from a whole thread read), 2 (cannot tell).
- A once effect is retried on exit 1 only when the earlier command is known to have returned: `_effect_run_owned` records `exit` on the pending intent when the command fails. Without it (a crash, or a lease lost mid-command) the attempt may still land, so the intent stays unknown. `mail` and `deploy` have no proof of absence and always exit 2: they leave unknown only through `ctl.sh effect clear`. The reconcile that marks an intent unknown alerts `effect-unknown` to the supervisor inbox where `lib.sh` is loaded and writes a stderr line elsewhere (notify.sh loads without it); the caller also gets rc 3.
- `unknown` is reconciled again on the next `effect_run` of its key (and in the sweep that runs when a claim with a pending intent is acquired), so a closed-then-reopened PR resumes.
- `cleared` is consumed by the next `effect_run` of its key: pending again, then the command runs without a reconcile.
- Done entries past the window of 20: an idempotent one is forgotten, a once one stays in the record, without its result beyond the last 16 characters of its output, so a replayed key still dedupes (a mail replay still reads its HTTP status line). A new intent is refused (rc 3, nothing runs) when it would leave under 4 KiB of the 16 KiB claim record; with compact entries that is roughly 80 once effects per claim, fewer when the claim also carries a checkpoint (up to 8 KiB).
- Before #3520 the window code built `$drop` one level too deep, so nothing was ever pruned and the record filled until every write failed.

## Run

```bash
bash engine/formal/coord-effects/verify-model.sh        # TLC, all configs (needs TLC 1.7.4 under ~/.local/opt/tla)
bash engine/formal/coord-effects/verify-model.test.sh   # the CI wrapper: downloads the pinned jar when CI=true
bash engine/formal/coord-effects/replay.test.sh         # the real code with ZF_COORD=on, only gh stubbed (cases T1 to T5)
```

## Configs

| Config | Expected | Meaning |
|---|---|---|
| `real-comment` | pass | a once comment whose command returned nonzero is retried when its marker is absent |
| `real-mail` | pass | a once effect with no reconciler leaves unknown through the operator clear |
| `real-idem` | pass | an idempotent merge made unknown by a closed PR resumes after the reopen |
| `real-crash` | pass | a crash mid-command stays unknown until the operator clears it |
| `real-safe` | pass | all safety invariants with window 1, a crash, a failure, a PR close, a lost lease and the operator |
| `before-comment` | `Resolved` violated | before the fix: a proven-absent once comment became a permanent unknown |
| `before-cleared` | `Resolved` violated | before the fix: `effect clear` wrote cleared and nothing read it |
| `before-idem` | `Resolved` violated | before the fix: an idempotent unknown never resumed |
| `mut-prune-once` | `OnceAtMostOnce` violated | mutant: a done once key is forgotten past the window |
| `mut-no-exit-gate` | `OnceAtMostOnce` violated | mutant: retry on marker absence without the exit gate; a lease lost mid-command runs twice |
| `mut-rerun` | `OnceAtMostOnce` violated | mutant: a done once key runs again |
| `mut-phantom` | `DoneImpliesWorld` violated | mutant: done recorded before the command ran |
| `mut-foreign` | `NoForeignWrite` violated | mutant: complete without the owner check |
| `mut-order` | `OrderOK` violated | mutant: the done window is not maintained |
| `mut-clearany` | `ClearedOnlyOnce` violated | mutant: the operator clears an idempotent intent |
| `mut-type` | `TypeOK` violated | mutant: a state outside the code set |

## Reading a result

`verify-model.sh` prints one line per config and exits 1 when a result differs from the table. A failing `real-*` config is a bug in the code or the model. A broken config that passes means the invariant no longer detects its mutation: fix the model before trusting `real-*`.

The model has no `order` of mail versus comment kinds: `ProvOnce` marks the once keys whose reconciler can prove absence (comment). Its limits: one shared claim record, two processes, the claim lease modeled as an expiry event, GitHub reads taken as consistent after a write.
