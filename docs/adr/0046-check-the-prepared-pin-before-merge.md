# Check the engine artifact before merge
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Before an engine change is merged or pinned, prepare an immutable release artifact from its selected full SHA and run the artifact's build, check and engine-owned preflight. The artifact contains the engine tree and bundled engine skills; its preflight reads only the artifact and its `pin-gates.tsv` policy. Product integration checks stay in product factory CI.
> **Do not:** mount or read a target checkout, target build config, overrides, product pack or intended-change list during artifact build, check or preflight; allow a target-specific gate to decide whether an engine version exists or is live; publish a pin using dry-run provenance; or substitute a fixed file-set fixture for the prepared commit.
> **Rejected:** Reusing product publish-preflight gates for an engine artifact, because those gates inspect product inputs and each product factory owns its integration checks.
> **Consequences:** The artifact records and verifies its selected SHA and refuses unsupported target-specific gates with that SHA and the reason. A candidate behind engine main, or a main ref that moves during checking, must be checked again; the lane requests an update to a stale PR branch. Preparing and checking the artifact adds work only for affected PRs.
> **Terms:** engine pin, engine release artifact, engine-owned gate, merge lane, full SHA

The artifact copies `engine/` and `.agents/skills/` from the selected commit. Its `BUILD-INFO` binds the full SHA to both included trees. Build, check and preflight commands run from that artifact, and the preflight runner accepts only engine-owned gates implemented in the runner.

The merge call pins the PR head but cannot atomically pin the engine main ref. A main ref can still move between the final artifact check and the merge.

See [issue #2037](https://github.com/ZenoWangzy/zenoforge/issues/2037) and [ADR-0009](0009-skip-ci-must-not-hide-tested-files.md).
