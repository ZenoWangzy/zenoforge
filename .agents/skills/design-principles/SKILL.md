---
name: design-principles
description: Establish, retrieve or refine durable decision criteria for a project; resolve a consequential trade-off against explicit principles, rather than returning aesthetic or architectural guesses. Use when deciding between viable approaches, when prior decisions conflict, or when the user asks to articulate principles.
---

# Design principles

A principle is a reusable decision rule, not a task or a metric. It should distinguish what to do when two desirable properties conflict.

1. Read the owner's instructions, repository guidance, relevant ADRs, standards, prior decisions and current goals. Reuse existing authoritative records. Separate mandatory constraints, established preferences and proposed principles; do not infer a permanent rule from one correction.
2. State the decision and alternatives. Express each relevant principle as **when A conflicts with B, prefer A because C; exception D; observable check E**. Name the scope, authority and source. Rank conflicting principles explicitly; security, data integrity, permissions and hard requirements are constraints, not negotiable taste.
3. Check two concrete examples, including a boundary or counterexample. A principle that recommends every alternative does not help; revise it. When a decision is unsettled, compare evidence using empirical-research. Ask only for an irreducible product or business choice that evidence cannot settle; for a worker without an available decision-maker, record the uncertainty and follow its existing authorized lane or conservative reversible default.
4. Return the selected alternative and rationale; record other viable choices. If asked to establish durable project rules, propose or update the existing authoritative record within the authorized scope. Never silently amend owner instructions or invent an approval. Clearly label a candidate principle as candidate until adopted by its authority.

Output: scope | constraint/principle and source | choice and alternatives | boundary/example | evidence or unresolved decision. Use a compact decision record, not a new policy document for every task.

Example: prefer a single authoritative source over copied logic when both meet the requirements; a local cache may be justified by measured latency with a freshness contract. A benchmark must preserve correctness.
