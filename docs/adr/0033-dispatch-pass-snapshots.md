# Dispatch pass snapshots
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** A dispatch pass takes a live-worker census and updates its count for workers it starts. After an unlocked priority lookup, it refreshes that census before dispatch. Before a local refill orders pending work, it refreshes and records issue reporter labels in one bounded, uncached census only when a reporter label is configured; otherwise it uses recorded labels without an issue census, and records the result in the ledger. It reads the PR census only when non-supervisor-owned PR-stage work is pending. Existing footprint waiters share a validated pass snapshot; an owner transition invalidates it.
> **Do not:** use this snapshot to admit a coordinated writer without the fresh post-claim check required by [ADR 0017](0017-fresh-snapshot-before-writer-admission.md).
> **Rejected:** Expire the census during a pass or refresh it in a command substitution: a long pass repeats the census under the step lock, and a subshell cannot retain the refreshed cache.
> **Consequences:** A worker that exits during the pass can occupy its slot until the next pass; the normal worker cache is invalidated when dispatch returns. If a priority lookup is unavailable, dispatch uses recorded facts instead of blocking unrelated work, so an unknown PR author or a changed issue label may be ranked without the latest information. A row that becomes ready during a lookup can likewise be ranked from recorded facts for that pass. A cached full-pass wait records the owner with unknown path attribution. A cached clear candidate runs the directory shadow check at its fresh admission check if it reaches that check.
> **Terms:** unit loop, dispatch pass, worker census, footprint wait, writer admission

See [issue #1967](https://github.com/ZenoWangzy/zenoforge/issues/1967).
