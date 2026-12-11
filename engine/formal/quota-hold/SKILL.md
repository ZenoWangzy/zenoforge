---
name: verify-quota-hold
description: Check a change to the Codex provider quota hold, the Codex budget ledger or the owner-session spend record against the TLA+ model and the real-code replay. Use when a diff touches the covered files listed below.
---

# Verify the quota hold

Property: no Codex call is dispatched or started while the quota hold is in force, every hold has an exit, and a run's spend is recorded at most once. Background, install, results and open findings: `README.md` in this directory.

## Covered files

- `engine/lib.d/codex-budget.sh` (`codex_budget_reserve`, `codex_budget_adopt`, `provider_quota_*`, `note_provider_quota_exhausted`, `note_codex_provider_outage`, `codex_provider_recovery_probe_if_due`)
- `engine/lib.d/spend-budget.sh` (`record_premium_spend`)
- `engine/lib.d/quota-scope.sh` and `engine/quota-marker-scope.json` (`quota_marker_blocks`)
- `engine/dispatch-codex.sh` (`dispatch_owner_session`, `dispatch_owner_session_exit`, `dispatch_owner_session_signal`)
- `engine/night/dispatch.sh` (the hand dispatch lease and adopt)

Sync commit: 54b1cf8bea844d0ccce95d38233e18565b1ad6f3 (replay and model matched the covered code there). `git diff 54b1cf8bea84 -- <covered files>` shows what changed since.

## Steps

1. If the diff touches no covered file, stop: not affected.
2. Run `engine/formal/quota-hold/verify.test.sh` for the CI-safe real-code replay, then `engine/formal/quota-hold/verify-model.sh` for TLC plus replay (needs a local TLC, see the README; CI runs `verify-model.test.sh` on the pinned jar).
3. Exit 0: results equal the recorded expectations, including the open findings F1 (#3476, `hand-adopt-under-hold: ADOPTED`), F2 (#3477, `spend-signal-in-record: ROWS=2`) and F3 (#3486, `owner-recheck-under-latch: ALLOWED`). If the diff changed what the model describes (a new read of the hold, a new start path, a new spend record) but results still match, update `QuotaHold.tla` and `replay.test.sh` first, then run again.
4. Exit 1: read the printed line.
   - A TLC line other than the expected one, or a replay line where HELD became GRANTED, REFUSED became ADOPTED or ROWS=1 became ROWS=2: the code now breaks the property. That is a bug: report it with the replay output as the reproduction. Do not edit the expectations to make it pass.
   - A finding flipped (ADOPTED to REFUSED, ROWS=2 to ROWS=1): the code was fixed. Confirm with `VERIFY_TRACE=1` and the replay, then update `expected-replay.sh`, `EXPECTED_TLC` in `verify-model.sh`, the `verify-model.test.sh` greps and the README tables in the same change.
   - Replay prints `replay setup failed` or the spend block is empty: an extracted function moved or was renamed; fix the replay.
5. Report one of: in sync (no relevant change, checks pass), updated (model/replay changed with the code, checks pass), bug (code violates the property), blocked (TLC missing or model cannot be synced).
6. Move the sync commit above to the commit you verified only after step 3 or 4 confirms the model describes that code.

Read each TLC counterexample with the vendored `statechart` skill (`pstack_skill_md statechart` in `engine/matt-skills.sh`); copy none of its commands here.

## Break check

Copy `engine/` to a scratch directory, make `codex_budget_reserve` skip the hold read (replace `|| { [[ "$station" != owner_session ]] && provider_quota_exhausted codex; }; then` at `codex-budget.sh:194` with `|| false; then`), then run `FORMAL_AGENT_DIR=<scratch>/engine verify.test.sh`. It must exit 1 with `reserve-under-hold: GRANTED`. Nothing is edited in the repo.
