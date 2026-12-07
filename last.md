# Practices index failure

- `the practices index covers its source rules, lints, and links`: `AssertionError [ERR_ASSERTION]: rule-n2105-merge-refusal-repair` (`0 !== 1`).
- `two independent rule row insertions keep every practices index link valid`: `AssertionError [ERR_ASSERTION]: rule-n2105-merge-refusal-repair` (`0 !== 1`).

# PR #2553 state-scope repair

Branch: `agent/zf-issue-n2515-rescope`. The recorded PR head was `64aabfc8`; this branch was updated by merging `origin/main` (no rebase).

## CI assertions read

Source: run `47425664031`, jobs `145365738201` and `145365738036`; the failure artifacts supplied the individual test output.

### `engine/eval/cases.test.mjs`

> `not ok 2 - stage call seeds the isolated eval state fixture from its input`
>
> `ENOENT: no such file or directory, open '.../artifact/agent-home/state/77.json'`

The fixture now runs as `ZenoWangzy/zenoforge` and expects the seeded file under `state/zenowangzy__zenoforge/77.json` (`engine/eval/cases.test.mjs:47,51-54`).

### `engine/hold.test.sh`

> `assertion failed: nested state_merge under held issue lock completes (expected '0', got '1')`
>
> `assertion failed: nested write lands (expected 'true', got 'null')`
>
> `assertion failed: child-process state_merge under held issue lock completes (expected '0', got '1')`
>
> `assertion failed: child-process write lands (expected 'true', got 'null')`
>
> `assertion failed: state lock timeout names the issue and configured wait (missing 'state lock wait > 2s for #')`
>
> `assertion failed: state lock timeout names the exact issue (missing 'state lock wait > 2s for #4197')`
>
> `assertion failed: state lock timeout names the issue and configured wait (missing 'state lock wait > 2s for #')`
>
> `assertion failed: state lock timeout names the exact issue (missing 'state lock wait > 2s for #4198')`

The fixtures now use the scoped issue-state directory, and the child shells export `zf_issue_state_dir` alongside the state functions (`engine/hold.test.sh:1473,1492,1510`). No assertions changed.

### `engine/issue-pipeline-maintenance-budget.test.sh`

> `zf_issue_state_dir: command not found`

The extracted maintenance fixture sources the helper before invoking the function (`engine/issue-pipeline-maintenance-budget.test.sh:9`).

### `engine/mac-autopilot/handoff-scan.test.sh`

> `ZF_ISSUE_STATE_DIR: unbound variable`
>
> `not ok - scan failed on valid state files`

The fixture initializes and exports the scoped directory, then writes its issue files there (`engine/mac-autopilot/handoff-scan.test.sh:10-18,29-35`).

### `engine/mac-autopilot/intake-existing-walk.test.sh`

> `ZF_ISSUE_STATE_DIR: unbound variable`

The fixture initializes the scope before sourcing intake and puts both state-file writes under it (`engine/mac-autopilot/intake-existing-walk.test.sh:11-24,146,166`).

### `engine/mac-autopilot/intake-missing-state.test.sh`

> `footprint_waiters_revalidate: command not found`
>
> `refill_stopped: command not found`
>
> `ZF_ISSUE_STATE_DIR: unbound variable`

The fixture supplies the two omitted scheduler stubs and initializes the scoped state path (`engine/mac-autopilot/intake-missing-state.test.sh:9-13,36-49`).

### `engine/engine-sync.test.sh`

> `runtime-env.sh: line 71: .../engine/mac-autopilot/../lib.d/repo-state-scope.sh: No such file or directory`

Each generated engine fixture now includes `repo-state-scope.sh` (`engine/engine-sync.test.sh:196,484,668`).

### `engine/mac-autopilot/intake-refill-flush.test.sh`

> `ZF_ISSUE_STATE_DIR: unbound variable`

The fixture initializes and exports the scoped path and writes issue state there (`engine/mac-autopilot/intake-refill-flush.test.sh:10-23,56,200`).

### `engine/mac-autopilot/scheduler-init-budget.test.sh`

> `FAIL: scheduler startup created 351 processes`

`runtime-env.sh` now assigns the helper result through an output variable, avoiding the command-substitution process added by this branch (`engine/mac-autopilot/runtime-env.sh:71-75`; helper support is in `engine/lib.d/repo-state-scope.sh:12-16`).

### `engine/night/maintainer-health-mail.test.sh`

> `not ok - health measure omitted outcome metrics: {"alert_classes":[{"action_rate":0,"demoted_count":0,"kind":"acted-test","low_action":true,"sample_count":5},{"action_rate":1,"demoted_count":0,"kind":"commit-test","low_action":false,"sample_count":1},{"action_rate":0,"demoted_count":0,"kind":"node-stuck-30min","low_action":false,"sample_count":5},{"action_rate":0,"demoted_count":0,"kind":"quiet-test","low_action":true,"sample_count":5},{"action_rate":null,"demoted_count":1,"kind":"ticket-progress","low_action":false,"sample_count":0}],"alert_tracking":true,"calls":0,"date":"2026-09-29","deploys":0,"false_freezes":0,"implement_result_count":2,"implement_runs":2,"implement_success_rate":0.5,"implement_successes":1,"oldest_queue_age_minutes":null,"recurrence_categories":[],"recurrence_tracking":false,"recurrences_7d":0,"recurrences_day":0,"released_issues":0,"repeat_failures":1,"tokens":0,"tokens_per_released_issue":null,"wake_tracking":false,"wakes_by_kind":{},"wakeups_24h":null,"wakeups_day":null}`

The test points both metric entry points at the fixture's scoped issue state, and the regression reader uses `ZF_ISSUE_STATE_DIR` for issue JSON (`engine/night/maintainer-health-mail.test.sh:534-546`, `engine/night/efficiency-regression.mjs:302-304,547-555,712-715,1482`).

### `engine/notify.test.sh`

> `not ok - close sweep queues deployed issue before hourly send window (expected [1], got [0])`
>
> `not ok - close sweep sends at hourly boundary (expected [5], got [4])`
>
> `not ok - close sweep includes shipped closed issue`
>
> `not ok - model refusal does not send an incomplete digest (expected [5], got [4])`

The outcome and filter fixtures now export their own state roots, so closed-issue reads and writes use the same fixture (`engine/notify.test.sh:1616-1623,1841-1848`).

## Scheduler budget comparison

On `origin/main`, `scheduler-init-budget.test.sh` returned rc 0 (`Ran 5 tests`, one skipped because `strace` is unavailable). The final branch run also returned rc 0 with the same skip, so this environment could not measure fork counts directly. The CI failure reported 351 processes; the new startup command substitution is removed from `runtime-env.sh`.

## Remaining old-form fallbacks

Issue readers in `dashboard_ready_queue.py`, `intake_laneless_health.py`, `intake_rows.py`, `ledger_history.py`, `live-evidence.py`, `station_health.py`, `triage_split.py`, `wip_hold.py`, `attempt-terminal.mjs`, and `efficiency-regression.mjs` still fall back to `$AGENT_HOME/state` when `ZF_ISSUE_STATE_DIR` is absent. That fallback supports standalone or legacy single-repository invocations with no runtime scope; the engine runtime exports the scoped path. The `wip_hold.py` docstring now describes the scoped issue state rather than claiming the old path is authoritative.

Other `$AGENT_HOME/state` references found in the audit are global ledgers or roots (for example `live-sha.json`, `ticket-transitions.jsonl`, and `state/explore`), not per-issue JSON. `factory-events.test.sh` now scopes its Zenoforge fixture as well (`engine/mac-autopilot/scheduler.d/factory-events.test.sh:11-19,86`).

Old-form issue paths left in other test fixtures use the `example-maintainer/example-repo` placeholder from `engine/test-env.sh`. The root-path seed in `engine/bin/zf-issue-transition.test.sh:110-122` is deliberate: it asserts that a Zenoforge transition leaves a colliding root-level issue file unchanged while writing the scoped file.

## Local test results

Only the 11 requested files were run, one at a time. `hold.test.sh` was rerun after exporting the scope helper to child shells.

The additional `factory-events.test.sh` fixture alignment was found during the old-key audit; it was not run because it is outside the requested 11 files. The `wip_hold.py` change only updates its docstring.

The repository pre-push lint also required `maintainer-health-mail.test.sh` to leave cleanup to `test-env.sh`; its scratch directory now lives under `$test_env_root` instead of installing a competing `EXIT` trap.
The obsolete `engine/night/maintainer-health-mail.test.sh` entry was removed from `engine/mac-autopilot/scheduler.d/exit-trap-baseline.txt` in the same change, as required by the trap ratchet.

| File | rc |
| --- | ---: |
| `engine/eval/cases.test.mjs` | 0 |
| `engine/hold.test.sh` | 0 |
| `engine/issue-pipeline-maintenance-budget.test.sh` | 0 |
| `engine/mac-autopilot/handoff-scan.test.sh` | 0 |
| `engine/mac-autopilot/intake-existing-walk.test.sh` | 0 |
| `engine/mac-autopilot/intake-missing-state.test.sh` | 0 |
| `engine/engine-sync.test.sh` | 0 |
| `engine/mac-autopilot/intake-refill-flush.test.sh` | 0 |
| `engine/mac-autopilot/scheduler-init-budget.test.sh` | 0 |
| `engine/night/maintainer-health-mail.test.sh` | 0 |
| `engine/notify.test.sh` | 0 |

---

# 3459-zf-3211-fixfwd

Fixed the four review findings from PR #3211: CLI workflow coverage, one alert per missing-marker state, lossless and idempotent updates to an existing revert PR, and comma-space suite formatting.

The touched test files passed in WSL with an isolated scratch home. `bash -n`, `git diff --check`, and `bash tools/size-ratchet.sh` also passed.

The branch is rebased onto current `main`. PR [#3258](https://github.com/ZenoWangzy/zenoforge/pull/3258) is open and references PR #3211; PR CI is running.
