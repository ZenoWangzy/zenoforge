# Register an independent review of a guarded issue

Use the installed controller for an open P2/L4 issue already admitted to `ready-for-agent`. Keep the existing triage, guarded admission, CI, migration checks, holds and merge request. SQL changes remain ineligible. This command records a review. It cannot merge, reassign a ticket, clear a refusal or change triage.

## Before implementation

An approver independent of the author and reviewer verifies the controller's original assignment, authorization and named tests. Save the assignment as a private UTF-8 JSON object under `delivery-evidence/objects/<scope_sha256>` in the controller home. Use the SHA-256 of its exact bytes. Include only these fields.

- `version` is the integer 1. Include `repo`, integer `issue`, `author_sha256` and `approver_sha256`. Hash each actual session identifier as UTF-8 without a trailing newline. Use lowercase hex for all digests.
- Copy `guarded_at`, `brief_md`, `merge_conditions_md`, `expected_packages` and `required_test_paths` from the admitted issue. Copy `advisor_episode_seq` if present. Keep the scope and test lists nonempty.

Land the independently reviewed scope digest plus a newline at `.zenoforge/evidence/guarded-review/<issue>/scope.sha256` on main. Start the change from that main. A later assignment cannot authorize earlier work.

## After review

The independent reviewer reads the committed diff from the unique merge base. Preserve the unmodified report as a second private object. Include one line each for `- Fixed point: <base>`, `- Head: <head>` and `VERDICT: READY`. Use full commit IDs.

The approver verifies the three independent sessions, the PR author's login, the actual tests, original objects and exact diff. Land a reviewed JSON index at `.zenoforge/evidence/guarded-review/<issue>/<pr>/<head>.json` on main. Include only `version`, `repo`, `issue`, integer `pr`, `base`, `head`, `expires_at` in UTC as `YYYY-MM-DDTHH:MM:SSZ`, `author_sha256`, `reviewer_sha256`, `approver_sha256`, `pr_author_sha256` for the lowercased login, `scope_sha256` and `review_sha256` for the two originals. Never publish the originals or private identifiers.

Once the controller has both Git objects, run `bash engine-live/guarded-review.sh check ISSUE PR HEAD` from the controller home. After an eligible result, repeat with `admit`. An identical retry returns `unchanged`. Resume the original merge request. Removing either approval from main revokes the receipt. Changes to the issue scope, original report, protected files, tested parent or PR head stop the merge. Resolve conflicting evidence through the original owner.
