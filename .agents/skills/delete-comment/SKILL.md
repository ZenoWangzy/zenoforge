---
name: delete-comment
description: Remove code comments from a part of the codebase following Matt Pocock's comment prompt. Use when asked to delete comments, run /delete-comment, or sweep a directory for comments.
---

# Delete comments

Comments rot. Agents read them as spec, copy the hacks they excuse, and trust stale ones. This repository keeps no comments in code: the code says what, issues hold the work that is still owed, and ADRs hold the decisions code cannot show. Source: https://x.com/mattpocockuk/status/2123798388227403983.

## Scope

The task names a directory or file list. Read every comment in it. A comment is what `tools/comment-ratchet.mjs` counts. Shebangs, tool directives (`shellcheck`, `eslint-disable`, `@ts-expect-error`, `/// <reference`), text inside strings, and shell heredoc bodies are outside the shell comment ratchet; a heredoc body stays data even when it contains source code or comments for another interpreter: leave it alone.

## Classify each comment

- **Tautology**: repeats what the code already shows. Delete it.
- **Stale**: names code, behaviour or facts that are no longer true. Delete it.
- **Excuse**: explains away a hacky or limited implementation (`shortcut:` marks are Excuses). Delete it, and record the hack it covers for an issue.
- **Decision Record**: an important, non-obvious decision, such as why a workaround exists or why the obvious approach is wrong. Delete it from the code. Record it as an ADR candidate only when it passes all three tests in "Offer ADRs sparingly" (`.agents/skills/domain-modeling/SKILL.md`): hard to reverse, surprising without context, the result of a real trade-off. Otherwise record its reason under `## why`.

When you cannot tell Stale from Decision Record, check `git log -S '<comment text>'` for the commit that added it, and read that commit's PR.

## Change only comments

Change nothing but comments. Keep the code byte-identical apart from removed comment lines and trailing comment text. Then prove it:

    node tools/comment-ratchet.mjs --proof origin/main

The proof must print `comment-only: ok`. A proof failure means you changed code: undo that change. Then tighten the baseline:

    node tools/comment-ratchet.mjs --tighten

## Report in the PR body

Add these three sections. Do not write ADR files or open issues yourself: one consolidation pass does both, so that parallel sweeps do not collide on ADR numbers or file duplicate issues. The consolidation pass writes an ADR only for a candidate that passes all three tests.

    ## excuses
    - <path>: <the hack, in one line> (was: "<the comment text>")

    ## adr-candidates
    - <path>: <the decision, in one sentence>. Why: <the reason the comment gave>. Terms: <domain words a search would use>

    ## why
    - <path>: <the reason the comment gave, in one line>

Write `none` under a heading that has no entries. Group several comments about one decision into one candidate.

## Writing new code

Write no comments. Record a decision in an ADR under `docs/adr/` only when it passes the three tests above; otherwise put the reason under `Why:` in the PR body. File an issue for any shortcut. The comment ratchet fails a change that adds comments.
