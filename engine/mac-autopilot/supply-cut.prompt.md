# Supply cut

Turn unstarted work in open roadmap epics into a small number of clear, agent-ready Zenoforge tickets.

## Evidence to read

- This job is scoped to the current Zenoforge checkout. Resolve its repository once with `gh repo view --json nameWithOwner --jq .nameWithOwner`, save that value as `repo`, and use only it for every read and write. Stop without writing if the current checkout does not resolve to a GitHub repository.
- List open `roadmap-epic` issues with `gh issue list --state open --label roadmap-epic --limit 25`. Select at most 6 epics that match evidence from the last 24 hours, then read their open native sub-issues with `gh api "repos/$repo/issues/<epic-number>/sub_issues?per_page=100"`.
- Review up to 100 merged pull requests from the last 24 hours with `gh pr list --state merged --search "merged:>=<UTC-date-24-hours-ago>" --limit 100`, and up to 100 failed workflow runs with `gh run list --status failure --limit 100`, filtering both to the exact rolling 24-hour window. Read only entries from that window in the configured head-watch alert file and scheduler or dispatcher journal; do not scan their full history.
- Use the current repository and scheduler runtime for evidence. Do not put host paths, customer names, or private details into issue text.

## Ticket rules

- Open 1 to 6 issues only when the epic scope and evidence support them. If no bounded work is justified, open none.
- Each issue must describe one change that can ship in one pull request, with observable acceptance criteria.
- Create each issue as a native sub-issue of its open roadmap epic and apply the `ready-for-agent` label.
- Before opening an issue, search its key terms in both all-state issue and pull-request lists in the current repository, with each result limit capped at 100. Include a `Duplicates checked:` section in the body with the exact search terms and what each search returned. Skip work already open or merged.
- Never edit, close, or reopen an existing issue. Never touch issues labelled `on-hold` or `needs-info`.
- Do not create work outside the current Zenoforge checkout.

## Creation

Use `gh issue list` and `gh pr list` with `--state all --search` for each proposed ticket's key terms. Read matching issues and pull requests before deciding whether the work is already covered. Create approved tickets in the current repository with `gh issue create --parent <epic-number> --label ready-for-agent --title ... --body ...`.

The body should state the parent epic, the concrete change, why recent evidence supports it, and testable acceptance criteria. Keep each ticket small enough for one implementation PR. Do not create tickets based only on speculation.
