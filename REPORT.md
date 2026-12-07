# Fix-forward report: PR #3210

## Source record

- Queue row `3460-zf-3210-fixfwd` is the only open queue row naming this fix. Its note points to merged PR #3210, merge `0d7aeefc158cba262acdc4d13f7fb84cfc3dbff6`, and review `zenoforge-3210-544ca8a349e8a229ef7187eb700e3ccb58122eb2.md`.
- The re-review records F4: `optional_required` excludes `candidate_problems` and `selected_problem` from the fork schema required-field comparison. It also carries F3 from the earlier review: a null plan for a non-terminal verdict takes the corrective re-ask path.
- The earlier review records F3 as accepted because the runtime guard enforces the plan requirement on both advisor call paths. The task's ruling `fix_every_finding_every_station_2026_11_30` brings that inherited finding into this fix-forward scope.
- Rulings named by the task: `fix_every_finding_every_station_2026_11_30`, `zenoforge_resumed_2026_12_07`, and `small_changes_land_direct_2026_12_07`.

## prior-art

### Classic variant

F4 is a contract waiver: the checker derives required fields from the engine schema, then a second list opts selected required fields out of comparison. A fork can omit those fields and still pass. F3 is a schema/runtime mismatch: the flat structured-output schema allows `plan: null`, while the runtime asks again for a non-terminal verdict.

### Experts

- The source review for [PR #3210](https://github.com/ZenoWangzy/zenoforge/pull/3210) identifies both the intended plan rule and the inherited null-plan behavior.
- [OpenAI Structured Outputs schema documentation](https://developers.openai.com/api/docs/guides/structured-outputs) defines the supported schema subset used by the advisor response.

### Mental model

Treat the engine schema as the source of required fields. An exception list weakens that source. Treat a nullable field according to the response contract exposed to the model; a value accepted by the schema must not trigger a second request solely because the consumer expected a narrower schema.

### Mature solutions

- Required fields: adopt `required_at`, which recursively compares the fork with the engine schema; remove the waiver for fields the engine requires.
- Nullable plan: adapt the runtime boundary to accept explicit `null` as the schema permits, while continuing to re-ask for a missing or malformed plan object.

### Community practice

OpenAI documents that Structured Outputs uses a restricted JSON Schema subset. The advisor uses a flat root object with a nullable plan; the runtime should honor that declared null case.

### Decision

Remove the `optional_required` exemptions and make the prompt-contract regression reject a fork that drops either nested field from its required set. Accept explicit `plan: null` without another advisor request, while retaining one corrective re-ask for a missing or malformed plan object. Do not add a schema composition feature unsupported by the current response contract.

## Callers checked before source or test edits

Caller inventory from `git grep` in this clone:

| Changed file or function | Callers and readers |
| --- | --- |
| `engine/advisor-plan.mjs` / `advisorPlanAction` | `engine/advisor-core.sh:79` invokes the `action` CLI; `engine/advisor-plan.test.mjs:6` imports and exercises the export. The module's CLI dispatch at lines 98–100 calls the exported function. |
| `engine/advisor-plan.mjs` / `advisorPlanBrief` | `engine/advisor-core.sh:102` invokes the `brief` CLI; `engine/advisor-plan.test.mjs:6` imports and exercises the export. The module's CLI dispatch at lines 100–101 calls the exported function. |
| `engine/advisor-plan.mjs` / `matchesSchema` and `matchesReframe` | `matchesSchema` is recursive and is called by `advisorPlanAction`; `matchesReframe` is called by `advisorPlanAction`. `git grep` found no callers outside this module. |
| `engine/prompts/advisor.schema.json` | `engine/advisor-plan.mjs:6` reads it for runtime validation; `engine/advisor-config.sh:29` selects it for the single advisor; the run-advisor wrappers, prompt-contract checker, evaluation stage, and focused-test map consume it. |
| `engine/prompts/advisor.md` | `engine/advisor-config.sh:18` selects it; `engine/advisor-batch-incident.test.sh` reads the real batch/single prompt path; `engine/notify.test.sh`, evaluation and focused-test routing also read or track it. |
| `engine/prompts/advisor-batch.md` | `engine/advisor-config.sh:19` selects it; `engine/advisor-batch-incident.test.sh` reads it; the prompt-contract checker, evaluation and focused-test routing also read or track it. |
| `engine/publish-preflight/prompt-contract.json` | `engine/publish-preflight/prompt-contract-check.py:91` loads the contract; `engine/publish-preflight/prompt-contract-check.test.sh:10,47,66` copies and inspects it. |
| `engine/publish-preflight/prompt-contract-check.py` | `engine/publish-preflight/run.sh:197` invokes it; `engine/publish-preflight/prompt-contract-check.test.sh:15,159` invokes it. This file is not planned to change. |

Additional tracked test routing: `engine/focused-test-paths.test.mjs` maps `engine/advisor-plan.mjs` to `engine/advisor-plan.test.mjs`; `engine/related-tests.d/advisor-verdicts.json` maps the same source to that test. `git grep` found no direct caller of `engine/publish-preflight/prompt-contract-check.test.sh`; it is picked up by the shell-suite discovery and appears in `engine/captured-error-baseline.txt`.

## Root cause

The contract config exempted two engine-required nested fields from the fork schema comparison. The advisor's runtime validator had the same exemption and also treated a plan object with both reframe fields absent as valid. The null-plan branch contradicted the declared nullable schema: a non-terminal `plan: null` was sent through the corrective re-ask even though the schema accepts it.

## Proof

- Before: `node --test engine/advisor-plan.test.mjs` failed because `{ verdict: 'advised', plan: null }` returned `reask`, and `advisorPlanBrief` appended a synthetic missing-reframe section for `null`.
- Before: `bash engine/publish-preflight/prompt-contract-check.test.sh` failed the new regression with `a fork omitting engine-required plan fields passed: prompt-contract: OK`.
- After on WSL: `node --test engine/advisor-plan.test.mjs` passed all 9 tests.
- After on WSL: `bash engine/publish-preflight/prompt-contract-check.test.sh` printed `prompt-contract-check.test.sh: PASS`.
- Static checks passed: `node --check engine/advisor-plan.mjs`, JSON parsing for both changed schemas/configs, `bash -n engine/publish-preflight/prompt-contract-check.test.sh`, and `git diff --check`.
- Prompt sizes remain within their budgets: `advisor.md` is 23,896/23,918 bytes and `advisor-batch.md` is 7,946/8,192 bytes.
- `bash tools/size-ratchet.sh` and `node tools/comment-ratchet.mjs --changed de302dd8` passed. `node engine/public-text-guard.mjs --base de302dd8 --head HEAD` passed; the local private denylist was not configured, so the guard reported that list as skipped.

## Guard

- Fork schemas must keep both required reframe properties; the prompt-contract test removes them from a fork and requires the checker to reject it.
- Runtime plan validation now enforces every required property for a plan object. Explicit `plan: null` is accepted without a second advisor request or a synthetic brief section; missing and malformed plan objects retain the one-reask failure path.
- Both single and batch advisor prompts now describe the nullable-plan contract consistently with the schema and runtime.

## Review

- Fixed point: `de302dd8`, the task-start `HEAD` with merged PR #3210 already present.
- Standards review found no documented-rule violation. It flagged a repeated incomplete-plan test fixture; the test now uses one shared value for both re-ask assertions.
- Spec review found no implementation mismatch or scope creep. It requested that `last.md` be updated and that WSL be recorded for the focused test runs; both are recorded above.
- PR: [#3244](https://github.com/ZenoWangzy/zenoforge/pull/3244), opened in the lane merge flow.

## Repair #3259: keep fix-class merge refusals in repair

### Root cause

`no_finding_repair_route` held a unit in repair only when `merge-refused` was the latest history event. A no-push repair retry appends `repair-no-push`; on the next pass, the earlier same-head approval could then send the refused head to CI admission before the refusal was fixed.

### Change

- The latest `class=fix` refusal remains active until a later `repair-delivered` event records a new head.
- Added a regression case for a same-head approval followed by a fix-class refusal and a no-push retry.
- Updated `rule-n2105-merge-refusal-repair` to include the no-push retry contract.
- Updated PR #3244's body to identify the intentional reversion of the `optional_required` exemptions from PR #3210, as required by the merge refusal.

### History audit

- `git log -S` on the old `units.sh` predicate (`history[-1]` merge-refusal check): `daff2a3d Re-vendor Matt skills to upstream 64dedfb8f (#2571)`.
- `git log -S` on the new `units.sh` predicate (latest fix refusal until `repair-delivered`): no matching commit.
- `git log -S` on the added no-push retry fixture, assertion and failure message in `no-finding-repair-route.test.sh`: no matching commit for each line.
- `git log -S` on the old `rule-n2105-merge-refusal-repair` row: `e45d828a Retry transient merge refusals with a bound`; `daff2a3d Re-vendor Matt skills to upstream 64dedfb8f (#2571)`.
- `git log -S` on the updated `rule-n2105-merge-refusal-repair` row: no matching commit.

### Proof

- The supplied lane log for PR #3244 ends with `refuse:merge-pr:fix`; its redacted reason is carried to the existing branch repair route.
- Local test files and suites were not run, and no local test receipt was created, per the merge-without-tests ruling. PR CI is the test receipt for the pushed head.
- Static checks are recorded in `last.md`; line-level `git log -S` results are recorded above.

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
