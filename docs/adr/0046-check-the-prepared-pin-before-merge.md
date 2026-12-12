# Check the engine artifact before merge
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Before an engine change is merged or pinned, prepare an immutable release artifact from its selected full SHA and run the artifact's build, check and engine-owned preflight. The artifact contains the engine tree and bundled engine skills; its preflight reads only the artifact and its `pin-gates.tsv` policy. Every engine PR also runs separate merge-admission checks against live target configuration, live-to-candidate dropped-file references, and configured override three-way merges. Product integration checks stay in product factory CI.
> **Do not:** mount or read a target checkout, target build config, overrides, product pack or intended-change list during the artifact's build, check or engine-owned preflight; allow a target-specific gate to decide whether an engine version exists or is live; publish a pin using dry-run provenance; or substitute a fixed file-set fixture for the prepared commit.
> **Rejected:** Reusing the product publish-preflight gate set for an engine artifact, because most gates inspect product inputs and each product factory owns its integration checks. The merge gate uses only the dropped-file checker against engine artifact trees.
> **Consequences:** The artifact records and verifies its selected SHA and refuses unsupported target-specific gates with that SHA and the reason. The separate merge-admission checks may read live target state but do not change the artifact preflight's target-independent input boundary. A candidate behind engine main, or a main ref that moves during checking, must be checked again; the lane requests an update to a stale PR branch. Every engine PR pays for the artifact and compatibility checks, including a PR with no pin-sensitive paths.
> **Terms:** engine pin, engine release artifact, engine-owned gate, merge lane, full SHA

The artifact copies `engine/` and `.agents/skills/` from the selected commit. Its `BUILD-INFO` binds the full SHA to both included trees. Build, check and preflight commands run from that artifact, and the preflight runner accepts only engine-owned gates implemented in the runner.

The merge call pins the PR head but cannot atomically pin the engine main ref. A main ref can still move between the final artifact check and the merge.

See [issue #2037](https://github.com/ZenoWangzy/zenoforge/issues/2037) and [ADR-0009](0009-skip-ci-must-not-hide-tested-files.md).
