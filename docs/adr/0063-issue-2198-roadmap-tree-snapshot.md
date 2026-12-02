# 0063 Reuse roadmap trees after a clean issue probe
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Issue-loop roadmap admission reuses a repository-matched tree snapshot only when its timestamp is within the configured TTL and a bounded updated-issue probe, with the configured overlap, returns a complete zero-result response. A changed or unusable probe follows the full-tree read, then the existing stale fallback or closed admission.
> **Do not:** treat a failed, malformed, incomplete, expired, or repository-mismatched probe or snapshot as proof that the tree is unchanged, or renew the snapshot timestamp during reuse.
> **Rejected:** Reading the complete roadmap GraphQL tree on every issue-loop tick, because unchanged roadmap state should cost one bounded issue probe rather than a graph-sized read.
> **Consequences:** A successful reuse keeps the original completed timestamp and records the snapshot age. Full reads remain the only path that writes a new timestamp, and existing parent, blocker, hold, ordering, stale, and closed decisions continue to consume the same validated tree shape.
> **Terms:** issue loop, roadmap admission, issue update probe, roadmap tree snapshot

See [issue #2198](https://github.com/ZenoWangzy/zenoforge/issues/2198).
