# Deliver reliable changes with less rework

Measure the time to deliver the requested behavior and the work lost to repeat failures. A busy worker, a green check or a merged change alone cannot establish that result. The original ticket owns scope and acceptance. The [practice index](practices.md) and applicable decisions own constraints.

## Pick the decision that is still open

| Trigger | Principle and observable check | Evidence |
|---|---|---|
| Two safe designs compete | Prefer removing work over adding retries or capacity. Keep the alternative if the simpler design misses a required case. | Use `design-principles` with the governing decision, one example and a counterexample. Respect [scale principles](../design/AGENT-SCALE-PRINCIPLES.md). |
| Success is unclear | Reduce time to a correct delivery. Preserve independent checks, data boundaries and recovery. | Use `project-goals` to select one measure below and a failure that would invalidate the win. |
| An idea claims a gain | Compare to current behavior with the same input, versioned conditions and a rejection rule fixed in advance. | Use `empirical-research`. Reuse recorded runs or an authorized bounded comparison. An absent baseline means unmeasured. |

## Measure only the affected path

The task owner records the population, revision, time window, sample count, current value, agreed target and evidence location. Compare like workloads and models. Separate unfinished work, failures and missing evidence from successful samples. Keep an unapproved threshold a proposal.

| Path | Outcome | Check against a false improvement |
|---|---|---|
| Task through review | Elapsed time from first implementation start to ready to merge for comparable units. Report incomplete units separately. | Count units requiring repair or re-review over units with known results. Track reverts separately. Use [unit history signals](../../engine/mac-autopilot/unit_signals.py), keeping unknowns visible. |
| Review quality | Defects caught over completed defect runs and clean changes blocked over completed clean runs. | Keep tuning cases separate from unseen cases. Compare the same inputs with [the review runner](../../engine/eval/README.md). Incomplete results cannot establish a gain. |
| Release and recovery | Median and p90 hours from merge to release and from failure to recovery. | Report sample counts and release failures over all release attempts from [delivery metrics](../../engine/mac-autopilot/dora_metrics.py). Report downstream acceptance separately. |

## Keep the evidence with the work

1. Triage or split a task with its smallest real failure, desired result, invariant and check. Keep the parent outcome visible across children. Clear fixes reuse the original case. No additional questionnaire, issue or mandatory experiment.
2. Implement and repair against that case. In the existing decision log record baseline, choice, before/after evidence, counterexample and unresolved check with owner. Reference CI results when available. Never claim a future run or use this instruction to expand test or release authority.
3. Review the actual path against the issue. Flag a purported saving that hides retries or moves waiting to another stage. Keep existing finding and verdict rules. Record merge, adoption by the target and measured benefit separately.
4. On a repeat failure or a changed premise, compare the new version to the last evidence. Preserve the original failing input and add the smallest regression check. Route process failures through [retro](../../engine/prompts/retro.md) with the source event. Retest on a separate case before promoting a proposed rule. Reuse the owning record and replace superseded advice.

Example: compare two review instructions on [the same frozen cases](../../engine/eval/cases/review.json). Reject faster reviews that miss more defects or block more clean changes. If quality holds, check elapsed time and repair signals on comparable delivered units before claiming productivity gains. Keep downstream customer evidence in its own repository.
