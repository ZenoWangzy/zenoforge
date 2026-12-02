# Check the prepared pin before merge
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Before merging a change to engine code, bundled engine skills, or the pin tool, build and check the PR head's immutable engine artifact and run its engine-owned pin gates. Preparation does not load target configuration, pack files, or build hooks.
> **Do not:** run target code during engine pin preparation, use dry-run provenance to publish a pin, or treat product integration checks as engine release gates.
> **Rejected:** Running candidate or live target landers during pin preparation, because product integration checks belong in product CI.
> **Consequences:** The lane refuses with the selected SHA and artifact gate message when preparation fails. A candidate behind engine main, or an engine main ref that moves during checking, must be checked again; the lane requests an update to a stale PR branch. Preparing and checking the artifact adds work only for affected PRs.
> **Terms:** engine artifact, engine pin, merge lane

The merge call pins the PR head but cannot atomically pin the engine main ref. Engine main can still move between the final check and the merge.

See [issue #2037](https://github.com/ZenoWangzy/zenoforge/issues/2037) and [ADR-0009](0009-skip-ci-must-not-hide-tested-files.md).
