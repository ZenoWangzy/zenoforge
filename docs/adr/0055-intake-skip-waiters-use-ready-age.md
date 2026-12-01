# Intake keeps capacity waiters and pulls by ready age
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Keep one active JSONL row per eligible intake issue skipped after the current capacity target. Record its issue, gate, reason, next check and ready age; set the next check to `slot-free`. When intake runs again, offer saved waiters before fresh candidates, ordered by ready age, then apply the normal intake gates. Remove a row when the issue is admitted or no longer appears in a valid candidate scan.
> **Do not:** use the rolling scheduler log as queue state, add unit rows while capacity is full, or let a saved waiter bypass current intake checks.
> **Rejected:** append a new event on every refill, because the same waiter can recur across passes; keep one active row per issue instead.
> **Consequences:** Refill intake keeps skipped eligible issues visible beyond log retention and spends newly available capacity on the longest-waiting saved candidate. The ledger stays bounded to candidates in the current eligible scan.
> **Terms:** intake candidate, capacity waiter, ready age

The ledger is `$A/intake-skip-ledger.jsonl`. Each row is replaced by issue number and includes `ready_since_epoch` for ordering alongside `issue`, `gate`, `reason` and `next_check`. A fresh candidate scan prunes rows for issues that are no longer eligible. Intake rechecks the ordinary issue, dependency and task gates before admitting each waiter.
