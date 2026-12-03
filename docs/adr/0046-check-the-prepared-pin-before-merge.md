# Check the prepared pin before merge
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Before merging a lander, pin, or engine-owned resolved-config change, prepare the PR head's pin from the Zenoforge host-state snapshot and run the candidate build, check and config preflight. A disposable engine clone models candidate-ancestry commits as merged by the PR solely to prepare intended-change rows; publication continues to require actual merged-PR provenance.
> **Do not:** clone, run or write a target repository during pin preparation; read target repository files other than the configured migration gate when its host snapshot lacks it; publish a pin using dry-run provenance; or substitute a fixed file-set fixture for the prepared commit.
> **Rejected:** Running candidate or live target landers during pin preparation, because each target checks its own pin on its own side.
> **Consequences:** The lane refuses with the pin's changed files and the preflight message when preparation fails. A candidate behind engine main, or a main ref that moves during checking, must be checked again; the lane requests an update to a stale PR branch. Preparing and checking the pin adds work only for affected PRs.
> **Terms:** engine pin, intended changes, merge lane, host-state snapshot

The pin is prepared in a disposable engine clone whose remote is a local snapshot of engine main. The host-state snapshot supplies the current config and the candidate snapshot receives only the candidate's verified changes. The PR head is not on engine main yet; the disposable engine clone treats that head as main and supplies the prospective PR association only for its unmerged ancestry. The real pin script and its publication rules remain unchanged.

The merge call pins the PR head but cannot atomically pin the engine or target main ref. A main ref can still move between the final check and the merge.

See [issue #2037](https://github.com/ZenoWangzy/zenoforge/issues/2037) and [ADR-0009](0009-skip-ci-must-not-hide-tested-files.md).
