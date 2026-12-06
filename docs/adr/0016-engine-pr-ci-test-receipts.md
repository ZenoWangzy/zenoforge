# PR CI supplies test receipts for engine work
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Engine-prompted PR implement and repair workers add or update regression tests, run static checks, and push; same-head PR CI supplies test execution evidence and the merge receipt. Local receipts remain available for manual use but do not gate PR delivery.
> **Do not:** require local suite runs or local test receipts before an engine worker pushes or its PR merges
> **Rejected:** local suite runs as the default worker feedback loop and local receipts as a PR merge requirement
> **Terms:** test receipt, same-head PR CI, engine worker, `tools/test-receipt.sh`

Issue #1775 documented a worker spending more than two hours recording local receipts after its commits were complete. PR CI already runs the required suites against the pushed head, so it is the shared source of test evidence. The manual receipt tool stays available for human-run checks. At the time of this record, direct-main work used the post-land Pipeline; issue #2449 retired the general lane and moved factory target writes to PR CI. The narrow documentation and development-system exception is limited to ranges where every commit has no GitHub Actions skip instruction and a changed path read by a test; the push relies on normal main CI, while other target writes remain on the PR lane.

The guarded-recut hand template stays at its accepted version because no paired evaluation consumes it. Its older test instructions are overridden by the CI-only policy prepended by both hand dispatchers; the dispatchers explicitly state that precedence.

PR CI is the only receipt, so a failed check named in `ZF_MERGE_OVERRIDE` is left out of the receipt's green and required evaluation, and every other check still has to be green. Without that exclusion the named override passes the failed-check loop and the receipt refuses the same check, which holds every merge while a suite is red on main.

An Actions rerun can repeat only failed jobs. The receipt takes the suite selection from the latest attempt that ran `select`, then checks the latest job for each selected suite across subsequent attempts. Its matching rollup check must carry that job's URL, so an older run's same-named check cannot replace it. An unreadable or empty selection refuses the merge. GitHub can leave a run's PR association empty for [forked PRs](https://github.com/github/docs/issues/22501); the run must still match the head and event, and a run explicitly associated with another PR is excluded.

The receipt checks changed paths against both the helper checkout's and the PR head's `cli-tests` workflow; either match requires `cli`, and an unreadable workflow refuses the receipt. This approximates the PR merge-commit workflow and can refuse a valid receipt when a PR removes a matching path. If that happens, read the workflow at the run's merge commit instead ([#2077](https://github.com/ZenoWangzy/zenoforge/issues/2077)).
