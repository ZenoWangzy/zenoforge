# 0052 Dashboard and health views use separate locks
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** A full views pass renders the dashboard under the dashboard lock before health scoring runs under a separate health lock. Dashboard-only passes use the dashboard lock and can render while health scoring is active.
> **Do not:** Hold the dashboard lock while health scoring runs, or make dashboard freshness depend on health scoring finishing.
> **Rejected:** Reordering the two operations under one shared lock, which leaves dashboard-only passes blocked behind health scoring.
> **Consequences:** The existing dashboard cadence and each operation's overlap guard remain. Dashboard data is refreshed before a full pass can time out during health scoring; dashboard rendering and health scoring may overlap.
> **Terms:** dashboard, health scoring, views lock, full views

See [issue #2082](https://github.com/ZenoWangzy/zenoforge/issues/2082#prior-art).
