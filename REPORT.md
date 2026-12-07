# Fix-forward report: PR #3211 review findings

## Pre-edit caller audit

Caller search used `git grep` from this clone before implementation edits.

- `tools/pin-fail-triage.sh` is called by `tools/auto-pin.sh:303`. Its end-to-end fixture is `tools/pin-fail-triage.test.sh`; related copies or path rules appear in `engine/auto-pin-zero-vecta-writes.test.sh:108`, `engine/auto-pin.test.sh:21`, `engine/focused-test-paths.mjs:34`, `engine/focused-test-paths.test.mjs:225`, and `engine/merge-pr-helper.test.sh` (path fixtures).
- `tools/main-red-revert.sh` is called by `tools/pin-fail-triage.sh:77`. It is exercised by `tools/main-red-revert.test.sh` and copied or invoked by `tools/pin-fail-triage.test.sh`; path rules appear in `engine/focused-test-paths.mjs:34` and `engine/focused-test-paths.test.mjs:225`. `engine/sweep-merges.sh` refers to main-red revert PRs by name but does not call this script.
- `load_failure_context` is local to `tools/main-red-revert.sh`; its only call is at line 571.

The current task is queue row `3459-zf-3211-fixfwd`. Its named review is the saved review for merged PR #3211. The review's four findings are CLI workflow coverage, a silent missing-marker deferral, repeat edits and opened alerts for an existing revert PR, and suite-list spacing.

## prior-art

### Classic variant

This combines idempotent event notification with lossless updates to a shared record. The signal is repeated execution against the same missing marker or existing PR. The formatting issue is a separate Bash array-join misunderstanding.

### Experts

- GNU Bash Reference Manual, [Arrays](https://www.gnu.org/software/bash/manual/html_node/Arrays.html), documents that a quoted `${array[*]}` joins with only the first character of `IFS`.
- GitHub CLI manual, [`gh pr view`](https://cli.github.com/manual/gh_pr_view), supports reading a PR body as JSON for a conditional update.
- John Lunney and Sue Lueder, Google SRE's [Postmortem Culture](https://sre.google/sre-book/postmortem-culture/), describe recording root causes and preventive actions after failures.

### Mental model

Treat a missing marker and the automatic-revert PR as observed state. Emit an alert when the relevant state changes. Keep validated PR context by appending a new record only when that run's context is absent. Format suite lists explicitly.

### Mature solutions

- **Adapt:** `MAIN-RED-WAIT-NEWER` already stores the last alert state and suppresses identical repeats; the pin triage uses a small marker-state file for the same transition rule.
- **Adopt:** `gh pr view --json body --jq .body` supplies the existing PR body; the script preserves it and adds context only when it is new.
- **Adopt:** Bash `printf` with an explicit `, ` separator replaces the incorrect multi-character `IFS` join.
- **Adapt:** The CLI workflow already has a `workflow_dispatch` trigger and the implementation forwards the selected workflow. End-to-end fixtures now lock that behavior down.

### Community practice

The SRE postmortem guidance informs the record and prevention: tests preserve the failure shape, and the rule row names the behavior they enforce. Its incident-reporting analogy ends at the code-level prevention used here.

### Decision

Keep the CLI behavior and add end-to-end coverage. Deduplicate missing-marker alerts by observed state, preserve existing revert PR content while appending distinct validated context, emit alerts on PR opening or context change, and join suites explicitly. These local regressions have direct test seams, so no broader lint or architecture change was needed.

## Work log

### Findings

- The CLI workflow handoff already preserved `cli-tests`; added tests now verify pin-triage failure context and main-red main-run lookup, verdict lookup, and dispatch all retain the selected workflow.
- Missing or malformed `PIN-ON-RED` context still prints the deferral each tick, while the alert file records one alert for each transition into an unmatched state. A valid marker records the resolved state.
- Reusing a revert PR reads and preserves its body, appending a new validated failure context only when needed. The alert says `opened` for a new PR and `updated` only when new context is recorded; unchanged state produces no new alert.
- A second run for the same culprit with a distinct failure context appends the new run and emits one update alert; repeating that context stays quiet.
- Multiple failed suites are joined with comma-space separators.

### Reproduction

- Before the pin-triage fix, `HOME=<isolated scratch home> bash tools/pin-fail-triage.test.sh` failed with `missing marker deferral did not alert`.
- Before the suite-format fix, `HOME=<isolated scratch home> bash tools/main-red-revert.test.sh` failed at `(at) failed suites are separated by comma and space`; the observed context was `engine/mac-autopilot/scheduler.test.sh,tools/second.test.sh`.
- Before the PR reuse fix, the main-red suite failed at the body-preservation assertion and both repeated-alert assertions.

### Verification

- `HOME=<isolated scratch home> bash tools/pin-fail-triage.test.sh` — passed.
- `HOME=<isolated scratch home> bash tools/main-red-revert.test.sh` — passed, including retention of the first run context when a distinct context is appended and deduplicated.
- `bash -n` on both scripts and both test files — passed.
- `git diff --check` — passed.
- `bash tools/size-ratchet.sh` — passed.

### Root cause

The missing-marker branch exited after stdout only. PR reuse rewrote the whole body and always reused the `opened` alert wording. Bash's `${array[*]}` join used the first `IFS` character, which was the comma.

### Proof

The two whole-file test commands above are the judge. The pin-triage test now exercises repeated missing-marker deferrals and CLI workflow context; the main-red test exercises CLI run and dispatch routing, multiple-suite formatting, and repeated existing-PR state.

### Guard

Both touched shell test files enforce these behaviors. The main-red failure-context practice and enforced-rule row now list the workflow, alert, body-preservation, and suite-format rules.

### Delivery

Pushed branch `agent/zf-3211-fixfwd` and opened [PR #3258](https://github.com/ZenoWangzy/zenoforge/pull/3258), referencing source PR #3211. PR CI started; its three reported checks were pending when recorded.
