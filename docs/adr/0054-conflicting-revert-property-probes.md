# Conflicting historical reverts use property probes
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** When one of #2096's six known revert commits conflicts on replay, select its owning property test and run that test against the relevant source file from the revert's first parent in an isolated fixture. Keep `does not apply` for unrelated conflicts, and report `caught` only when the property test goes red.
> **Do not:** Resolve an old conflict by replacing current files wholesale with historical versions or treat a merge conflict as evidence that a test catches the regression.
> **Rejected:** Stop on every conflict, because the six original source changes no longer apply cleanly after later fixes and cannot be judged by the current suite.
> **Consequences:** The replay starts from the worker's committed head so its test map and property tests are available. Normal property-test runs still exercise current source; only a targeted replay reads the source at the revert's first parent.
> **Terms:** revert replay, property test, focused test, escape suite
