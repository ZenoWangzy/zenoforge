---
name: verify-land-direct-pending
description: Check a change to direct-main landing requests (land_register_post_push_range, queue_direct_reserve, queue_recover_direct_pending, recover-direct) against the TLA+ model and the real-code replay. Use when a diff touches the covered files.
---

# verify land direct pending

Property: a direct-pending-push request names the live lander; recovery never cancels a live landing. Background and configs: `README.md` in this directory.

## Covered files

- `engine/land-direct-main.sh (land_process_start_ticks, land_register_post_push_range)`
- `engine/land-direct-main-push.sh`
- `engine/land-queue-direct.sh`
- `engine/land-queue.sh (queue_direct_reserve, queue_direct_landed, queue_direct_cancel)`

`engine/related-tests.d/land-queue.json` maps them to `verify-model.test.sh` and `engine/land-queue-direct-pending.test.sh`.

## Steps

1. If the diff touches no covered file, stop: not affected.
2. Run `engine/land-queue-direct-pending.test.sh` (replay of the real functions), then `engine/formal/land-direct-pending/verify-model.sh` (TLC).
3. Exit 0: results equal the table in the README. If the diff changed what the model describes (a new state, a new writer), update the `.tla` and the replay first.
4. Exit 1: read the printed line. A failing `real` config or a replay FAIL is a bug in the change; do not edit the expectation to make it pass. A broken config that passes means the model lost the invariant.
5. Report one of: in sync, updated, bug, blocked (TLC missing).
