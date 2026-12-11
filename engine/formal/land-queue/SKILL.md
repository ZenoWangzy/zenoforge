---
name: verify-land-queue
description: Check a change to the land queue verdicts (queue_run, queue_retry_transient_lander_failure, queue_push_possible) against the TLA+ model and the real-code replay. Use when a diff touches the covered files.
---

# verify land queue

Property: a request whose lander may have pushed is never recorded failed while origin/main is unreadable. Background and configs: `README.md` in this directory.

## Covered files

- `engine/land-queue.sh (queue_run, queue_retry_transient_lander_failure, queue_fetch_main_with_retry)`
- `engine/land-queue-direct.sh (queue_push_possible)`
- `engine/land-queue-lane.sh`

`engine/related-tests.d/land-queue.json` maps them to `verify-model.test.sh` and `engine/land-queue-direct-pending.test.sh`.

## Steps

1. If the diff touches no covered file, stop: not affected.
2. Run `engine/land-queue-direct-pending.test.sh` (replay of the real functions), then `engine/formal/land-queue/verify-model.sh` (TLC).
3. Exit 0: results equal the table in the README. If the diff changed what the model describes (a new state, a new writer), update the `.tla` and the replay first.
4. Exit 1: read the printed line. A failing `real` config or a replay FAIL is a bug in the change; do not edit the expectation to make it pass. A broken config that passes means the model lost the invariant.
5. Report one of: in sync, updated, bug, blocked (TLC missing).
