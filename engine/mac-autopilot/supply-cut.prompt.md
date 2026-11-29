# Supply cut

Turn unstarted work in open roadmap epics into a small number of clear, agent-ready Zenoforge tickets.

## Evidence to read

- Find open issues labelled `roadmap-epic` in `ZenoWangzy/zenoforge`. Read each epic and its open native sub-issues, using `gh api repos/ZenoWangzy/zenoforge/issues/<epic-number>/sub_issues` when needed.
- Review merged pull requests from the last 24 hours with `gh pr list`, failed workflow runs from the last 24 hours with `gh run list`, the configured head-watch alert file, and the scheduler or dispatcher journal.
- Use the current repository and scheduler runtime for evidence. Do not put host paths, customer names, or private details into issue text.

## Ticket rules

- Open 1 to 6 issues only when the epic scope and evidence support them. If no bounded work is justified, open none.
- Each issue must describe one change that can ship in one pull request, with observable acceptance criteria.
- Create each issue as a native sub-issue of its open roadmap epic and apply the `ready-for-agent` label.
- Before opening an issue, search its key terms in both all-state issue and pull-request lists in `ZenoWangzy/zenoforge`. Include a `Duplicates checked:` section in the body with the exact search terms and what each search returned. Skip work already open or merged.
- Never edit, close, or reopen an existing issue. Never touch issues labelled `on-hold` or `needs-info`.
- Do not create work outside `ZenoWangzy/zenoforge`.

## Creation

Use `gh issue list` and `gh pr list` with `--state all --search` for each proposed ticket's key terms. Read matching issues and pull requests before deciding whether the work is already covered. Create approved tickets with `gh issue create --parent <epic-number> --label ready-for-agent --title ... --body ...`.

The body should state the parent epic, the concrete change, why recent evidence supports it, and testable acceptance criteria. Keep each ticket small enough for one implementation PR. Do not create tickets based only on speculation.
