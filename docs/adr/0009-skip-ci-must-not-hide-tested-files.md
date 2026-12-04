# Skip-CI commits must not hide tested files
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Direct-main admission refuses a `[skip ci]` commit when a changed full repo path appears in a test file at that commit, except for narrowly scoped engine pins, commits containing only direct-main config JSON files, and the narrowly scoped lesson-reconciliation subjects; the refusal names the matching files and directs the change through a PR or a CI-running commit.
> **Do not:** use `[skip ci]` for a test-referenced change outside the named exceptions
> **Rejected:** basename-only matching, which confuses files in different directories
> **Terms:** skip-CI commit, test reference, direct-main admission

Skipping CI can leave a change unverified even when a test reads the changed file. Direct-main admission checks the commit's tree for full repo paths in `*.test.*` files and files under `tests/` before admitting its `[skip ci]` subject. An engine pin is exempt only when it changes `.zenoforge/build.json` and optionally `.zenoforge/build/intended-changes.tsv`. Other commits containing only JSON files directly in `.zenoforge/` or `.zenoforge/mac-autopilot/` are also exempt. Other mixed commits remain subject to the reference check.

## Consequences
- A test-referenced file cannot land with `[skip ci]` outside the named exceptions.
- The refusal identifies the changed file and tests that mention it.
- Tests that assemble a path from separate components may not be detected.
- An unrelated documentation change may still use `[skip ci]`.
