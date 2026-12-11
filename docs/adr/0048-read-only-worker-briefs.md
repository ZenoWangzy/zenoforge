# Read-only worker briefs
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Enforce read-only worker briefs at the operating-system boundary for both backends, using a private runtime directory and a separately authorized report file.
> **Do not:** dispatch a read-only brief with write access when the required controls are unavailable, or place its writable runtime and report in a Git repository.
> **Rejected:** Trust a brief, a backend's plan mode, or a workspace-only restriction to protect other worktrees.
> **Consequences:** Read-only briefs run on the local worker host and require Linux Landlock ABI 3 and libseccomp. Backend state is temporary; a `Report:` line names a writable report file outside Git repositories.
> **Terms:** worker, brief, read-only, report

The worker checks the same session-brief contract before choosing either backend. Linux Landlock denies filesystem changes outside the private runtime and authorized output files; seccomp also denies metadata operations that Landlock does not cover. Codex runs without its nested sandbox because the operating-system boundary enforces filesystem access; its private helper home stays outside the runtime `TMPDIR`. ZCode remains in plan mode.

See [issue #2052](https://github.com/ZenoWangzy/zenoforge/issues/2052).
