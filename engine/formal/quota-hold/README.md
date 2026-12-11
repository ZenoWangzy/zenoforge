# Quota-hold formal model (#3470)

Property: no Codex call is dispatched or started while the provider quota hold is in force, every hold has an exit, and a run's spend is recorded at most once.
Harm: wasted calls that are refused again, a hold that nothing ends, and a daily Codex budget that counts one run twice.

CI runs `engine/formal/quota-hold/verify-model.test.sh`: TLC on the pinned tla2tools v1.7.4 jar (the `engine/formal/unit-lifecycle/verify-model.test.sh` pattern, jar cached and checked by sha256) plus the real-code replay. `bash engine/formal/quota-hold/verify.test.sh` runs the replay alone and needs no TLC. `bash engine/formal/quota-hold/verify-model.sh` is the same TLC and replay run with a local TLC (about two minutes): exit 0 means every result matches, 1 means a result changed, 2 means TLC is not installed. `VERIFY_TRACE=1` prints each counterexample's action list. Read counterexamples with the vendored `statechart` skill (`pstack_skill_md statechart`). How to use the result: `SKILL.md`.

TLC install (user-local, no sudo): see the install block in `engine/formal/dispatch-claim/README.md`. `TLA_HOME` overrides the path. Local runs used tla2tools v1.8.0; CI and the one-off check with `CI=true` use v1.7.4. Both gave the same results.

## Model to code

Time is a count of ticks; a hold is `Backoff` ticks. One provider (codex), two runs.

| Model | Real code |
|---|---|
| `Held` | `provider_quota_exhausted codex` (`engine/lib.d/codex-budget.sh:351`: marker still in the future) or a probe-required file that no probe has cleared (`codex_quota_exhausted`, `codex-budget.sh:600`) |
| `Refuse` | `note_provider_quota_exhausted` (`codex-budget.sh:558`): marker = now + backoff, `.alerted` written. Replay `refuse-writes-hold` |
| `CircuitOpen` | `note_codex_provider_outage` on the third distinct issue (`codex-budget.sh:613`, latch at `:663`). Replay `circuit-latch-due` |
| `ProbeOK`, `ProbeFail` | `codex_provider_recovery_probe_if_due` (`codex-budget.sh:678`): success clears marker, alert and latch (`:757`); failure rewrites both for one backoff (`:770-775`). Not replayed: it runs the Codex binary |
| `Recovered` | `provider_quota_recovered` (`codex-budget.sh:534`), called after a real call succeeds (`engine/run-triage.sh:410`, `engine/run-recut.sh:400`). Replay `recovered-clears-hold` |
| `Reserve` | `codex_budget_reserve` (`codex-budget.sh:165`): hold read under `codex-budget.lock` at `:186-199`, lease written at `:213-230`. Replays `reserve-under-hold`, `reserve-after-expiry` |
| `Start` | `codex_budget_adopt` (`codex-budget.sh:235`) then the Codex call. Owner session: hold read again at `engine/dispatch-codex.sh:318` (replay `owner-recheck-under-hold`). The read is `quota_marker_blocks`, which sees the marker and not the probe-required file (replay `owner-recheck-under-latch`, F3). Hand dispatch: lease at `engine/night/dispatch.sh:95`, adopt at `:338`, no read between (replay `hand-adopt-under-hold`) |
| `Step1`, `Step2` | the spend row (`record_premium_spend`, `engine/lib.d/spend-budget.sh:183`, called at `dispatch-codex.sh:359`) and the flag (`OWNER_SESSION_BUDGET_RECORDED=1`, `dispatch-codex.sh:362`): two commands |
| `ExitTrap` | `dispatch_owner_session_exit` (`dispatch-codex.sh:177`, flag read at `:183`), reached by the EXIT trap and by the TERM, INT, HUP and QUIT traps (`:281-285`). Replays `spend-without-signal`, `spend-signal-in-record` |
| `NoDispatchDuringHold` | a lease is never granted while `Held` |
| `NoStartDuringHold` | a Codex call never starts while `Held` |
| `HoldHasExit` | while `Held`, either the marker's own time or a latch with a finite due is pending (automatic exit); the manual exits are removing the marker files or running `engine/probe-codex-sandbox.sh` |
| `SpendAtMostOnce` | at most one spend row per run |

## Configs and results

Distinct states are TLC's count at the end of the run. A failing config stops at the first violation, so its count is small and not a state-space size.

| Config | World | TLC | Real code |
|---|---|---|---|
| `fixed` | both start paths read the hold, flag set before the row, trap reads the flag, latch has a due | passes, 8,876 distinct states, all four invariants | implemented (F1, F2, F3) |
| `adopt-latch-gap` | code before the #3486 fix, broken on purpose: owner session: the start read ignores the probe-required file | violated: NoStartDuringHold, 244 states: Reserve, CircuitOpen, Tick, Tick, Start | F3 (#3486): replays `reserve-under-latch: HELD`, `owner-recheck-under-latch: HELD` (was ALLOWED) |
| `adopt-gap` | code before the #3476 fix, broken on purpose: hand dispatch: adopt and start without a second read | violated: NoStartDuringHold, 44 states: Reserve, Refuse, Start | F1 (#3476): replay `hand-adopt-under-hold: REFUSED` (was ADOPTED) |
| `spend-window` | code before the #3477 fix, broken on purpose: owner session: row, then flag | violated: SpendAtMostOnce, 118 states: Reserve, Start, Step1, ExitTrap | F2 (#3477): replay `spend-signal-in-record: ROWS=1` (was ROWS=2) |
| `no-reserve-check` | broken on purpose: reserve grants without reading the hold | violated: NoDispatchDuringHold, 14 states | replay `reserve-under-hold: HELD` (the real code reads the hold) |
| `no-trap-flag` | broken on purpose: the EXIT trap appends without reading the flag | violated: SpendAtMostOnce, 260 states | replay `spend-without-signal: ROWS=1` (the real trap reads the flag) |
| `latch-no-due` | broken on purpose: the probe-required file has no due | violated: HoldHasExit, 39 states | replay `circuit-latch-due: FINITE` (the real latch has a due) |

`replay.test.sh` runs the real `codex_budget_reserve`, `codex_budget_adopt`, `provider_quota_write_until`, `note_provider_quota_exhausted`, `provider_quota_recovered`, `note_codex_provider_outage`, `quota_marker_blocks` and `record_premium_spend`, and the real text of `dispatch_owner_session_exit`, `dispatch_owner_session_signal` and the spend block of `dispatch_owner_session`, extracted from `dispatch-codex.sh`. Stubbed: the Codex binary (never run), `codex_session_failure` (env-fault bookkeeping), `owner-stop-request.sh` (systemd stop) and the supervisor inbox. Hold times are real epochs written through `provider_quota_write_until`, no sleeps; the replay reads `date +%s` as the code does.

## Findings (fixed: F1 #3476, F2 #3477, F3 #3486)

F1 (#3476). Hand dispatch takes a provisional lease with the hold read at reserve time (`night/dispatch.sh:95`), then the child adopts it and runs Codex (`:338`) without reading the hold again. A refusal between the two lets the call start under the hold. The owner session reads the hold again after its adopt (`dispatch-codex.sh:318`); the hand path does not. Severity low: one wasted call and one more refusal per hand dispatch admitted just before a hold.

F2 (#3477). The spend row is appended at `dispatch-codex.sh:359` and the flag is set at `:362`. A TERM, INT or HUP between them runs the signal trap, then the EXIT trap, which appends a second row because the flag is still 0. The replay delivers the TERM at the `spend_log_retention` step inside `record_premium_spend` (a wrapper that signals its own shell; the flag is not set by hand). The window is the length of the retention step; one run's tokens count twice in the daily budget. Severity low. The `fixed` config sets the flag before the row; that trades a double count for a possible miss (a TERM after the flag and before the row skips the row, so the run is counted zero times). `SpendAtMostOnce` does not see this and the model has no at-least-once invariant. Choose the F2 fix with that in mind: the row and the flag in one step, or a row keyed by run id.

Fixed: the replay lines in `expected-replay.sh` now read REFUSED (F1), ROWS=1 (F2) and HELD (F3). `adopt-gap`, `adopt-latch-gap` and `spend-window` stay as broken-on-purpose configs (the code before each fix) and still violate their invariant; `fixed` is the design the code now follows. F1 and F3 read the hold through `codex_start_held` (`codex-budget.sh`), F2 sets the flag before the row (a signal before the append finishes can lose a row instead of doubling it).

F3 (#3486). The owner session adopts an earlier lease and re-reads the hold with `quota_marker_blocks` (`dispatch-codex.sh:318`). After an outage circuit opens, the marker lasts one backoff but the probe-required file stays until a probe passes, and `codex_budget_reserve` refuses on it (`codex-budget.sh:186-189`). Between the marker's expiry and the probe, a leased owner session starts Codex and a fresh reserve would not be granted. Severity low.

## Scope

Verified: one provider (codex), the hold marker with its alert file and the probe-required file, two runs, lease grant, start, spend record and exit trap, bounded clock. Hold exits are checked as an automatic exit pending (marker time, or a latch with a finite due). `HoldHasExit` can only fail through the latch due: the marker side holds by construction, because a marker is a tick count that time passes. The manual exits are not modelled. `Tick` is the clock; it stops at `MaxT`.

Not verified, so a pass says nothing about it:
- the token arithmetic of the budget (`CODEX_DAILY_TOKEN_BUDGET`, work limit, reserved totals);
- the race inside `codex_budget_reserve`: the hold is read under `codex-budget.lock` but written under `provider-quota-codex.lock`, so a refusal can land between the read and the lease; the model treats the grant as one step;
- the refusal-stated reset time: `parse_quota_reset_epoch` (`codex-budget.sh:333`) trusts any future time in the refusal text, so a stated date years ahead becomes the hold; the ticket's rule (reset time or manual release) holds, and the model does not cap it;
- the absent `CODEX_PROBE_MARKER`: with a probe-required file and no marker, `codex_budget_reserve` returns 75 until `engine/probe-codex-sandbox.sh` passes, a manual exit;
- peer cooling (`coord_provider_peer_cooling`), the model-capacity hold (`codex_model_capacity_held`), the unavailable marker, the weekly pace and the credits route;
- the other providers (claude, zcode, web advisor) and the other callers of `record_premium_spend` (triage, recut, advisor, hand dispatch child at `night/dispatch.sh:352`); only the owner session has a flag and an exit-trap record, so only it can double-record;
- the extraction: `dispatch-codex.sh` runs its main program when sourced, and the owner session needs the Codex binary, so the replay extracts the real text of `dispatch_owner_session_exit`, `dispatch_owner_session_signal` and the spend block by text range (the `fn` idiom of `engine/formal/dispatch-claim/replay.test.sh`); it does not run `dispatch_owner_session` end to end;
- the probe's Codex call (`ProbeOK` and `ProbeFail` are not replayed);
- the latch-already-set branch of the circuit: when the probe-required file exists and the marker is gone (`elif ! provider_quota_exhausted codex`, `codex-budget.sh:668-669`), the code rewrites the marker; `CircuitOpen` is guarded by `latch = 0` and does not model it (it only adds hold time);
- a probe that times out (status 124): `codex-budget.sh:731` clears the latch and leaves the marker; `ProbeOK` and `ProbeFail` have no timeout branch.
