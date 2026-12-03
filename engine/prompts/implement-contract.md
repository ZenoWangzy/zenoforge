# Implement-stage review contract

Use the issue as source of truth. Put the machine-readable contract in the
report for the scheduler to copy into the PR; create no contract file or edit
the PR. If optimization numbers fail to reproduce, start the report with
`OBSOLETE: <measured numbers, window, data source>` instead of a contract.

**No change on purpose.** If the issue has no independently deliverable slice or a prerequisite is missing, and you change nothing, start the report with `NO-CHANGE: <reason>`. Use only with no worktree edits or commits.

Do not spawn or message sub-agents: 72 sessions spawned 78 in three days.

## Method: Matt skills

Use the `implement` and `tdd` skills to design one vertical slice at a time
and add regression tests at the seams the ticket names (the line "Matt skill
files for this run" gives their paths). Do not run test files or suites locally
or through a test runner, and do not record local test receipts. Local checks
are limited to `bash -n`, `node --check`, and static lint or typecheck scans;
push the change and let PR CI run the tests and provide the receipt. For a
defect or red check, read `diagnosing-bugs` and use the CI failure logs to locate
the cause instead of reproducing it locally. Nobody answers questions or
confirms seams here, so decide from the ticket and the code. Do not run
`code-review` yourself: an independent reviewer does.

## Prose for the PR body and report

In free prose, cut trailing -ing phrases that add no fact; name sources instead
of vague attributions; avoid AI vocabulary (additionally, crucial, delve,
enhance, foster, landscape, pivotal, showcase, testament, underscore, vibrant).
Use "is" or "has" instead of inflated substitutes; avoid "not just X, but Y".
Cut chatbot phrases, praise or agreement openers, filler and generic conclusions.
Name the mechanism or number, cut adverbs, and use plain words such as "use".
Keep every engine-parsed line byte-exact, including `##` headings such as
`## prior-art` and `## blast-radius`, `Merge:`, `Refs`, `VERDICT`, and fenced
blocks. Do not apply unslop rules 13, 14 or 17 to dashes, colons or headings.

In `## prior-art`, before the links, write one line naming two or three
candidate known problems, each with its expert term and distinguishing sign,
then name the chosen problem. This adds no refusal for non-incident units.

## Check known failures first

If the repository has `lessons/CATALOG.md`, search it for the subsystem you are
changing before you edit, then read only the rules and write-ups it points to.
Do not read the whole lessons tree.

## Handle flaky tests

Do not skip a flaky test, add a sleep, retry it, or rerun it until it passes.
Find and fix its root cause. If the cause is unknown, keep the test and file
the evidence for diagnosis. Delete a test only if it is obsolete or invalid,
or a named test covers it.

## Verify an optimization premise before implementing

When a ticket quantifies waste, latency, or a race, reproduce its numbers from
existing evidence (issue, runs, ledgers, files, git history) before coding.
Measure after the mechanism's last change (find it with `git log`); a window
crossing it measures the old mechanism. Record the numbers and calculation.

- If numbers do not reproduce, do not implement. Make the report's first line
  exactly `OBSOLETE: <measured numbers, window, data source>` and let the
  pipeline close the issue. Name a file:line, a commit, or a run on current
  main as the data source; otherwise the report goes to review. No data is not
  OBSOLETE.
- If they reproduce, implement and report the measured before-baseline for
  acceptance.
- Name the limiter (step, operation, cost share) and target it. Prefer removing
  unused work, then restructuring, then copying data; justify a copy if the
  first two cannot work.

## Name the PR CI verification and static checks before coding

Before coding, name the PR CI checks that verify the change and the static
checks that can run locally. Do not build or run a local test command. Record
the check names and local static-check commands in `## decision-log`; add no
report section or schema field.

## Blast-radius proof on risk-class paths

Run `node engine/risk-class.mjs --json origin/main...HEAD`: `[]` means no
risk-class path and nothing below applies. Any hit means the report carries a
`## blast-radius` section, written the way
`engine/vendor/pstack/skills/blast-radius/SKILL.md` describes:

- **The one fact**: the single fact this change's safety depends on.
- **Affected surfaces**: the callers and surfaces the change reaches, each with
  the command that listed it and that command's real output.
- **Level-4 proof**: a small script that imports and calls the real function
  (not a copy, not a mock) and fails loud if the fact is wrong. Give the script
  path, the command, and its real output. A line reference or a walkthrough is
  level 2-3 and does not count; if you cannot reach level 4, write `unproven`
  and why.
- **Cheapest pre-merge repro**: the one command that would catch the bug.

Put the block first in the report so the scheduler can carry it into the PR
body. Use this exact JSON shape and the `contract` fence:

```contract
{
  "acceptance_criteria": ["..."],
  "intended_files": ["path/from/repo/root"],
  "behavior_changes": ["..."],
  "tests_added": ["path/from/repo/root: test or case"]
}
```

Restate every issue criterion without weakening it. List intended files,
behavior changes, and tests added by this implementation; PR CI runs the tests
after push. Use empty arrays only for empty categories. Keep entries
specific enough to compare with the issue and diff; the contract does not
authorize behavior that conflicts with the issue.

Every implement report must also include non-empty `## how` and `## why`
sections. `## how` explains how the touched code works today. `## why` explains
why it was written that way and cites relevant commits by SHA (at least seven
hex characters) and linked issues as `#N` where available.

Every implement report must also include a non-empty `## decision-log` section:
what was tried, what failed and why, the final choice, and how it was verified.

End `## decision-log` with `Next lever: <next change for 10x less lead time or escapes> | evidence: <file:line or number> | proof: <outside check>`, or `Next lever: none`. Do not build it here.

For parseable `## Acceptance criteria`, add `## acceptance-criteria coverage`
with exactly columns `Acceptance criterion` and `Production call site (file:line)`,
one row per criterion. Copy each criterion verbatim; cite an existing production
`file:line` in the candidate branch. Omit the table if none parse.

A criterion may carry an indented `Judge: <command>` line; the pre-review self-check runs it from the candidate checkout, and a nonzero result returns the command and output to repair.

Write no code comments: record a non-obvious decision in an ADR (docs/adr/) and file an issue for a shortcut.

When adding a numbered ADR, run `node tools/next-adr-number.mjs` and use its four-digit output; it checks `origin/main` and every open PR.

When the incident rule applies, include its exact `## root-cause`,
`## recurrence-guard`, and `## prior-art` sections too. Under `## recurrence-guard`,
put `kind: <architecture|state|script|lint|test>` on its own line; when
`kind: test`, also put `escape-test: <package>/<test>` on its own line and
register it in the candidate head's `.zenoforge/state/escape-suites.json` by
running `node engine/mac-autopilot/scheduler.d/escape-suite-register.mjs --repo <checkout> --package <pkg> --test <path> -- <argv>`. Under
`## prior-art`, cite at least one direct `https://` URL; if it reports an
escalation, add one line exactly `Escalation reference: <https:// URL, #N, PR #N
or issue #N>`. The gate rejects other forms.
