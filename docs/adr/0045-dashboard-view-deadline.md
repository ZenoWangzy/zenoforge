# Bound dashboard views from launch
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Launch dashboard views every 180 seconds by default. Run dashboard and health as separate, ordered scheduler processes with separate locks and independent deadlines capped at 360 seconds from each step's launch, including startup and lock waits. Give the dashboard generator up to 330 seconds to publish completed sections, then allow until 360 seconds from its launch before an independent watchdog publishes the previous snapshot as partial and stops it. A full view is bounded by both step deadlines and their cleanup grace.
> **Do not:** start the only deadline after the views lock, or wait for the 900-second kill before publishing a partial snapshot.
> **Rejected:** a 720-second generator-only deadline, because startup consumes unmeasured time and a 300-second launch cadence can skip multiple runs while the lock is held.
> **Consequences:** The watchdog can publish a stale partial page even if the generator never starts. A dashboard timeout no longer consumes the health step's deadline. A killed health run may leave a quota stage; the next health run removes stages whose recorded process is no longer alive. A 330-second generator deadline leaves room for the approximately 250-second isolated run measured in PR #2031; the 180-second cadence leaves time for a partial write inside 600 seconds. More frequent launches add scheduler startup work. These bounds do not replace live freshness monitoring.
> **Terms:** dashboard view, partial snapshot, views lock, scheduler startup

See [issue #2045](https://github.com/ZenoWangzy/zenoforge/issues/2045) and [PR #2031](https://github.com/ZenoWangzy/zenoforge/pull/2031).
