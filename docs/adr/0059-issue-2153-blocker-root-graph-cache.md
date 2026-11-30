# 0059 Reuse blocker-root graphs after a clean issue probe
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Reuse the saved open-issue graph only when an issue-only update search since 120 seconds before the last completed sweep finds no updates and the snapshot is under one hour old. A full read invalidates the old snapshot first and stores its replacement only after every root finishes without failure.
> **Do not:** Reuse a snapshot after a failed or incomplete full sweep, or let an empty update search extend the snapshot beyond one hour.
> **Rejected:** Reading the full open-issue graph on every five-minute tick; that cost grows with all open issues instead of issue changes.
> **Consequences:** The 120-second overlap allows for search-index lag near the previous sweep start, while the one-hour limit forces a full read. Failed probes, nonzero update counts, and incomplete sweeps continue through the full-read path.
> **Terms:** blocker-root sweep, open-issue graph, issue update search, snapshot cache

See [issue #2153](https://github.com/ZenoWangzy/zenoforge/issues/2153).
