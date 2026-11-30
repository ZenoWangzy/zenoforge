# Check the prepared pin before merge
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Before merging a lander, pin, or engine-owned resolved-config change, prepare the PR head's pin in an isolated target checkout and run that same commit through the candidate and live landers. A disposable engine clone models candidate-ancestry commits as merged by the PR solely to prepare intended-change rows; publication continues to require actual merged-PR provenance.
> **Do not:** publish a pin using dry-run provenance or substitute a fixed file-set fixture for the prepared commit.
> **Rejected:** Checking only the candidate lander or a pin containing only the build manifest, because the current live lander may refuse the file set the next pin actually produces.
> **Consequences:** The lane refuses with the pin's changed files and the lander's message if either check fails. A candidate behind engine main, or a main ref that moves during checking, must be checked again; the lane requests an update to a stale PR branch. Preparing and checking the pin adds work only for affected PRs.
> **Terms:** engine pin, intended changes, candidate lander, live lander, merge lane

The pin is prepared in a disposable clone whose remote is a local snapshot of target main. Each lander receives its own worktree at the same pin commit, so either preflight can rebase or amend without changing the other's input. The PR head is not on engine main yet; the disposable engine clone treats that head as main and supplies the prospective PR association only for its unmerged ancestry. The real pin script and its publication rules remain unchanged.

The merge call pins the PR head but cannot atomically pin the engine or target main ref. A main ref can still move between the final check and the merge.

See [issue #2037](https://github.com/ZenoWangzy/zenoforge/issues/2037) and [ADR-0009](0009-skip-ci-must-not-hide-tested-files.md).
