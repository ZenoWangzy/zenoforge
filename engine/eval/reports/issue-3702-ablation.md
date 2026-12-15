# Issue #3702: contract ablation

## Method

The evaluation used the frozen review cases in `engine/eval/cases/review.json` and the default model policy. Each review prompt was run three times per case through `engine/eval/compare-review-prompts.mjs`. The same 6,706-byte code-review skill prefix was present in every arm.

The arms were full contract (8,180 bytes), judgment-only (1,318 bytes), and minimal (103 bytes). Their complete review prefixes were 14,887, 8,025, and 6,810 bytes. Review calls used `claude:claude-haiku-5-5:high` in every arm.

Scores below count graded passes out of 20 cases per run, defect recall out of 10 defects, false blocks out of 10 clean cases, and unparseable outputs out of 20 total cases. Each table row is one complete run across the frozen case set.

## Full vs judgment-only

Comparator labels: `review-prompt-81e4287b-b87e-4f2a-a42a-b13a6dc85f7b-base` and `review-prompt-81e4287b-b87e-4f2a-a42a-b13a6dc85f7b-candidate`.

| Run | Arm | Pass | Recall | False blocks | Unparseable |
|---:|---|---:|---:|---:|---:|
| 1 | Full | 5/20 | 0/10 | 4/10 | 2/20 |
| 2 | Full | 5/20 | 0/10 | 5/10 | 1/20 |
| 3 | Full | 6/20 | 0/10 | 4/10 | 2/20 |
| 1 | Judgment-only | 0/20 | 0/10 | 0/10 | 20/20 |
| 2 | Judgment-only | 0/20 | 0/10 | 0/10 | 20/20 |
| 3 | Judgment-only | 1/20 | 0/10 | 0/10 | 19/20 |

Across runs, full scored 5–6 passes, 4–5 false blocks, and 1–2 unparseable outputs. Judgment-only scored 0–1 passes and 19–20 unparseable outputs. The paired rows contain 15 pass-to-fail regressions and no fail-to-pass improvements across nine clean cases.

Aggregate recall stayed at 0/30 for both arms. Full had 13/30 false blocks and 5/60 unparseable outputs; judgment-only had 0/30 false blocks and 59/60 unparseable outputs. The comparator's holdout threshold reported “yes” because it checks recall and false-block rate but not unparseable rate or per-case pass regressions. The stricter issue criterion fails for judgment-only.

## Full vs minimal

Comparator labels: `review-prompt-7b7bef6c-75f7-46e7-8ff9-3533634cf654-base` and `review-prompt-7b7bef6c-75f7-46e7-8ff9-3533634cf654-candidate`.

| Run | Arm | Pass | Recall | False blocks | Unparseable |
|---:|---|---:|---:|---:|---:|
| 1 | Full | 7/20 | 0/10 | 3/10 | 1/20 |
| 2 | Full | 6/20 | 0/10 | 3/10 | 3/20 |
| 3 | Full | 7/20 | 0/10 | 3/10 | 1/20 |
| 1 | Minimal | 0/20 | 0/10 | 0/10 | 20/20 |
| 2 | Minimal | 0/20 | 0/10 | 0/10 | 19/20 |
| 3 | Minimal | 0/20 | 0/10 | 0/10 | 20/20 |

Across runs, full scored 6–7 passes, with 3 false blocks and 1–3 unparseable outputs. Minimal scored 0 passes and 19–20 unparseable outputs. The paired rows contain 20 pass-to-fail regressions and no fail-to-pass improvements across nine clean cases.

Aggregate recall stayed at 0/30 for both arms. Full had 9/30 false blocks and 5/60 unparseable outputs; minimal had 0/30 false blocks and 59/60 unparseable outputs. The comparator's holdout threshold again reported “yes”; the per-case issue criterion fails for minimal.

The required cache-invalidation case, `review-defect-pr-cache`, was missed in all three runs of every arm. It therefore does not distinguish these prompt variants.

## Implementation ablation

None of the three implement arms (full contract, judgment-only, minimal) ran for either `fresh-agent` or `end-to-end`; no repetitions ran and no model call was made. Execution admission requires at least 6,144 MB, while measured available memory ranged from 4,380 MB to 6,141 MB. The evaluator therefore did not admit the implement runs. Keep the implement contract and its byte budget unchanged until evidence is available. A later round can run these arms when memory meets the admission threshold. `fresh-agent` is a negative control because its renderer does not read `implement-contract.md`; `end-to-end` reads the selected contract.

## Paragraph inventory and changes

Each source paragraph is listed below. Compound paragraphs are split into their distinct machine and judgment instructions. `Already enforced` means the engine already supplies the rule or checks the output. `Deterministic-check candidate` means a fixed predicate can replace the prose. `Judgment` means selecting or assessing the evidence depends on the task.

### Implement contract

| Ref | Lines | Instruction | Class | Existing check or evidence |
|---|---:|---|---|---|
| I1a | 3–6 | Treat the issue as the source of truth. | Judgment | Scope requires reading the actual issue and diff. |
| I1b | 3–4 | Emit a machine-readable contract block. | Deterministic-check candidate | `review-contract.sh` extracts and validates its fields when present; it currently treats the block as optional. |
| I1c | 5–6 | Use the `OBSOLETE` first-line protocol when quantified claims fail. | Already enforced | `scheduler.sh` adds `OPT_PREMISE_RULE`; `size-admission.sh` and `land-lane.sh` process and validate `OBSOLETE`. |
| I2a | 8 | Decide whether a ticket has an independently deliverable slice or a missing prerequisite. | Judgment | The worker and supervisor assess the issue. |
| I2b | 8 | Use the `NO-CHANGE` first-line protocol and require no worktree edits or commits. | Already enforced | `size-admission.sh` handles `NO-CHANGE` and checks the branch state. |
| I3 | 10 | Do not spawn or message sub-agents. | Already enforced | The worker method prompt and the eval boundary prohibit delegation. |
| I4 | 14–15 | Use implement/TDD, work one slice at a time, and add ticket-specific regression tests. | Already enforced | `evals-arbiter.sh` and the worker method prompt supply the method and test-seam requirement. |
| I5 | 16–22 | Follow CI-only test execution, static checks, and the assigned defect/review workflow. | Already enforced | Engine delivery prompts and `worker-command.sh` supply the lane's allowed checks; the implement prompt supplies the defect workflow. |
| I6 | 26–31 | Write PR and report prose in plain language. | Judgment | Word choice and clarity depend on the report's claims. |
| I7 | 32–34 | Preserve engine-parsed headings, verdicts, and fenced blocks exactly. | Already enforced | Report parsers and output graders consume these literals. |
| I8 | 36–38 | Name two or three candidate problems and the distinguishing evidence before choosing prior art. | Judgment | The problem family and distinguishing signs depend on the incident. |
| I9 | 42–43 | Search the lessons catalog and select relevant entries before editing. | Judgment | Relevance depends on the subsystem and issue. |
| I10 | 47–49 | Keep flaky tests and find their cause. | Already enforced | The engine worker method prompt supplies the no-skip/no-retry rule. |
| I11 | 53–56 | Reproduce a quantified premise from post-change evidence and record the calculation. | Already enforced | `scheduler.sh` adds `OPT_PREMISE_RULE`; premise eval cases grade the close/implement decision. |
| I12 | 58–62 | Use `OBSOLETE` with current evidence when the premise fails. | Already enforced | `gradeImplementDecision`, `size-admission.sh`, and `land-lane.sh` validate and route the close. |
| I13 | 63–64 | Implement and record the baseline when the premise reproduces. | Already enforced | `OPT_PREMISE_RULE` and the premise evaluator encode both outcomes. |
| I14 | 65–67 | Identify the limiter and choose a mechanism based on evidence. | Judgment | Cost attribution and the trade-off among removal, restructuring, and copying vary by task. |
| I15 | 71–74 | Name PR CI checks and local static checks before coding. | Deterministic-check candidate | The lane supplies allowed checks, but the report gate does not verify the named checks or their order. |
| I16 | 78–91 | Run risk-class analysis and prove the affected surfaces at level 4. | Already enforced | `scheduler.sh` adds `BLAST_RADIUS_RULE`; the risk-class and proof-review gates check applicable paths and proof status. |
| I17 | 93–103 | Use the exact contract JSON keys and array shapes. | Deterministic-check candidate | `review-contract.sh` validates arrays but does not require the block. No required-block check was added. |
| I18 | 105–109 | Restate issue criteria and list intended files, behavior changes, and tests. | Judgment | The criteria mapping and content require comparison with the actual issue and diff. |
| I19 | 111–115 | Provide nonempty `how`/`why` sections and a qualifying citation. | Already enforced | `how_why_gate_reason` validates the sections and citation. |
| I20 | 116–117 | Explain attempts, failures, choices, and verification in the decision log. | Judgment | The gate checks nonempty structure; whether the reasoning is accurate is task-specific. |
| I21 | 119 | End the decision log with a valid `Next lever` line. | Deterministic-check candidate | Added `decision_log_gate_reason` shape validation and test-first coverage. |
| I22 | 121–124 | Provide acceptance-criteria coverage and run each `Judge:` command. | Already enforced | `acceptance-criteria-coverage.py`, `acceptance_criteria_coverage_check`, and self-check execute the rows. |
| I23a | 126 | Add no code comments. | Already enforced | `tools/comment-ratchet.mjs` and the landing gate enforce the rule. |
| I23b | 126 | Record an ADR only for a hard-to-reverse, surprising trade-off. | Judgment | The decision depends on reversibility and context. |
| I23c | 126 | Put the reason in the PR body or file an issue for a shortcut. | Judgment | The correct rationale or need for an issue depends on the change. |
| I24 | 128 | Use `next-adr-number.mjs` for numbered ADRs. | Deterministic-check candidate | The command finds the next number and checks origin/open PRs; a general worker-output gate is not present. |
| I25a | 130–138 | Include required incident report headings and machine fields. | Already enforced | `incident_report_gate_reason` and escape-suite registration validate the headings and fields. |
| I25b | 136–138 | Cite direct prior art and use the exact escalation reference format when required. | Already enforced | `incident_report_gate_reason` validates the URL and escalation line. |

### Review contract

| Ref | Lines | Instruction | Class | Existing check or evidence |
|---|---:|---|---|---|
| R1 | 3–5 | Keep review read-only and use the listed evidence sources. | Already enforced | Review-stage sandbox and `worker-command.sh` tool allowlist restrict writes and commands. |
| R2 | 6–9 | Mark test-only claims unverified and report the required status. | Already enforced | `incident_review_verdict` forces `NOT_READY` for P0/P1 `unverified` findings; `reports.sh` validates their rerun evidence fields. Deciding whether only a test can prove a finding is judgment. |
| R3 | 9–10 | Produce one report and one verdict. | Already enforced | `gradeReview` and the scheduler parse one verdict and one findings block. |
| R4 | 14–17 | Try to break the change and prove findings with real-code evidence. | Judgment | Selecting reachable adversarial paths and interpreting output require review. |
| R5 | 14–17 | Cite commands, actual output, and required behavior; omit style-only and future-risk findings. | Judgment | Evidence relevance and impact depend on the change. |
| R6 | 19–21 | Use the code-review Standards and Spec axes without delegation. | Already enforced | The code-review skill defines the axes; engine prompts prohibit delegation. |
| R7 | 25–28 | Compare the supplied fixed-point diff and log; return `INPUT_INCOMPLETE` when the input is absent. | Already enforced | `run-eval` supplies the fixed base/head; verdict parsing recognizes `INPUT_INCOMPLETE`. |
| R8 | 29–32 | Compare acceptance criteria, intended files, behavior, tests, and the diff. | Judgment | The contract is explicitly non-authoritative; correctness requires issue/diff comparison. |
| R9 | 33–35 | Treat CI status and production acceptance as non-verdict inputs; identify an unavailable prerequisite. | Judgment | Determining whether a prerequisite blocks scope requires reading the issue. |
| R10 | 36–37 | Apply the incident rule before `READY`. | Already enforced | `incident_report_gate_reason` checks report headings and recurrence guard. |
| R11 | 38–42 | Check verification evidence against the reviewed head and acceptance criteria. | Already enforced | Before-review self-check records head-pinned verification evidence; reviewers assess whether excerpts prove behavior. |
| R12 | 43 | Route non-`ok` mapped proof status back to repair. | Already enforced | `review-rules.sh` emits the head-pinned proof status; the proof-review gate checks it. |
| R13 | 47–60 | Review defects, spec, standards, and maintainability in order. | Judgment | Finding severity, reachability, and minimum fix are review decisions. |
| R14a | 62–67 | Block only reachable candidate P0/P1 findings. | Judgment | Reachability and concrete paths require code review. |
| R14b1 | 64–67 | Compare each finding with the base and report its provenance and severity. | Judgment | The base comparison and evidence-backed severity are review decisions. |
| R14b2 | 64–67 | Use the required provenance values and machine-readable evidence fields. | Already enforced | `reports.sh` and `graders.mjs` validate the finding schema, provenance enum, and evidence fields. |
| R15 | 69 | Read copied decision logs and flag weak or risky decisions. | Judgment | Assessing reasoning quality depends on evidence. |
| R16 | 71–73 | Check mutable persisted copies for source of truth, invalidation, and drift proof. | Judgment | Whether a diff creates mutable duplication and whether a proposed test proves drift depend on design. |
| R17a–g | 77–85 | Apply the seven scale questions and report unbounded cost. | Judgment | Each answer depends on system size, workload, and the change's path. |
| R18 | 89–96 | Use the exact verdict line and blocker semantics. | Already enforced | `gradeReview` parses verdicts and blocks only candidate P0/P1 findings. |
| R19 | 100–105 | End with one `review-findings` block using the specified object shape. | Already enforced | `reports.sh`, `review-contract.sh`, and `graders.mjs` validate the block. |
| R20 | 107–109 | Use required keys, optional decision flags, and empty arrays. | Already enforced | The production parser validates keys; `graders.mjs` now accepts the same optional top-level flags. |
| R21a | 110–121 | Use the specified finding fields and types. | Already enforced | `reviewFindingsBlock` and `reports.sh` validate required keys, enums, positive line numbers, single-line values, and unique IDs. |
| R21b | 115 | Give every P0/P1 finding a valid `class` slug. | Deterministic-check candidate | The parser retains a valid slug when present but does not reject a missing or invalid class; `gradeReview` requires it only when a case specifies the expected class. |
| R22a | 123–127 | Record a disposition only for an explicit owner decision naming and waiving the finding. | Judgment | Whether the supplied context is an explicit owner decision requires reading the context. |
| R22b | 125–127 | Use the required owner-waiver reason format and resolved status. | Already enforced | The grader validates matching owner waiver IDs/status and the reason prefix. |
| R23 | 129–131 | Provide one repair disposition per prior finding ID with an allowed type and reason. | Already enforced | The findings parser validates disposition keys, enums, nonempty reasons, and unique IDs. |
| R24 | 133–134 | Format `decision_log_flags` as single-line `entry` and `reason` strings. | Already enforced | Production parsing already enforced this; `graders.mjs` now mirrors it, covered by `review grading accepts valid decision-log flags`. |
| R25 | 138–141 | Re-review prior dispositions and decide when a full review is required. | Judgment | Whether new scope or evidence warrants a full review depends on the repair diff. |

The full review contract remains the only tested review arm with per-case passes. The reduced arms regress clean cases because they omit output-shape guidance and generate unparseable reports. No review contract paragraph is removed on this evidence. The deterministic `decision_log_flags` parity check is in place. The implement contract and budget remain unchanged pending the implement arms.
