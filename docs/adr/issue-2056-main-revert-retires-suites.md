# Main auto-reverts retire removed suites
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** When a main revert removes selectable engine suites added by the culprit, push one retirement entry per suite in a follow-up commit in the same push, keyed to the revert SHA.
> **Do not:** put retirement entries in the revert commit; the final revert SHA cannot name itself, and the revert patch stays isolated.
> **Rejected:** leave removed suites unrecorded and rely on a later manual pin unblock, because the next pin then rejects the lost baseline suites.
> **Consequences:** suite-set-check accepts the removed baseline suites until their redo restores them, while the revert remains separately identifiable.
> **Terms:** main-red-revert, suite-set-check, retired-suites, baseline suite

The failure first recurred after [PR #2056](https://github.com/ZenoWangzy/zenoforge/pull/2056); prior retirements after #1304 and #1484 established the existing record format.

Git's [revert documentation](https://git-scm.com/docs/git-revert) records a reversal as a new commit. The [SRE Workbook's canarying guidance](https://sre.google/workbook/canarying-releases/) favors consistent automated release steps and state.
