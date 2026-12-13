# Bound dashboard views from launch
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Launch dashboard views every 180 seconds by default. Give dashboard and health their own 360-second budgets from launch, including scheduler startup and lock waits; full runs receive 720 seconds total. Give the generator up to 330 seconds to publish completed sections, leaving room for a partial write before the dashboard step expires. Reuse a successful dashboard when its input fingerprint matches inside the existing 300-second freshness window.
> **Do not:** start the only deadline after the views lock, or wait for the 900-second kill before publishing a partial snapshot.
> **Rejected:** one shared 360-second budget for a full run, because dashboard work can consume the health budget; a 720-second generator-only deadline, because startup consumes unmeasured time and a 300-second launch cadence can skip multiple runs while the lock is held.
> **Consequences:** The watchdog can publish a stale partial page even if the generator never starts. Health work keeps its own budget after the dashboard step. Each step records wall time and self-plus-child CPU in `views.log`. A 330-second generator deadline leaves room for the approximately 250-second isolated run measured in PR #2031; the 180-second cadence leaves time for a partial write inside 600 seconds. More frequent launches add scheduler startup work. These bounds do not replace live freshness monitoring.
> **Terms:** dashboard view, partial snapshot, views lock, scheduler startup

See [issue #2045](https://github.com/ZenoWangzy/zenoforge/issues/2045) and [PR #2031](https://github.com/ZenoWangzy/zenoforge/pull/2031).
