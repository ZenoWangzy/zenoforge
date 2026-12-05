# Main push concurrency preserves per-commit verdicts
<!-- adr-header v1 -->
> **Status:** superseded by ADR 0069
> **Decision:** Group engine-tests push and manual dispatch runs by workflow, event and SHA with cancellation of running runs disabled. Keep pull-request runs grouped by PR number with cancellation enabled. Issue #2455 supersedes the earlier ref-grouping decision.
> **Do not:** let distinct main commits replace each other's pending runs or let a pull-request run join a push group.
> **Rejected:** Sharing a ref group bounds the pending queue by silently dropping candidate verdicts, preventing main-red attribution.
> **Consequences:** Each main SHA retains its existing eight-shard workflow, so a burst of N pushes schedules 8N shard jobs. Missing candidate verdicts are dispatched sequentially with one retry per SHA, at most 60 workflows across the existing 31-commit window.
> **Terms:** main push, pending run, per-commit verdict, main-red-revert

See [issue #2455](https://github.com/ZenoWangzy/zenoforge/issues/2455), superseding [issue #1952](https://github.com/ZenoWangzy/zenoforge/issues/1952) and [issue #1912](https://github.com/ZenoWangzy/zenoforge/issues/1912). Superseded by [ADR 0069](0069-issue-2653-main-push-selected-shards.md).
