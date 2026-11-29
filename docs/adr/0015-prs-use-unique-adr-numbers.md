# PRs reserve unique ADR numbers
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Each PR-added ADR number must be absent from `origin/main` and every earlier-numbered open PR; when two open PRs add the same number, the smaller PR number keeps it.
> **Do not:** reserve numbers through shared mutable counters or reject edits to an existing ADR.
> **Rejected:** choose a number only when a PR merges, because concurrent PRs can both pass review with the same number.
> **Terms:** ADR number, open PR, `origin/main`

Parallel PRs can choose the same next ADR number before either one merges. The PR check compares additions with `origin/main` and earlier-numbered open PRs, so the first PR keeps its number and later PRs receive a clear collision to fix. Existing ADR edits do not reserve a new number.
