# Coalesce main engine-tests pushes
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Group engine-tests push runs by `github.ref` with cancellation disabled, so one run can execute while GitHub retains only the newest pending run for main. Select suites from the latest successful completed push head on main through the current head; run all eight shards when no successful ancestor is available or selection inputs change. Keep pull-request runs keyed by PR number and candidate `workflow_dispatch` runs keyed by exact SHA, with full-suite coverage. Main incident scans read failures for the current main head, and recurring test-file scans use the latest three distinct main push heads in a 31-commit first-parent window ending at `origin/main`. This supersedes ADR 0069.
> **Do not:** Cancel a running main push, coalesce PR or candidate dispatch runs with main pushes, or use a failed, incomplete or non-ancestor run as the selection base.
> **Consequences:** A rapid sequence of main commits consumes at most one running and one pending engine-tests workflow run per ref. The head run covers changes since the last verified head; exact-SHA candidate dispatch keeps attribution available for commits skipped by coalescing. CI spend can be compared per merged PR after this policy lands.
> **Terms:** main push, last verified head, coalesced run, candidate verdict, exact-SHA dispatch, selected shard

See [issue #2992](https://github.com/ZenoWangzy/zenoforge/issues/2992), [GitHub concurrency groups](https://docs.github.com/en/actions/writing-workflows/choosing-what-your-workflow-does/control-the-concurrency-of-workflows-and-jobs) and [ADR 0069](0069-issue-2653-main-push-selected-shards.md).
