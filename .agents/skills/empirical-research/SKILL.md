---
name: empirical-research
description: Settle competing approaches or uncertain claims by comparing real evidence against project principles and measurable goals; design bounded experiments, evaluate comparable baselines and document adopt/adapt/reject decisions.
---

# Empirical research

Use evidence to decide, not research as a substitute for delivery.

1. State the concrete decision, hypothesis and alternative(s), including the current approach/no change. Read relevant design-principles and project-goals evidence first; use the existing accepted criteria rather than creating three new documents. If a material criterion is missing, use the appropriate skill and mark unresolved assumptions.
2. Search for the known problem and existing solutions before designing new ones: use solve steps 1–5 for a recurring defect or missing precedent; for a topic, use research and open relevant primary sources. Record credible candidates as adopt/adapt/reject against the requirements. Distinguish published claims, direct observation and inference.
3. Before testing, specify comparable baseline and candidate, representative inputs and negative cases, metric definitions, sample size/window, acceptance threshold, guardrails and falsification condition. Prefer a small reversible isolated test, existing verification tools and existing fixtures. Use read-only evidence or authorized controlled experiments; never modify live data, broaden permissions, spend, deploy or publish because a skill suggests it. Respect the host's lane and test rules.
4. Collect results using the same measurement basis; retain raw evidence, reproducible command/fixture or source, version, observed variance and limits. Do not report planned tests as completed. If reliable experiments cannot run, say what is untested and make only a provisional evidence-based recommendation.
5. Compare each candidate against the goals and principles. Return adopt/adapt/reject/defer, the trade-offs, confidence and next acceptance step. Use ask-zeno's normal build/fix/judge route for implementation; do not recurse into the same research step.

Output: decision | criteria | baseline vs candidate evidence | guardrail checks | verdict/limits | next action. Save a compact evidence record with the existing task/spec, not an indiscriminate knowledge dump.

Example: compare a batched lookup with the current implementation on the same authorized synthetic workload; check p50/p95, returned records and duplicate effects. A speedup with wrong results fails even if timing improves.

Idea acknowledged: [Lauren Tan, three elemental skills, 2026-12-28](https://x.com/poteto/status/2137630422595231887). This implementation is an independent project-specific adaptation.
