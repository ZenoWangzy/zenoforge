# Main-red reports teammate commits instead of reverting them
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** When CI attributes a main-red culprit to the repository owner or an author in `teammate_pr_authors`, leave the commit on main and open or update one issue assigned to its author, marked `session-owned`, and containing the commit, failed workflow run, and failure message. Log `MAIN-RED-TEAMMATE`; keep the automatic revert path for factory-authored culprits. This supersedes ADR-0004 only for attributed main-red commits.
> **Do not:** Automatically revert a teammate-authored main-red culprit or route the issue back into factory dispatch.
> **Rejected:** Reverting with notice still changes work the factory does not own; using `ready-for-agent` would send the teammate's fix back through factory dispatch.
> **Consequences:** Main remains red until the teammate fixes the culprit. Author or policy lookup failures leave the decision undecided for retry. This narrow report path does not add a `ready-for-human` or `needs-info` stage.
> **Terms:** main-red culprit, teammate author, factory author, `session-owned`

See [issue #2451](https://github.com/ZenoWangzy/zenoforge/issues/2451#prior-art).
