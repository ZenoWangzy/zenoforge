# GitHub stage-label model
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Model every label in `ALL_STATE_LABELS`, plus `on-hold` and `tracker`, as a distinct stage label. Check the shared issue and unit loop writer with a per-issue lock and preserve the deployed-close pair as an explicit counterexample until its semantics are resolved.
> **Do not:** Treat `concluded` and `released` as one abstract label or treat the lock-disabled stale-read configuration as current behavior.
> **Rejected:** Model the unit ledger or issue loop alone, because both loops write the same GitHub stage labels through `issue_transition`.
> **Consequences:** The replay checks the source vocabulary, transition table, shared writer and lock-before-read ordering. The deployed-close violation remains visible and is tracked by #2102.
> **Terms:** GitHub stage label, issue loop, unit loop, shared transition writer, stale read
