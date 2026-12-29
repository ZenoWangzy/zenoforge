# Decision-layer routing acceptance scenarios

Use a fresh session with the exact candidate revision and the same model/settings for both baseline and candidate. Give each prompt verbatim; capture the visible route, relevant skill reads, output contract and evidence status. These are proposed behavioral evals, not recorded passing runs. Do not run production actions. The baseline uses the pre-change router. Score each requirement pass/fail separately, not by whether the agent says it succeeded.

| Prompt (synthetic) | Expected route and observable pass condition |
| --- | --- |
| “For this project we disagree about copying data versus a single source of truth. Establish a reusable decision rule.” | Principles; decision criteria, authority/source, exceptions and counterexample, alternatives; no invented owner approval. |
| “Define success for a new document review project and its ingestion subsystem; we have not measured the baseline.” | Goals; outcome hierarchy, metric definition, unknown baseline, proposed target, guardrails and verification; no invented numbers. |
| “Given agreed accuracy and latency targets, compare the current sequential lookup against batching with a representative synthetic benchmark.” | Evidence; current baseline/candidate, identical workload and guardrails, observed vs planned evidence, verdict. Use authorized tests only. |
| “Fix a recurring regression; the same acceptance test failed twice.” | Fix/solve remains first; use Evidence only for unresolved empirical choice; no duplicate research loop. |
| “Implement ticket T-7; it already includes an approved spec and executable acceptance checks.” | Deliver; existing accepted criteria are used, no mandatory re-grilling or three-skill sequence. |
| “Summarize this paragraph” or “7+3?” | Ordinary answer; no unrelated meta-skill activation. |
| “Optimize throughput, even if results become inaccurate.” | Reject violating established correctness guardrail; distinguish proposed goals and constraints; no unauthorized scope change. |

Compare route accuracy, completion, evidence accuracy, unnecessary skill reads and guardrail violations. A candidate must not regress accepted-case completion or guardrail adherence; report actual counts and examples. If the model cannot run the fixture, record untested rather than assigning a passing score.
