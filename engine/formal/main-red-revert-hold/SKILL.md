---
name: verify-main-red-revert-hold
description: Check a change to the main-red revert hold branch (tools/main-red-revert.sh, main_red_revert_claim_holder) against the TLA+ model and the real-code replay. Use when a diff touches the covered files.
---

# verify main-red revert hold

Property: a red head with no revert PR and no landed fix eventually gets a revert PR, unless a newer red head replaces it. A hold only alerts; it never records the head as decided.

## Covered files

- `tools/main-red-revert.sh (the holder branch, decided, hold-alerted)`
- `engine/lib.d/main-red.sh (main_red_revert_claim_holder)`

`engine/related-tests.d/main-red-revert-hold.json` maps them to `verify-model.test.sh` and `tools/main-red-revert.test.sh`.

## Steps

1. If the diff touches no covered file, stop: not affected.
2. Run `tools/main-red-revert.test.sh` (replay of the real script, cases k, k2, k3), then `engine/formal/main-red-revert-hold/verify-model.sh` (TLC).
3. Exit 0: results equal the table in the README. If the diff changed what the model describes (a new state, a new writer), update the `.tla` and the replay first.
4. Exit 1: read the printed line. A failing `real` config or a replay FAIL is a bug in the change; do not edit the expectation to make it pass. A broken config that passes means the model lost the invariant.
5. Report one of: in sync, updated, bug, blocked (TLC missing).
