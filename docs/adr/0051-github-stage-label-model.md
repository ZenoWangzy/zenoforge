# GitHub stage-label model
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Model every label in `ALL_STATE_LABELS`, plus `on-hold` and `tracker`, as a distinct stage label. Check the shared issue and unit loop writer with a per-issue lock. A deployed close uses `released` as its one shared stage label; the closed issue state and local lifecycle record carry the terminal outcome.
> **Do not:** Recreate a deployed-close pair of `concluded` and `released` stage labels or treat the lock-disabled stale-read configuration as current behavior.
> **Rejected:** Model the unit ledger or issue loop alone, because both loops write the same GitHub stage labels through `issue_transition`.
> **Consequences:** The replay checks the source vocabulary, transition table, shared writer and lock-before-read ordering. The deployed-close configuration satisfies the one-stage-label invariant while reopening and close reconciliation continue to use the lifecycle state and `released` marker.
> **Terms:** GitHub stage label, issue loop, unit loop, shared transition writer, stale read
