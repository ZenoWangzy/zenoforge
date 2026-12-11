---
name: verify-coord-effects
description: Check a change to the coordination effect intents (engine/coord/effects.sh, reconcile.d, ctl.sh effect clear) against the TLA+ model and the real-code replay. Use when a diff touches the covered files.
---

# verify coord effects

Property: every wanted effect ends done (`Resolved`), and a once effect runs a second time only after an operator accepted the risk (`OnceAtMostOnce`).

## Covered files

- `engine/coord/effects.sh (effect_reconcile, _effect_run_owned, _effect_write_jq)`
- `engine/coord/reconcile.d/*.sh (exit 0, 1, 2 contract)`
- `engine/coord/ctl.sh (ctl_effect_clear)`

`engine/related-tests.d/coord-effects.json` maps them to `verify-model.test.sh` and `replay.test.sh`.

## Steps

1. If the diff touches no covered file, stop: not affected.
2. Run `engine/formal/coord-effects/replay.test.sh` (real code, `ZF_COORD=on`, cases T1 to T5), then `engine/formal/coord-effects/verify-model.sh` (TLC).
3. Exit 0: results equal the table in the README. If the diff changed what the model describes (a new state, a new writer, a new reconciler exit), update the `.tla` and the replay first.
4. Exit 1: read the printed line. A failing `real-*` config or a replay FAIL is a bug in the change; do not edit the expectation to make it pass. A broken config that passes means the model lost the invariant.
5. Report one of: in sync, updated, bug, blocked (TLC missing).
