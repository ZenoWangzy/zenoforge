# Zenoforge architecture

> **Alpha.** This page describes what the code in `engine/` does, read from the scripts. Where this page and the code disagree, the code is right. For installing and running it, see [install.md](install.md).

## At a glance

Zenoforge runs two loops on one host. Both are plain Bash, Node, and Python scripts. `ZF_TIMERS` selects systemd, launchd, or a foreground loop to schedule timer jobs. Neither loop runs an agent in the foreground. A tick decides what should happen next, starts detached workers, and exits. The next tick reads what the workers left behind.

Ticket state lives in GitHub labels and comments. The engine also keeps a per-issue JSON snapshot and a unit ledger on disk.

| Loop | Entry point | Cadence | Owns |
|---|---|---|---|
| Issue loop | `engine/run-tick.sh` runs `engine/issue-pipeline.sh` | every 5 min (`engine/systemd/zenoforge-agent.timer`) | issue labels and stage changes: triage, advisor, recut, holds, release batches, main-red recovery |
| Unit loop | `engine/mac-autopilot/loop.sh` runs `scheduler.sh` | every 120 s, with a refill pass every 30 s | work units (implement, review, self-fix, land, and others), the bounded merge queue, dashboard and health data |

About 50 of the 230 non-test files under `engine/` and `tools/` contain Chinese text (comments, strings, prompts and state files), so expect to read some of it.

## Config files

`engine/config.sh` sets `ZF_ENGINE_DIR`, `ZF_REPO_DIR`, `ZF_CONFIG_ROOT`, and optional `ZF_PACK_DIR`; caller-set values take precedence. `ZF_CONFIG_ROOT` defaults to `$ZF_REPO_DIR/.zenoforge`, an optional directory in the target repository for its own overrides. `ZF_PACK_DIR` may be empty when there is no pack. `zf_config_file <relative path>` checks the target repo's `.zenoforge/` file first, then `ZF_PACK_DIR`, then the engine's shipped default. `bash engine/config-dump.sh` prints each file that covers a lower layer and which layer wins, then the `ZF_`/prefix variables the calling shell exported (not a running service's environment; secret-looking values shown as `<set>`); `engine/config-dump.sh <relative path>` prints the three layers of one file. Both are read-only and ask `zf_config_file` and `zf_env_get` for the answer.

The target may keep issues parked in `.zenoforge/parked-issues.json`, with `parked_issues` as an array of positive issue numbers. An absent file leaves issues eligible; an invalid file holds issue admission. Removing a number allows later admission.

Factory-operation settings use `zf_factory_config_file <relative path>`, which checks `$AGENT_HOME` first and the engine default second. Target `.zenoforge/` values cannot change factory operations; hand priority, scheduling policy, and ROI prices follow this lookup.
Changing a factory setting needs no target-repo commit; the host/engine value wins per key.
Factory-operation model restrictions are combined. The target's `model-policy.default.json` is overlaid onto the pinned engine schema in memory when its version or structure trails it. If stale role values fail current validation, the engine keeps the target work role and uses current engine roles before resolving the host live policy.

Factory identity uses the host-owned `$AGENT_HOME/factories.json` registry. `ZF_FACTORY_NAME` selects a version-1 record binding the target repository, Zenoforge GitHub issue repository, engine selector, factory state root and control record. Runtime, live-engine, worker scratch, cache and remote placement state use that identity; mismatched target or engine selection refuses before mutation. Non-empty `ZF_REPO` and `ZF_GH_REPO` values must match the selected issue repository before resolution updates them. Without a registry, the legacy single-factory paths remain in use: consistent explicit aliases select the issue repository, Zenoforge is the fallback, set aliases are retained, unset aliases receive the resolved repository, and conflicting aliases refuse.

## 1. The two loops

### 1.1 Issue loop

`engine/run-tick.sh` is the entry point. With the systemd renderer it runs as a oneshot unit (`engine/systemd/zenoforge-agent.service`). Each tick does this, in order (function `run_tick`):

1. Saves any uncommitted changes in the dedicated checkout to `$AGENT_HOME/quarantine/`, then resets the checkout to HEAD.
2. Refuses to run unless the checkout is on `main`.
3. Fetches `origin/main` and fast-forwards to it. If the default model policy changed, it refreshes the live policy copy (`engine/model-policy-fast-forward.sh`).
4. `engine/pipeline-timers.sh` installs unit definitions through `unitgen.py` and reloads the user manager when rendered units change.
5. The same helper reconciles listed timers after a pin and from the independent supervisor cadence; it enables or starts each timer unless its GitHub variable is `off`, and records an outage if it remains inactive.
6. Runs `engine/issue-pipeline.sh`.

A tick that refuses counts as a failure. After three in a row, it writes an event to the supervisor inbox.

`engine/issue-pipeline.sh` is a bounded-concurrency dispatcher. Its header says it "only ever decides, it never blocks on an agent model call." In systemd runner mode, it fills each stage's cap by starting transient units with `systemd-run --user --collect`, so the work outlives the tick. In pidfile mode, the portable runner shim handles the same command forms. Single-issue units follow `zf-<stage>-<n>`, such as `zf-triage-<n>` and `zf-advisor-<n>`; batch units use `zf-<stage>-batch`, while concurrent triage batches use `zf-triage-batch-<owner>`. The stages it dispatches are:

- triage (`run-triage.sh`, `run-triage-batch.sh`)
- advisor (`run-advisor.sh`, `run-advisor-batch.sh`). The advisor role is disabled by default, and no advisor provider ships.
- recut (`run-recut.sh`)
- needs-info replies (`reconcile_needs_info_issues`)
- release batches (`run-release.sh`)
- one main-red recovery step (`main-red-bisect` in the sweep loop)

The deployment-specific release runner and `run-advisor-batch.sh` are outside this checkout. `engine/run-release.sh` dispatches to the configured release runner; its verified post-deploy success callback is `record_deploy_evidence` in `engine/lib.d/release-close.sh`, which records the live commit SHA in `$AGENT_HOME/state/live-sha.json`. The implement leg is described in the header as `run-implement.sh`, which is also missing. See [install.md](install.md#not-generic-yet).

### 1.2 Unit loop

`engine/mac-autopilot/loop.sh` runs forever. Its pieces:

- **Scheduler tick.** Every `tick_seconds` (120 by default, from `engine/mac-autopilot/config.template.json`), it runs `scheduler.sh` under a timeout (`AUTOPI_TICK_LIMIT_SECONDS`, default 1800). The tick starts `dispatch_pending`, `register_new_issues` and `release_dependency_blocks` as separate detached steps; each uses its own nonblocking step lock, and dispatch also holds a separate nonblocking pass lease. Dispatch releases the step lock before GitHub calls and keeps the pass lease to prevent overlapping dispatch passes. `scheduler.d/tick-steps.sh` logs timing and result. Dispatch falls back to the tick only when the dispatch station is stale. The dispatch worker walks at most `AUTOPI_TICK_DISPATCH_SECONDS` (420) before it stops starting workers. The views and PR-run snapshot run before worktree cleanup, and a killed tick's `TICK-TIMEOUT` line names the running phase and the finished ones (`.tick-phase`, `.tick-phases`).
- **Refill pass.** Between ticks, a refill runs every 30 seconds (`AUTOPI_REFILL_SECONDS`) for intake and supporting work. A worker exit also starts one at once (the loop polls every 5 s and the set of exited workers must change), and wakes harvest and dispatch directly. The refill skips harvest and dispatch while their stations are fresh, and runs each fallback when its station is stale. Land, eval, supervise, OBSOLETE and report-less workers stay on the full tick.
- **Dispatch station.** Every 30 seconds (`AUTOPI_DISPATCH_STATION_SECONDS`) `loop.sh` starts a detached `scheduler.sh --dispatch-station`. It cycles through pending rows from `units.json` in priority order, at most 8 per pass (`AUTOPI_DISPATCH_STATION_BATCH_SIZE`), with a persisted cursor so row-level gates do not keep later rows waiting; the pass is bounded to 240 seconds. The station has its own `.dispatch-station.lock` and shares the dispatch pass lease with tick/refill fallbacks, so only one dispatch pass runs at a time while the step lock stays free during GitHub calls. A worker exit starts it immediately; the tick and refill fall back when no pass started within 90 seconds. Each pass logs its buffer, batch size, elapsed time and result.
- **CI admission station.** Every 120 seconds (`AUTOPI_CI_ADMISSION_SECONDS`) `loop.sh` starts a detached `scheduler.sh --ci-admission`, which runs `ci_admission` alone under its own lock (`.ci-station.lock`), so a free CI slot does not wait on the full tick or the refill. A pass stops before the next unit once `AUTOPI_CI_ADMISSION_LIMIT_SECONDS` (240) is spent or `PAUSE` appears, and a pass still running makes the next launch exit at once. It writes the ledger only through `set_unit`, which takes the scheduler lock per write. The full tick skips its own `ci_admission` phase while a station pass started within 900 seconds, and runs it otherwise. After admission the same pass runs `merge_tree_sweep` (`engine/mac-autopilot/scheduler.d/merge-tree-sweep.sh`): when `origin/main` has moved (the local ref the pass just fetched; no `gh` call per PR) or a PR head has changed, it runs `git merge-tree` of main with each open factory PR in an idle stage (`review-pending`, `rereview-pending`, `ready-to-merge`) and sends a text conflict through `merge_conflict_to_repair`, the route the merge lane and review dispatch already use. It skips session-owned PRs, `hand/` branches, supervisor-owned units, handoff waits and units at the repair cap, sends a head to repair once (`merge_sweep_head`), remembers each checked (head, main) in `merge-tree-sweep.json`, and stops at `MERGE_SWEEP_LIMIT_SECONDS` (30) or `MERGE_SWEEP_MAX` (60) PRs. It proves a text conflict only, not that the merged tree builds or passes tests. Sources: MergeGym (arXiv 2610.04779) and linux-next.
- **Merge station.** Every 60 seconds (`AUTOPI_MERGE_STATION_SECONDS`) `loop.sh` starts a detached `scheduler.sh --merge` (`merge_entry`, `engine/mac-autopilot/scheduler.d/merge-lane.sh`) that runs `run_merge_lane` alone: no refill budget, no dispatch or intake, no scheduler lock across the pass (`set_unit` and `units_update` take it per write, so a tick or refill that holds it delays a write, not the `gh` and `git` work). One merge pass runs at a time across the station, the refill and the full tick: `run_merge_lane` holds the flock `.merge-lane.lock`, the station skips a pass already running, the tick waits for it and re-reads the ledger after, and every merge is pinned with `--match-head-commit`. The refill (`refill_merge_pass`) and the full tick skip their own pass while a station pass started within 600 seconds (`AUTOPI_MERGE_STATION_FRESH_SECONDS`, file `.merge-station-epoch`), and run it otherwise, so an older `loop.sh` without the launcher keeps merging. The launch is polled by the refill window, so a refill that runs its whole 300 seconds delays the next launch. `scheduler.merge_pass_gap_min` (`.merge-pass-epoch`, written by whoever runs a pass) is the stall row; its 10/30 minute bounds are tentative. For Zenoforge PRs, the ordinary unit lane reaches `tools/merge-pr.sh --check-engine-ci` through `land_merge_pr`; after the product lane the same pass can run the engine batch lander (`engine/mac-autopilot/scheduler.d/engine-batch-land.sh`, off unless `engine_batch_land.enabled`), which stages compatible ready PRs together; its receipt, closure and bisection behavior is documented in `docs/agents/practices.d/issue-3690-engine-batch-land.md`. The helper applies prior-art, selected-check and size gates to the staging head. One batch lander at a time (`.engine-batch-land.lock`).
- **Harvest station.** Every 60 seconds (`AUTOPI_HARVEST_STATION_SECONDS`) `loop.sh` starts a detached `scheduler.sh --harvest-station` (`engine/mac-autopilot/scheduler.d/harvest-station.sh`) that consumes unharvested rows from `workers.json` and runs the claim sweeps, `self_check_harvest`, `precheck_harvest` and `recover_orphans`, under its own lock (`.harvest-station.lock`). It handles at most 16 worker rows per pass (`AUTOPI_HARVEST_STATION_BATCH_SIZE`) and takes the ledger lock one worker at a time, so the tick, refill and merge lane run between workers. A worker exit starts it immediately. A pass stops before the next worker at `AUTOPI_HARVEST_STATION_LIMIT_SECONDS` (240). The full tick and refill run the group only while no pass started within 600 seconds. Each pass logs its buffer, batch size, secs, gh calls, lock wait and lock hold.
- **Existing-walk station.** Every 60 seconds (`AUTOPI_EXISTING_WALK_SECONDS`, minimum 30) `loop.sh` starts a detached `scheduler.sh --existing-walk` (`engine/mac-autopilot/scheduler.d/existing-walk-station.sh`) that runs intake's existing-units walk (`register_new_issues 1`) alone, under its own lock (`.existing-walk-station.lock`) and a 240 second bound (`AUTOPI_EXISTING_WALK_LIMIT_SECONDS`). The walk never holds the ledger lock across a row's GitHub reads: each ledger write takes the lock for that one write. When no pass started within 600 seconds (`AUTOPI_EXISTING_WALK_FRESH_SECONDS`), the detached registration step runs the walk before new-issue intake; while the station is fresh, it reads the rows the station walked. Each pass logs one `existing-walk done` line.
- **Release-dependency station.** Every 60 seconds (`AUTOPI_RELEASE_DEPS_SECONDS`, minimum 30) `loop.sh` starts a detached `scheduler.sh --release-deps` (`engine/mac-autopilot/scheduler.d/release-deps-station.sh`) that runs `release_dependency_blocks` alone, with no scheduler lock held across it (each ledger write takes the lock). The full tick also starts this step detached; the shared per-step flock skips an overlapping launch. Its pass line is `release-deps done`; `scheduler.release_deps_gap_p50` in `NODE-HEALTH.md` measures its cadence.
- **Bell.** `engine/mac-autopilot/bell-loop.sh` runs `bell.sh`, one anomaly scan, every 120 seconds.
- **Watcher.** Every 15th loop, it runs `watcher/watch.sh` from the supervisor directory, if that file exists.

`scheduler.sh` is about 6,500 lines in numbered sections. The ones that matter most:

- **1. Harvest.** Collects finished workers and classifies them by type. The ledger is `units.json`, the live workers are in `workers.json`.
- **1b, 1c. Recovery.** Repairs orphaned work and disposes of stuck workers.
- **2. Dispatch.** Starts new work, bounded by focus and concurrency.
- **3. Merge queue.** Merges approved PRs one at a time, then checks the exact merged SHA on main.
- **4a. Intake.** Pulls issues into free capacity.
- **4b. SLO guard.** Writes an alert when a waiting stage runs past its budget.
- **4c. Release trigger.** Every 15 minutes, runs the issue loop's release selector.
- **4. Review.** Reviews the newest pending PRs, up to a limit.
- **4z. Acceptance.** Closes direct-landed tickets once the production event they wait for is recorded.

The scheduler also has an old-PR lifecycle section and derived views (health score and dashboard data).

### 1.3 How the loops meet

They share GitHub labels and the per-issue state files. The issue loop does not run the merge queue: `engine/issue-loop-merge-boundary.test.sh` fails when an issue-loop file gains a direct PR-merge call that is not allowlisted. The one exception is `pipeline_system_hand_external_pr_conclusion` (`engine/issue-pipeline.sh`), which squash-merges a green, cleanly mergeable factory-repo PR on `agent/issue-<n>` that a hand-owned issue's DONE report cites; when the target is the engine repository, it also runs the shared own-green gate before merging. The issue loop also reaches the merge lane's `merge_agent_pr` from `supervisor_hold_sweep` (`engine/supervisor-holds.sh`); that merge reaches the same gate through `land_merge_pr`. Its header says merge is "owned by the autopilot scheduler, not by this script." The unit loop's `scheduler_issue_transition` wrapper (`engine/mac-autopilot/scheduler.d/lib-bridge.sh`) runs in a subshell, sources `$SCHEDULER_AGENT_LIB`, and calls `issue_transition`.

### 1.4 Scheduler renderers and stage runner

`engine/unitgen.py` reads timer definitions from `engine/systemd/`. `ZF_TIMERS` selects how they run:

- `systemd` installs systemd timers and services; this is the Linux default.
- `launchd` renders LaunchAgents from the timer definitions; this is the macOS default.
- `loop` runs the timer jobs from those definitions in a foreground polling loop.

For timer lists and systemd unit configuration, a host declares each override by listing its path relative to the host-ops directory in `config-files.list`, one path per line. For example, `scripts/agent/systemd/zenoforge-agent.timer` selects the matching host-ops file before the target, pack, and engine copies. Undeclared files retain the target, pack, and engine order. Declaring a path does not exempt engine executables from the stale-copy guard.

`ZF_RUNNER` independently selects `systemd` or `pidfile`. The systemd runner starts detached stages with `systemd-run`; the pidfile runner uses `engine/portable-shim/` to implement the engine's `systemd-run`, `systemctl`, and `journalctl` command forms. The pidfile runner is the macOS default. Linux and WSL2 hosts without systemd must set `ZF_TIMERS=loop` and `ZF_RUNNER=pidfile` explicitly.

## 2. Stage chain and labels

```
  new issue (no state label yet)
        |
        v
  needs-triage --- triage (run-triage.sh) decides the route
        |
        +--> ready-for-agent --> implement --> PR --> review --> repair --> merge
        |        |    ^                                                       |
        |        |    +-- advisor verdict -- needs-advisor (run-advisor.sh)   v
        |        |                                                    awaiting-release
        |        |                                                            |
        |        |                                  release batch (run-release.sh)
        |        |                                                            v
        |        |                                                  released --> concluded
        |
        +--> needs-recut --> recut (run-recut.sh) --> child issues, parent becomes a tracker
        +--> needs-info          waits for a person's answer, then goes back to triage
        +--> ready-for-human / needs-owner model verdict
        |       --> ready-for-agent by default; advisor-only calls or autonomy refusals --> needs-advisor
```

The diagram shows the main path and the common side branches. `ISSUE_TRANSITION_TABLE` in `engine/lib.sh` lists every allowed move.

### 2.1 The labels

`ALL_STATE_LABELS` in `engine/lib.sh` is the list of state labels the engine manages:

| Label | Meaning in the code |
|---|---|
| `needs-triage` | Waiting for triage |
| `needs-info` | Waiting for an answer from a person |
| `ready-for-agent` | Accepted for implementation |
| `ready-for-human` | Transient model verdict. Triage defaults to implementation or sends an irreversible, production-data, or security call to the advisor; it never parks for a person |
| `needs-advisor` | Sent to the advisor for a judgment call |
| `needs-recut` | Too big. To be cut into child issues |
| `checks-blocked` | Required checks could not run or could not be read. A sweep re-checks them (`checks_blocked_sweep`) |
| `needs-owner` | Transient model verdict treated like `ready-for-human`; triage defaults to implementation or sends an advisor-only call to the advisor |
| `duplicate`, `wontfix`, `finish-first` | Closed as a duplicate or declined. `finish-first` waits for a blocking PR to land |
| `awaiting-release` | Merged. Waiting for release |
| `awaiting-pipeline-sync`, `awaiting-pipeline-health` | Waiting for the pipeline's own sync or health check before release |
| `released` | Deployment proven in production |
| `concluded` | Finished with a proven outcome |

Two more labels are used but are not in that list:

- `on-hold`, set by `hold_issue` (`engine/lib.sh`).
- `tracker`, for umbrella issues that have child issues. Retired by `retire_tracker_parent`.

The `hotfix` label is covered in section 7.

### 2.2 How labels change

Every state change goes through `issue_transition` (`engine/lib.sh`). It checks the transition table and any reason-specific rules (`issue_transition_allowed`). It takes the same lock as `state_merge`, so two writers cannot interleave. GitHub and the local file cannot share a transaction. If the GitHub label write fails, the local snapshot rolls back. Any drift it cannot undo is reported by the health checks.

`ensure_state_labels` (`engine/lib.sh`) creates any missing state label on the repository during the fast-lane tick, so you do not need to create them by hand.

### 2.3 Method: Matt skills

When the checkout contains `docs/agents/outcomes.md`, the implementation and repair method points to that project's measures and the engine's three decision skills. Only an unresolved trade-off, goal or empirical claim needs its matching skill. Use the existing brief, decision log and review flags. See [factory outcomes](agents/outcomes.md) for this repository's measures.

Every agent stage has a Matt skill as its default method unless the table names an explicit exception. New incoming issues enter through the `ask-matt` router, which routes to the stage skill. The skills are vendored byte-identical under `.agents/skills/` at the upstream commit pinned in `.agents/matt-skills.manifest.json`. The upstream refresh command, `tools/sync-matt-skills.sh <commit>`, re-vendors a pin and rewrites the manifest; `.claude/skills/<name>` symlinks make the skills visible to Claude Code in a fresh Zenoforge clone. They stay under their MIT license, not the repository's (`THIRD_PARTY_NOTICES.md`).

For a downstream consumer checkout, `tools/sync-downstream-skills.sh sync <checkout>` copies only the files listed by the current pin into `<checkout>/.agents/skills/`. Use `tools/sync-downstream-skills.sh check <checkout>` to report missing or modified pinned files. The downstream command leaves unlisted consumer files unchanged.

| Stage | Matt skill | Where the engine names it |
|---|---|---|
| triage | `ask-matt` routing, then `triage`; the labels are its roles | `prompts/triage.md`, `run-triage.sh`, `run-triage-batch.sh` |
| advisor | `ask-matt` routes judgment calls to the applicable Matt skill | `prompts/advisor.md`, `run-advisor.sh`, `run-advisor-batch.sh` |
| recut | `to-tickets`; `to-spec` first when the parent is an unclear idea | `prompts/recut.md`, `run-recut.sh` |
| supply cut | `to-tickets`; unattended worker returns a proposal plan and the runner checks and files issues | `mac-autopilot/supply-cut.prompt.md`, `mac-autopilot/supply-cut-runner.sh` |
| implement | `implement`, test-first with `tdd` | `matt_method_rule` in `scheduler.sh`, `prompts/implement-contract.md`, `bin/luna-ticket` |
| repair, CI repair, self-fix | `diagnosing-bugs`: a command that goes red on the failure comes before the fix; the regression test follows `tdd` | the same `matt_method_rule` |
| review | `code-review`: Standards and Spec, run in one session | `review_contract_rule` in `scheduler.sh`, `prompts/review-contract.md`, `bin/luna-ticket` |
| release | **Exception:** the engine supplies no Matt skill; it executes the target-configured release runner, whose implementation is outside this checkout | `engine/run-release.sh` |
| supervisor arbiter | **Exception:** no Matt skill runs because the arbiter receives a frozen record without repository access; requeue guidance names the relevant methods | `prompts/supervisor-arbiter.md` |

The skills are interactive and the stages run unattended, so each prompt says what changes: no questions, no sub-agents, no tracker writes (the wrapper does those). The machine contracts are unchanged and win over a skill where they differ: the output schemas, the `VERDICT:` line, the `review-findings` block, the `contract` block.

Where an agent finds a skill (`engine/matt-skills.sh`, function `matt_skill_md`): a target `.zenoforge/skills/<name>/SKILL.md` or migration `.agents/skills/<name>/SKILL.md` is used only after its product revision is pinned. Until then the accepted product copy wins, with the engine's vendored copy as fallback. Skill files link to their siblings relatively, so both forms resolve. Read-only Claude reviewers get the engine checkout through `--add-dir`. The wrappers add one line, `Matt skill files for this run`, to the prompt. Paired evals receive the candidate product instructions and the target skill named by the selected stage; an unmapped prompt or skill stays an observation.

## 3. Workers and backends

There are two worker paths. The unit loop is the main one.

### 3.1 Unit loop workers

`engine/mac-autopilot/scheduler.d/worker-command.sh` builds each worker command in `build_codex_command`:

- Fresh runs use `codex exec` with the model and reasoning effort from `config.json`, under the `models` key (`[model, effort]`).
- Resumed runs use `codex exec resume <session>` when the unit already has a session.
- A Claude model runs as `claude -p` with no write permission. The dispatcher saves its report from stdout. Review workers use this path, with the read-only tool allowlist `CLAUDE_REVIEW_TOOLS` and `--permission-mode dontAsk`.
- **Host gate.** Before a start, `room_for` in `scheduler.d/self-check.sh` runs the same `box_has_room` check as `bin/luna`, from `engine/bin/luna-capacity.sh`, with the unit's priority. A refused start stays pending and logs `dispatch why ... gate=host-capacity`. It is not a failure. Review, rereview and report-only resumes are exempt. `host_mem_avail_mb` and `host_mem_pressure_pct` use portable host data on macOS, so the gate remains active without `/proc/meminfo`.
- **Escape suites.** Before review, `self_check_run` runs the candidate head's entries from `.zenoforge/state/escape-suites.json` for each registered package path touched by the diff. The registry is `{ "version": 1, "packages": { "<package path>": [{ "test": "<tracked test path>", "command": ["runner", "arg"] }] }}`; commands are argv arrays, not shell strings. The runner combines base and head entries so a change cannot hide an existing test. Any nonzero result makes the self-check red, and the review prompt requires each package, test and rc under `## escape-suite`.

`pick <role>` (`scheduler.sh`) chooses the model. It tries `<role>_hotfix` first for units with the `hotfix` label, then `<role>`, then `<role>_fallback`. It skips any model whose provider is cooling down.

Cooldowns come from `start_cooldown`. A provider goes on cooldown for 30 minutes when the error says a usage or quota limit was hit. Otherwise it is 5 minutes, which covers the short capacity and overload errors.

The issue loop's codex sandbox mode is `ZF_CODEX_SANDBOX`, default `danger-full-access` (`CODEX_SANDBOX_MODE` in `engine/lib.sh`). The unit loop does not read it: `build_codex_command` in `engine/mac-autopilot/scheduler.d/worker-command.sh` always passes `-s danger-full-access`. See the security note in section 11.

### 3.2 Wrapper workers: `engine/bin/worker`

`bin/worker <key> <cwd> <prompt-file> [schema]` runs one agent with failover. The factory feeder (`engine/factory/launch.sh`) starts it. Its behavior, from the file:

- **Backend choice.** `bin/worker` defaults to Codex through `bin/luna`. Factory workers stay on Luna even when a ZCode backend is explicitly requested. A Luna health failure gets one fresh session on the same model; a second failure exits rc 75 with both reasons. An unclassified nonzero exit keeps its rc without another session. ZCode remains available to separately configured production callers.
- **Host placement.** `ZF_WORKER_HOST` forces `local` or one SSH alias. When unset, Luna probes aliases in `ZF_WORKER_HOSTS` order; hotfix workers and an empty or unavailable host list stay local. Remote runs clone/fetch the current branch under `ZF_WORKER_REMOTE_ROOT/<key>` (default `/srv/zf-workers/<key>`), execute Codex in `zf-remote.slice` with CPUWeight 20 and MemoryMax 8G, and sync events, `last.md`, rc and PID into the usual local scratch directory. The remote gate requires at least 8 GB available memory, at most 95% disk use, and CPU PSI some avg60 at most 60. A refused host falls through to the local capacity gate.
- **Capacity gate.** `bin/luna` waits until fewer than `LUNA_MAX` runs (default 10) are active, sampled CPU is under `LUNA_CPU_TARGET` (default 90%), memory pressure is under 5%, and at least 3 GB is free. Each run is placed in a systemd scope with `MemoryMax` set to `LUNA_MEM_MAX` (default 4G).
- **Stall detection.** If output and `git status` and HEAD have not changed for `WORKER_STALL_MINUTES` (default 10), the run is stopped. A fresh heartbeat from `zf-test-gate` or either backend capacity gate counts as progress while the worker waits.
- **Breakers.** When a backend fails, the wrapper touches a breaker file (`tmp/luna-breaker` or `tmp/zc-breaker`). Factory backend selection ignores breaker state and stays on Luna; backend quota and availability holds can still stop the retry.
- **Failover.** A failed Luna run gets one fresh Luna session on the same model and worktree. The prompt tells the next session that another agent already worked there. If the second Luna session fails, the wrapper writes rc 75 with both reasons. A nonfactory caller that explicitly selects ZCode may retry on Luna; the factory never falls back to ZCode.
- **Model escalation.** After two failed rounds on the same ticket (counted in `rounds.log`), the model switches to `gpt-6.1-terra`. The name is hard-coded. If a run fails with "Selected model is at capacity" on a terra or sol model, the wrapper retries with `gpt-6-luna`.

### 3.3 Issue loop escalation

`escalation.steps` in `engine/model-policy.default.json` lists four steps: `work`, `advisor`, `work_retry` (one attempt), and `conclude`. A failed `work` step retries itself. Advisor success leads to `work_retry`, and a failed `work_retry` leads to `conclude`. Which issues reach the advisor is decided by the routing functions in `engine/lib.sh` (for example `route_to_advisor`), not by the file alone.

In `engine/lib.sh`, `same_failure_streak` counts repeats of the same failure. `two_strike_failure_class` separates environmental failures (quota, timeouts, slot waits) from the rest. `implement_two_strike_route` acts on the repeats.

## 4. Capacity admission

Capacity is enforced in two layers.

1. **Shared admission** (`engine/execution-admission.py`). `engine/execution-shim/` shadows `systemd-run` on the PATH, so unit starts pass through the check. Shell callers use `engine/execution-admission.sh`, which runs the Python check and run commands. The admission uses OS file locks, so the count holds across processes. Each check computes how many more workers fit, from:
   - the global cap `AGENT_GLOBAL_EXECUTION_CAP` (1 to 16, default 10),
   - a memory floor `AGENT_EXECUTION_MIN_MEM_MB` (default 6144),
   - available memory divided by the worker class estimate in `engine.mem_admission.estimates_mb` (implement, repair, review, advisor; each defaults to 1024 MiB),
   - when `engine.mem_admission.calibrate` is true and samples exist, that class's rolling cgroup `memory.peak` p90 with a 512 MiB floor; otherwise its configured estimate (or the legacy `AGENT_EXECUTION_MEM_PER_WORKER_MB` fallback),
   - load average headroom from `AGENT_EXECUTION_MAX_LOAD` (default: CPU count) and `AGENT_EXECUTION_LOAD_PER_WORKER`,
   - an optional CPU target `AGENT_EXECUTION_CPU_TARGET_PERCENT` (1 to 95).

   Priority classes (`hotfix`, `release`, `opt`, `normal`) get different headroom. A start that does not fit is deferred. The caller records the deferral and retries on a later tick. Invalid capacity values also defer, instead of running.
2. **Wrapper gate** in `bin/luna`, described in section 3.2.

Two more guards sit above these:

- In `run-tick.sh`, if `git fetch` times out while the 1-minute load is above `AGENT_DISPATCH_LOAD_LIMIT_MULTIPLIER` (default 2) times the CPU count, the tick refuses with `fetch-starved` and dispatches nothing.
- In the unit loop, `max_workers` (10) and `implement_cap` (8) in `config.template.json` bound concurrency. The host gate in section 3.1 also applies to unit starts.

## 5. Independent review

The unit scheduler requires a different provider by default. Set `models.require_cross_family_review` to `false` to allow a configured independent model within the same family. Changing effort alone cannot make the author an independent reviewer. Check the target policy, the live policy and the scheduler tuples together. When using fixed shares, clear `models.routing_file` so a quota routing file does not override the chosen shares.

List competing dispatcher timers and services under `startup.conflicting_units` in the target scheduler configuration. Native startup refuses an active conflict. A successful systemd start requires all native template units to have the expected entry point and a live process. Verify work completion and refill separately.

**Issue loop.** `review_model_for_implementer` (`engine/lib.sh`) takes the `review` role from the live policy. If that role names a different provider and the provider is available, it is used. Availability means the provider's quota is not exhausted and its CLI and config are present. For Codex, a probe must also pass. If the review role is unavailable or uses the same provider, the code records `review_provider_fallback` in the issue state and reviews on the implementer's own provider. A ZCode implementer can use the `work` role's provider instead (`review_cross_identity_for`).

With the shipped `model-policy.default.json`, `work` uses Codex (`gpt-6-luna`) and `review` uses Claude Haiku (`claude-haiku-5-5`). Active ZCode policy roles are valid only for `production`; disabled ZCode roles do not resolve, and dynamic GLM identities are refused outside `production`. The `forbidden` list rejects roles whose model, effort, or fallback text contains a listed word, except roles granted for `claude-sonnet-*` or `claude-haiku-*` models in `allow_roles.sonnet` or `allow_roles.haiku` (`model_policy_validate_json` in `engine/lib.d/model-policy.sh`). Review dispatch checks Codex and Claude quota and runtime state; GLM identities cannot be selected outside `production`.

**Unit loop.** `engine/mac-autopilot/config.template.json` sets the primary review model to Codex, the cross-family review model to Claude Haiku, and the implement model to Codex. The Claude reviewer runs read-only.

**Known inconsistency.** The two model systems are not reconciled. The `forbidden` check does not read `config.json`. The template's `implement_hotfix` entry uses `gpt-6.1-terra`, a name that the policy's forbidden list would reject in a policy role. The escalation path in `bin/worker` also hard-codes that name.

## 6. Merging

**Product PRs.** The unit loop runs a bounded merge queue (`scheduler.sh`, section 3), defaulting to one worker. It can overlap ready PRs with disjoint changed paths up to the configured lane limit; unknown paths and intersecting paths are serialized. Each merge uses `gh pr merge <pr> --squash --match-head-commit <approved-sha>`, so GitHub refuses it if the head moved after the review that approved it. After the merge, the scheduler runs the suites against the exact merged SHA on main.

**Required checks.** Each PR workflow should end with one always-concluding aggregate job. `engine/ci/pr-required-aggregate.mjs` computes the verdict. A conditional gate can be skipped only when the `--expected` ownership clause says it should not run. Any other skip, failure, or missing result is red. Exit codes: 0 green, 1 red, 2 bad arguments. The scheduler reads the names that must pass from `engine/mac-autopilot/required-pr-checks.json` and refuses any PR that lacks a real pass on each one (`required_checks_without_pass`).

**Red main.** The issue loop has a `main-red-bisect` step. Each tick runs one bounded step of recovery: a flaky rerun, then culprit attribution, then a revert PR named `agent/revert-main-<issue>-<sha12>`, then a reopened ticket. A flaky rerun cancelled by a newer push has no verdict: the sweep re-requests it once (`MAIN_RED_PROBE_DISPATCH_ATTEMPTS`), then closes the session `unattributed`. The culprit search is `main_ci_find_first_failing_pipeline_candidate` in `engine/night/main-ci-recovery.sh`. Despite the step name, it does not binary-search. It walks the candidate commits in order, and blames the first commit where the suite is green on its parent and red on itself. The search has a 240-second ceiling. An optional judge (`engine/ts-judge.mjs`) can replace the culprit only when it reports `adopted`. A red at or after a landed revert is never attributed again: the session closes `unattributed` with one `reason=red-after-revert` event and no second revert. A landed revert with no completed `success` or `failure` run on it or a later main commit within `MAIN_RED_REVERT_VERIFY_SECONDS` (default 7200) of the revert commit's own time sends one `status=revert-unverified` event, and the merge lane stays held until a later green Postsubmit. The check reads the newest 50 completed runs per workflow and looks up workflow history for the exact revert SHA when that page has rolled past it; unavailable lookups defer the verdict.

**Eval regression.** Evals never gate a merge. The first failing report only schedules one rerun of the same SHA under a fresh label (`.eval_gate.confirm`, as red main reruns once before blaming a commit); a provider timeout or LLM variance that fails a case does not revert anything. When the confirming report still shows a pass-to-fail regression, `harvest_prompt_eval` (`engine/mac-autopilot/scheduler.d/evals-arbiter.sh`) opens a revert PR through the same helper, `open_deploy_revert_pr` with kind `eval`, on branch `agent/revert-eval-<issue>-<sha12>`, and still escalates the evidence to the supervisor. The eval tree carries every earlier change on main, so the revert is opened only when every regressed stage is one the unit's own diff affects (`.eval_gate.stages`) and no earlier delivered change (ancestor of the culprit) has an eval that is not yet `passed` on those stages (`eval_regression_attributable`); otherwise only the escalation happens. A change is reverted at most once: the unit remembers its revert PR, and a revert commit already on main (or a culprit that is itself a revert) stops a second one. Changes to mapped prompts, skills and root instructions are evaluated like the other prompt inputs. If the change is not yet delivered or the revert cannot be built, only the escalation happens.

`engine/sweep-merges.sh` merges the revert PR once its checks are green, through the same head-pinned merge. A failed production release is attributed by `engine/deploy-culprit.sh` to the one merged change that touched the failed migration or image. Its revert branch is `agent/revert-deploy-<issue>-<sha12>`.

**Target writes.** Product changes use a topic branch, PR CI, and the target merge queue. Documentation and development-system changes use the direct-main path when the target's branch-delivery preflight reports `lane=direct-main`; the lander follows that result without reclassifying the paths. Other lanes stay on the PR route. Direct-main admission still rejects `[skip ci]` commits that change files referenced by target tests, subject to its scoped config, pin and lesson exceptions. The scheduler migrates other legacy direct-main units to PR delivery, and `engine/mac-autopilot/land-pr.sh` refuses direct landing.

## 7. Hotfix lane

A change enters the hotfix lane when the issue has the `hotfix` label, or the branch starts with `hotfix/` or `agent/issue-hf-` (`hotfix_lane` in `config.template.json`, and `is_hotfix_lane_issue` in `engine/lib.sh`).

- **Priority.** `dispatch_priority_order` is `hotfix`, `opt`, `normal`. Admission gives hotfix work more headroom. `bin/luna` gives `LUNA_PRIORITY=hotfix` runs the top CPU weight and keeps the memory floor.
- **Scripts** in `engine/hotfix/`:
  - `hf-start.sh` creates a locked worktree from `origin/main` and starts a priority worker.
  - `prepush-gates.sh` runs the PR gates on the candidate commit before push.
  - `hf-pr.sh` opens the labeled PR.
  - `hf-merge.sh` refuses to merge unless the label is set, the acceptance record passes, and every check in `required-pr-checks.json` has passed.
  - `hf-install-gate.sh` refuses an install until main CI is green on a commit that contains the merge.
  - `hf-stale.sh` lists hotfix PRs with no push for `HF_STALE_MINUTES` (default 30).
  - `hf-source-check.sh` refuses any file that is not on `origin/main` or in an open hotfix PR.
- **Acceptance record.** The PR body carries one JSON block between `zf-hotfix-acceptance` markers. `hf-merge.sh` requires `status` to be `passed`, and `accepted_head_sha` to equal the current PR head. The block also names the person who accepted it (`engine/hotfix/README.md`, and `validate-acceptance.mjs`).

## 8. Health, dashboard, and cost

DORA metrics refresh hourly from the dashboard cadence and appear per configured repository for the last hour and 14 days. Scheduler config uses dora_metrics.targets, keyed by owner/repo; each entry has a release_workflow and standards. Standard keys are deployment_frequency, change_lead_time_p50_hours, change_lead_time_p90_hours, change_failure_rate_pct, recovery_time_p50_hours, and recovery_time_p90_hours. Each standard has healthy, unhealthy, and a measured basis of at least 20 characters. Deployment frequency is a minimum; the other standards are maximums. Missing or invalid standards do not alert. The collector caches run logs and comparisons between hourly refreshes, and writes over-standard events to head-watch.alerts.

- **Node health.** `engine/mac-autopilot/node_health.py` scores each node of the flow (intake, implement, review, PR CI, merge, main Postsubmit, release, production, close, plus the scheduler tick, workers, and supervisor). Delivery health reads the live commit from production's deployment record (`release_age.production_deploy`; `$AGENT_HOME/state/live-sha.json` when that read fails) and counts first-parent `origin/main` commits after that SHA whose paths are product paths under the merge lane's `NONPRODUCT_PATHS_RE`; with no readable record the row is unhealthy NO-DATA. Each node is healthy, unhealthy, or WARN in between. Standards are in `engine/mac-autopilot/NODE-HEALTH.md` and measured overrides live in `health-standards.json`, resolved through `zf_config_file`. Every override includes its bounds and measured basis. `--alert` writes unhealthy nodes to the alerts file. `--file-issues` can open or comment on GitHub issues, and runs only when you pass the flag.
- **Bell.** `bell.sh` runs every 120 seconds and includes a stale-dashboard check.
- **Dashboard.** `gen_dashboard.py` writes the dashboard data. `dashboard.html` is a static page in the runtime directory.
- **Reports.** `health_report.py` and `waste_report.py` are read-only summaries of the pipeline's records, including token and CI-repair waste.
- **Prompt observer.** `zenoforge-prompt-observer-report.timer` runs daily at 01:05 UTC. It reads the unit ledger and writes `$AGENT_HOME/night/prompt-observer-report.jsonl`, with per-stage and per-prompt rows containing sample size, unit IDs, and a score or `insufficient-data` status. Review rows also report the share of findings ending `disproved`, grouped by the review prompt content version.
- **Branch collector.** `zenoforge-branch-gc.timer` runs `engine/mac-autopilot/rescued_gc.sh` every 6 hours, outside the scheduler tick, so it also runs while the factory is paused. It archives each stale `rescued/*`, `backup/*`, `salvage/*` or `train/*` head, and each head of a pull request closed more than 7 days ago, as `refs/zf-rescue/archived/<branch>-<sha12>`, reads the ref back, then deletes the branch with `--force-with-lease`. Refs under the former `refs/vecta-rescue/archived/` namespace are historical. The collector does not write to that namespace. It keeps heads with an open pull request, resume points of open issues and tips not authored by the automation account. A failed batch appends `BRANCH-GC-FAILED` to `alerts/branch-gc.md`, which the bell reports.
- **Cost.** `worker_cost.py` reports spend per unit, ticket, phase, and backend. `usage_reader.py` is the one reader for token use from session logs. The scorecard includes [hourly quota spend by source](../engine/mac-autopilot/quota-spend.md). `ci_spend.py` reports CI runner minutes and the share that could not change a verdict, and writes `ci-spend.json` for `node_health`. `config.template.json` holds a price table and a `daily_token_budget`. The file's own note says the prices are estimates based on public list prices, not a bill.

## 9. Lessons and rules

Lessons are stored in the target repository, under `lessons/`, and not in this engine. The engine expects `lessons/RULES.md`, `lessons/CATALOG.md`, `lessons/full/` (root-cause write-ups), `lessons/pending/`, and `lessons/recurrence-ranking.json`.

- `engine/generate-lesson-enforcers.mjs` reads `lessons/RULES.md` and `engine/state/incident-guards.json`, and writes `lessons/enforcers.json`. A test fails when `lessons/enforcers.json` differs from a fresh generation; `incidents` lists every registry incident and `lacking_enforcer` names those without a `RULES.md` row or test.
- `engine/lesson-lints.mjs` adds landing-time checks for lessons that have recurred at least twice and have a structural prevention anchor.
- `engine/lesson-recurrence-ranking.mjs` ranks lessons by recurrence.
- `engine/lesson-fragments.sh` tracks lesson fragments and their guard registration.
- `engine/retro/retro.py` retains source events and parent lesson IDs for every admitted candidate. An automated-check matcher must match its cited event and stay silent across ten successful recorded sessions. Admission also runs the default eval case set with candidate-specific baseline and candidate labels, adding only the candidate lesson fragment to the candidate prompts; mismatched labels, unpaired cases, regressions and unmeasurable candidates stay observations. Lesson folding rejects missing admission evidence. `engine/bin/luna` records the live engine version for each run. `engine/retro/retro-verify.py` compares the admitted matcher's candidates from equal ten-session windows around admission across engine versions, and judges merged changes in windows selected by each session's effective engine exposure or the first live pin time. It records the target and NODE-HEALTH guard metrics, returns `IMPROVED`, `REGRESSED` or `INCONCLUSIVE` for short windows or warning-band guards, withdraws lessons when the positive after-window count is at least the before-window count, and records the event. A withdrawn lesson remains withdrawn across later checkouts. Retraction tickets name transitive descendants.
- Landing checks cap root `CLAUDE.md`, `AGENTS.md` and `AGENTS.override.md` at 8192 bytes total. Engine pin evaluation uses paired evals for mapped instructions, prompts and named target skills before switching the live version; a changed input that the existing cases do not consume stays an observation. Target prompts and skills resolve to their accepted product copy until that revision passes, and missing `BUILD-INFO` keeps target overrides inactive. Codex and Claude sessions use accepted root instructions while target instructions are unaccepted; paired evals receive the candidate instruction files.

`engine/state/mechanism-registry.json` also exists. This page does not cover it.

## 10. Where state lives

| Path | Default | What it holds |
|---|---|---|
| `$AGENT_HOME` | `~/.zenoforge` (`AGENT_HOME`, else `ZF_HOME`) | Root for issue-loop state (`engine/lib.sh`, top of file) |
| `$AGENT_HOME/state/<issue>.json` | | One JSON snapshot per issue: attempts, stage history, review fallback, label snapshot. `state_file`, `engine/lib.sh` |
| `$AGENT_HOME/model-policy.json` | | Live model policy, copied from `engine/model-policy.default.json` (`MODEL_POLICY_DEFAULT` in `engine/lib.sh`) |
| `$AGENT_HOME/model-policy-reconciled.<repo-key>`; `$AGENT_HOME/model-policy-apply-pending.<repo-key>` | | Last source-checked default/live policy pair and its unresolved apply alert (`engine/model-policy-fast-forward.sh`) |
| `$AGENT_HOME/capacity.env` | | Host capacity settings (`AGENT_*` keys). Sourced by `lib.sh` |
| `$AGENT_HOME/PAUSE` | | Manual stop. Any non-empty plain text, or a JSON object with `caller` set to `operator`, plus `reason`, `issue`, `provider`, `model`, and an ISO UTC `timestamp` (`manual_pause_is_valid`, `engine/lib.sh`) |
| `$AGENT_HOME/quarantine/` | | Saved dirty-checkout changes from `run-tick.sh` |
| `$AGENT_HOME/logs`, `night/`, `main-red/`, `locks/`, `land-queue/`, `mails/`, `supervisor-inbox` | | Logs and records for each subsystem |
| `$WORKER_SCRATCH_ROOT` (default `~/.zenoforge/scratch`) | | `bin/worker` runs: `luna/<key>/` (events, last message, rc), `failover`, `rounds.log`, and `tmp/*-breaker` |
| `ZF_WORKTREE_ROOT` (default `~/wt`) | | Git worktrees |
| `<checkout>/.scratch-supervisor/autopi/` (`MAC_AUTOPILOT_RUNTIME_DIR`) | | Unit-loop runtime: `units.json` (the unit ledger), `workers.json` (live workers), `config.json` (runtime config, reconciled from the template), `scheduler.log`, `alerts/`, `pr-run-snapshot.json`, `dashboard.html` |
| `<checkout>/.scratch-supervisor/autopi-versions/<sha>/` | | Published copy of `engine/mac-autopilot` at one commit. `autopi-live` points at the current one (`engine/mac-autopilot/start.sh`) |

`units.json` is not under `$AGENT_HOME`. It is in the checkout's `.scratch-supervisor` tree, because the unit loop's root is derived from the checkout.

GitHub is the source of truth for labels. The local state file is a snapshot of them.

## 11. Security note

Workers run with broad permissions by default. Codex runs in `danger-full-access`. The issue loop reads `ZF_CODEX_SANDBOX` (default `danger-full-access`), and the unit loop always passes `-s danger-full-access`. ZCode runs in yolo mode (`engine/bin/zc`, which says yolo "is not a sandbox"). The engine does not sandbox workers. Run it under a dedicated OS account on a machine you can rebuild.

## 12. What this page does not cover

- How the implement and release legs run in full. Their scripts are not in this checkout. See [install.md](install.md#not-generic-yet).
- The eval harness (`engine/eval/README.md`) ships `engine/eval/cases/end-to-end.json`,
  `engine/eval/cases/fresh-agent.json` and `engine/eval/cases/triage.json`.
  `engine/eval/config.json` sets `case_dir` to `eval/cases`; target-specific case
  files resolve from that path under the target's config root.
- The `mechanism-registry.json` and `rule-files.json` seeds.

## 13. Engine release artifacts

An engine release artifact is keyed by its selected full SHA. `pin-build.sh --artifact-build <engine-repository> <full-engine-sha> --out <artifact-root>`
archives only `engine/` and `.agents/skills/` from that commit and records the
full SHA and both included tree hashes in `BUILD-INFO`, with commit and root
tree objects that bind those hashes back to the selected SHA. The artifact is
read-only. `--artifact-check` verifies the SHA, tree hashes, required inputs,
and allowed paths. `--artifact-preflight` runs the artifact's own
`publish-preflight/run.sh` and `pin-gates.tsv`; engine-change admission passes
only the engine repository, candidate SHA, and live artifact to the preflight.
These commands do not require a target checkout or read target config,
overrides, product build or pack content, or intended-change lists. Product
factories own their target build hooks and integration checks; those checks do
not decide whether an engine artifact exists or is live.

Separately, a target may configure `.zenoforge/build.json` with `hook` (a path
relative to its checkout) and `engine` (`stable`, `candidate`, or a full engine
SHA). `tools/pin-vecta.sh` resolves a channel through the shared release-channel
resolver, then stores the resolved SHA and requested selector in Zenoforge host
state without writing a target-repository pin. Auto-pin throttles repeat
channel polls on a healthy host to `ZF_AUTO_PIN_CHANNEL_REFRESH_SECS` (300
seconds by default; zero disables throttling), and every install uses a fresh
resolver result. Before persisting pin state, the installer confirms the
selected commit can be fetched from the engine origin, or is reachable from a
freshly fetched `origin/main`, even when it already exists in the local object
database. A fresh host seeds its first snapshot from the engine checkout's
`.zenoforge` config. `engine/engine-sync.sh` executes the configured hook with
its build, check, or converge arguments and exports the resolved SHA as
`ZF_BUILD_ENGINE` and the request as `ZF_ENGINE_SELECTION`.
`engine/engine-pin.sh report` reads the active SHA from `engine-live` and
reports it alongside the stored selector.
