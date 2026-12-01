# 0052 Dashboard and health views use separate locks
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** A full views pass tries to render the dashboard under the dashboard lock before health scoring runs under a separate health lock. If the dashboard lock remains held after the wait, the dashboard step is logged as skipped and health scoring still runs. Dashboard-only passes use the dashboard lock and can render while health scoring is active.
> **Do not:** Hold the dashboard lock while health scoring runs, or make dashboard freshness depend on health scoring finishing.
> **Rejected:** Reordering the two operations under one shared lock, which leaves dashboard-only passes blocked behind health scoring.
> **Consequences:** The existing dashboard cadence and each operation's overlap guard remain. When the dashboard lock is available, dashboard data is refreshed before a full pass can time out during health scoring; when it is held past the wait, the skip is visible and health scoring proceeds under its separate lock. Dashboard rendering and health scoring may overlap.
> **Terms:** dashboard, health scoring, views lock, full views

See [issue #2082](https://github.com/ZenoWangzy/zenoforge/issues/2082#prior-art).
