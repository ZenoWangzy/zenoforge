# Main pushes select engine-test shards
<!-- adr-header v1 -->
> **Status:** superseded by ADR 0070
> **Decision:** Keep a separate engine-tests push run for every main SHA. Select suites from the diff against that commit's first parent and schedule only their selected shards. Run all eight shards when the workflow, focused selector, suite runner or selection inputs change. Keep workflow_dispatch full-suite so main-red-revert candidates without a usable verdict get full attribution coverage. This supersedes ADR 0023.
> **Do not:** coalesce distinct main SHA runs or apply focused push selection to workflow_dispatch candidate verdicts.
> **Consequences:** Every main commit retains a verdict while ordinary pushes spend runner time only on the selected suites. Changes that can alter selection or suite execution still run the full matrix.
> **Terms:** main push, per-commit verdict, focused selection, selected shard, candidate verdict, main-red-revert

See [issue #2653](https://github.com/ZenoWangzy/zenoforge/issues/2653), superseded [ADR 0023](0023-main-push-concurrency.md) and [ADR 0070](0070-issue-2992-coalesce-main-engine-tests.md).
