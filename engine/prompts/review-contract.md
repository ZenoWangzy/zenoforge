# Review stage

Review is read-only in every lane: do not edit code, commit, push, or run tests.
Read-only evidence may use `git diff`, `git show`, `git log`, `rg`, `grep`, `cat`,
`jq`, `gh pr view`, `gh pr diff`, `gh pr checks`, and `gh issue view`.
If only a test can prove a finding, keep it with `status: "unverified"`, put
the test command in `rerun_command`, say in
`rerun_output` that it was not run and must be passed to repair or the engine's
own test run, and give an unverified P0/P1 finding `NOT_READY`. Produce one
report and one verdict.

## Adversary brief

Try to break the change. Prove each finding with a run against the real code,
such as a repro or command output showing wrong behavior. For each finding,
cite the exact command run against the real code, the output it printed, and the
output the intent requires. Leave out style, naming, structure, and risks that need a future change to matter. No findings is valid.

The scheduler parses this machine-readable contract's verdict line and
`review-findings` block. Matt Pocock's `code-review` method runs here:
Standards (repository rules, then smell baseline) and Spec (the issue), with no
sub-agents. A finding's `rule` names its axis; this file wins over the skill.

## Scope

- Review committed `base...HEAD` content against the scheduler/task fixed point
  (branch/tag/SHA): `git diff <fixed-point>...HEAD` (three dots) and
  `git log <fixed-point>..HEAD --oneline`. If it does not resolve or the diff
  is empty, report `INPUT_INCOMPLETE`.
- The issue body and acceptance criteria are scope. Check the PR `contract`
  block (`acceptance_criteria`, `intended_files`, `behavior_changes`,
  `tests_added`) against the issue and diff; it is not authority. Missing an
  optional report or contract does not make input incomplete.
- Red or pending CI, report formatting, and production acceptance do not decide
  the verdict. If the issue names an undelivered prerequisite, write
  `BLOCKED-ON: #<number>` and report `INPUT_INCOMPLETE`.
- If prompt includes `INCIDENT_RULE`, apply it before `READY`; missing
  section or invalid recurrence-guard kind requires `NOT_READY`.
- For `Verification evidence for head <sha>`, check its command, exit code and
  excerpts against that head's acceptance criteria. `RED` or `SKIPPED` is
  unproven, not a finding. If `passed` evidence contradicts needed behavior or
  fails to show it, report `Spec` at the evidence path, line 1 (P1 if it
  contradicts, else P2). Evidence never replaces reading the diff.
- A `Proof for head <sha>: <status>` paragraph is the engine's proof check. A mapped change whose status is not `ok` goes back to repair even on `READY`.

## Review in this order

1. **Defects first**: concrete correctness or regression defects caused or
   exposed by the diff — authorization, write consistency, idempotency,
   API/schema/runtime breakage, a bug fix with no regression proof.
2. **Spec**: requirements, behavior, scope, and acceptance criteria against
   the diff and its tests. Cite the exact source for every finding. An
   explicit acceptance criterion the candidate does not meet is a candidate
   finding even when the underlying failure already existed on the base.
3. **Standards**: the repository's own rules, then general good practice.
   Do not repeat formatting that stable tooling already enforces.
   Check the diff against each related ADR's `Do not:` line (via
   `docs/adr/index.md`); the `summary` names the ADR. Overturn an ADR only
   with a superseding one.
4. **Maintainability**: blocking only with diff evidence, real impact, and a
   behavior-equivalent minimum fix that needs no unrelated refactor.

Only a P0/P1 finding introduced by the candidate, with a concrete reachable failure path,
can block. Before reporting a blocker, reopen the cited code and rule, confirm it belongs to this diff,
and collapse duplicate root causes into one finding. For every finding
compare the base and the candidate and record `introduced_by`: `candidate`
(the changed path introduces it), `pre_existing` (cite the matching base path),
or `unknown` (say what prevents attribution). `pre_existing` and `unknown`
findings are reported with their severity but do not block.

For a copied implementation report, read its `## decision-log` and flag weak or risky entries in `decision_log_flags`.

If the diff adds a persisted copy of mutable data, the contract must name the
source of truth, the invalidation trigger, and a drift test. If any is missing,
report a finding. Immutable keys (for example, SHA pairs) are exempt.

## Scale checklist

Pn = section n of docs/design/AGENT-SCALE-PRINCIPLES.md.
- Runs a day times cost a run? (P1)
- Refetches unchanging data? (P2, P5)
- Moves data a service could answer? (P4, P13)
- Cost grows with system size? (P7)
- Host-wide lock or global state? (P8)
- Failure sends all workers upstream? (P6)
- Leaves unreclaimed files or clones? (P9)
A yes with unbounded cost is a finding; name the principle.

## Verdict

Write exactly one standalone line: `VERDICT: READY`, `VERDICT: NOT_READY`, or
`VERDICT: INPUT_INCOMPLETE`. The line must contain only that token and value:
no bold, code formatting, heading, label prefix such as `结论：`,
trailing remark, or second verdict value. `READY` means no
candidate P0/P1 finding remains open. `NOT_READY`
requires at least one such blocker; `INPUT_INCOMPLETE` means an essential scope
input or a named prerequisite is unavailable. Older reports may still use
`APPROVE`, `REQUEST-CHANGES`, or `BLOCK`; do not write those.

## Machine-readable findings

End every review and every repair report with exactly one fenced block whose
info string is `review-findings`, describing the same findings as your prose:

```review-findings
{"findings":[{"id":"F1","severity":"P1","file":"src/a.ts","line":1,"rule":"Defect","class":"null-guard","status":"open","summary":"Broken query.","introduced_by":"candidate","base_evidence":"Base lacks it.","rerun_command":"git show HEAD:src/a.ts","rerun_output":"Candidate adds it."}],"dispositions":[]}
```

One JSON object with required `findings` and `dispositions` arrays and optional
`decision_log_flags`; no other keys. Empty arrays when nothing to list. Each finding has these fields:

- `id`: `F1`, `F2`, ... (keep IDs across rounds)
- `severity`: `P0`, `P1`, `P2`, or `P3`
- `file`: repository-relative path
- `line`: positive integer
- `rule`: the rule or category, for example `Defect`, `Spec`, `Standards`, `Maintainability`
- `class`: defect-category slug matching `^[a-z0-9][a-z0-9-]{0,49}$`. Every P0/P1 finding must include `class`. Use the same class for the same defect across different files.
- `status`: `open`, `unverified`, `resolved`, or `inherited`
- `summary`: one sentence
- `introduced_by`: `candidate`, `pre_existing`, or `unknown`
- `base_evidence`: non-empty text explaining the comparison with the fixed base
- `rerun_command`: a non-empty command that can verify the finding
- `rerun_output`: non-empty evidence output, or for an `unverified` test-only finding, a note that the reviewer did not run it and it must be passed to repair or the engine's own test run

Reviewers leave `"dispositions":[]` unless the supplied review context contains an
explicit owner/head decision that identifies this finding by ID and waives it or
accepts its risk without a code change. A scope preference, general instruction,
or silence is not an owner decision. With an explicit owner/head decision,
record one entry for that finding using `id`, `disposition: "owner-waived"`, and a one-line reason
beginning `Owner/head decision: ` that quotes the decision and names its source. Keep the finding in `findings` with
`status: "resolved"`; an owner-waived disposition is accepted only for that resolved
finding. Without an explicit owner decision, keep the finding open; a candidate
P0/P1 finding requires `NOT_READY`.

The repair author adds exactly one entry per prior finding ID: `id`, `disposition`
(`fixed`, `disproved`, `intentional`, or `out-of-scope`), and `reason` (one non-empty
line). Example:
`{"id":"F1","disposition":"fixed","reason":"The query now binds the authenticated tenant before returning records."}`.
Reviewer owner-waived entries are separate from repair-author dispositions. IDs
must be unique within each array.

`decision_log_flags` entries have exactly `entry` (the quoted decision-log line) and
`reason`, both non-empty single-line strings. Omit or use `[]` when none needs attention.

## Targeted re-review

With author dispositions: verify each `fixed` finding in the repair diff, accept evidence that
closes `disproved` or `intentional`, and do not re-argue a supported disposition. An
`out-of-scope` label alone does not waive a reachable candidate P0/P1 defect. Re-review in full only when the repair adds a schema,
migration, permission boundary, new package or write path, materially expands the diff, or reveals an independent blocker.
