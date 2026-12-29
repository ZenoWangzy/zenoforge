---
name: project-goals
description: Translate an outcome into measurable project and subsystem success criteria, baselines, targets, guardrails and acceptance evidence. Use for new project direction, roadmap, unclear success or conflicting metrics; do not replace an existing accepted spec.
---

# Project goals

A goal states the outcome; a metric measures it; a target defines success; a guardrail prevents metric gaming.

1. Locate the current charter, spec, accepted tickets, dashboards and relevant operating constraints. Identify the beneficiary, expected change, current scope and explicit non-goals. Separate goals at project level from subsystem goals and task acceptance; each subsystem goal should support its parent goal.
2. For each serious goal, specify outcome, metric definition (unit, numerator/denominator or population where applicable), baseline and source/window, target and deadline or evaluation window, guardrails, verification method and ownership. Label unknown baseline or unapproved target as unknown/proposed; never invent a success number.
3. Choose a small set of outcome metrics plus leading indicators only when they predict the outcome. Include negative and boundary cases. Avoid proxy gaming: delivery count or latency alone cannot prove value, quality or correctness. Test comparability of data, cohort, load and versions.
4. Translate accepted targets into observable acceptance criteria, independently checkable commands or evidence when possible. For unknown baseline, first measure it and state what decision can follow. Do not silently turn a proposed goal into an enforced release gate or rewrite accepted requirements.

Output: goal hierarchy (project -> subsystem -> acceptance) and rows: outcome | metric/baseline | target/window | guardrail | proof/source | status. Reuse the project's existing goal/spec record when persistence is requested. Keep it concise.

Example: an order workflow should reduce reconciliation time while preserving exact balances and authorization; baseline and target need evidence or agreement, not assumptions. Measure comparable end-to-end cases and verify the invariant separately.
