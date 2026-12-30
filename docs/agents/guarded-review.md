# Register an independent review of a guarded issue

Use the installed controller for an open P2/L4 issue already admitted to `ready-for-agent`. Keep the existing triage, guarded admission, CI, migration checks, holds and merge request. SQL changes remain ineligible. This command records a review. It cannot merge, reassign a ticket, clear a refusal or change triage.

## Before implementation

An approver independent of the author and reviewer verifies the controller's original assignment, authorization and named tests. Save the assignment as a private UTF-8 JSON object under `delivery-evidence/objects/<scope_sha256>` in the controller home. Use the SHA-256 of its exact bytes. Include only these fields.

- `version` is the integer 1. Include `repo`, integer `issue`, `author_sha256` and `approver_sha256`. Hash each actual session identifier as UTF-8 without a trailing newline. Use lowercase hex for all digests.
- Copy `guarded_at`, `brief_md`, `merge_conditions_md`, `expected_packages` and `required_test_paths` from the admitted issue. Copy `advisor_episode_seq` if present. Keep the scope and test lists nonempty.

Land the independently reviewed scope digest plus a newline at `.zenoforge/evidence/guarded-review/<issue>/scope.sha256` on main. Start the change from that main. Every parent of every candidate commit outside main must carry the approved scope. Merging main into a branch that started work before assignment cannot authorize that work.

For an approved [test supplement](manual-triage.md#add-an-inseparable-test-before-implementation), keep the original scope index. The second private scope also includes the exact `manual_triage` record and `advisor_approval` (the commit that added the episode 2 advisor index). Land its digest at `.zenoforge/evidence/guarded-review/<issue>/2/scope.sha256` after fresh guarded admission. Start from this main with a new head and independent reviewer. Review, merge and recovery recheck the same chain.

## After review

The independent reviewer reads the committed diff from the unique merge base. Preserve the unmodified report as a second private object. Include one line each for `- Fixed point: <base>`, `- Head: <head>` and `VERDICT: READY`. Use full commit IDs.

The approver verifies the three independent sessions, the PR author's login, the actual tests, original objects and exact diff. Land a reviewed JSON index at `.zenoforge/evidence/guarded-review/<issue>/<pr>/<head>.json` on main. Include only `version`, `repo`, `issue`, integer `pr`, `base`, `head`, `expires_at` in UTC as `YYYY-MM-DDTHH:MM:SSZ`, `author_sha256`, `reviewer_sha256`, `approver_sha256`, `pr_author_sha256` for the lowercased login, `scope_sha256` and `review_sha256` for the two originals. Never publish the originals or private identifiers.

Once the controller has both Git objects, run `bash engine-live/guarded-review.sh check ISSUE PR HEAD` from the controller home. After an eligible result, repeat with `admit`. An identical retry returns `unchanged`. Resume the original merge request. Removing either approval from main revokes the receipt. Changes to the issue scope, original report, protected files, tested parent or PR head stop the merge. Resolve conflicting evidence through the original owner.

## Merge and recovery

While holding the merge lock, the controller tries to take the issue lock without waiting. It rereads the issue, rechecks the review against the tested parent and keeps both locks through the merge call. A busy issue, a new advisor episode or a hold stops the attempt.

For a merged PR, the controller reads the actual merged head and time from the hosting service. It checks the original evidence against the merge commit's first parent and requires the merge to be reachable from main. A different head, an approval withdrawn before the merge, or a merge outside the interval from admission to expiry prevents recording the result. Expiration after a valid merge does not prevent recovery.
