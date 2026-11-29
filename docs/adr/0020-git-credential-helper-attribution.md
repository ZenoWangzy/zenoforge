# Attribute Git credential calls through the parent Git subcommand
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** When gh measurement is enabled, a Git PATH shim passes the validated Git subcommand to child processes, and the gh measurement row appends that value as its final TSV field.
> **Do not:** Infer the parent Git command from the credential helper arguments or add remote URLs and other Git arguments to the measurement row.
> **Rejected:** Change the credential helper command to carry the parent Git command, because Git invokes helpers with its own protocol arguments and does not provide the calling Git subcommand there.
> **Consequences:** GitHub credential helper rows can be grouped by the Git command that started them; older TSV columns retain their positions, and calls without a wrapped Git parent have an empty final field.
> **Terms:** credential helper, Git subcommand, gh measurement row
