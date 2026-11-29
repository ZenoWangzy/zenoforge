# Main push concurrency favors queue time over per-commit verdicts
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Group engine-tests push runs by workflow, event and ref with cancellation of running runs disabled. Keep pull-request runs grouped by PR number with cancellation enabled, and manual dispatches grouped by SHA.
> **Do not:** key push runs by commit SHA or let a pull-request run join a push group.
> **Rejected:** Preserve every main commit's verdict with a separate group, because merge bursts queue full suites for too long.
> **Consequences:** Newer pushes replace pending runs, so some main commits receive no verdict. Main-red-revert judges the newest completed run.
> **Terms:** main push, pending run, per-commit verdict, main-red-revert

See [issue #1952](https://github.com/ZenoWangzy/zenoforge/issues/1952) and [issue #1912](https://github.com/ZenoWangzy/zenoforge/issues/1912).
