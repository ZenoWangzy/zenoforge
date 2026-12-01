# GitHub stage label model

Run `bash engine/formal/github-stage-labels/verify.test.sh`. CI installs the pinned TLC release when it is not already available.

The model takes its stage labels and transition edges from `ALL_STATE_LABELS` and `ISSUE_TRANSITION_TABLE` in `engine/lib.sh`, plus the `on-hold` and `tracker` labels. `replay.test.sh` checks that table against the model, confirms that the issue loop and unit loop share `issue_transition`, verifies that the per-issue lock is taken before the state read, and replays a stale unit-loop target after an issue-loop write. The shared writer refuses the stale target and leaves the newer stage in place.

`serialized.cfg` checks the shared-writer case: there is at most one stage label, every label state has a non-self exit in the transition table, and no write uses a stale read. `stale-read.cfg` disables the shared lock and must find a stale-write counterexample. It is a control configuration, not the current implementation.

`deployed-close.cfg` enables the current production-close action. A deployed close keeps the issue's closed outcome in the issue state and local lifecycle record, and writes only `released` as its shared stage label. The configuration therefore passes the one-stage-label property.

The race model allows one candidate transition per loop, enough to check two concurrent writers and finite for TLC. It checks the declared transition graph, not reason-specific guards or whether every exit is available in a particular runtime environment. It assumes a single shared state directory, a writer lock held from its read through its GitHub write, and atomic label replacement. It excludes repeated transition histories, external and human label edits, GitHub read/write failures, retry behavior, non-stage metadata labels, and issue closure state. It does not prove that a real issue eventually exits every state.
