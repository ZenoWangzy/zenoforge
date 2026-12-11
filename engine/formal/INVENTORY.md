# Engine state-machine inventory

Issue: #3467. Written at commit `54b1cf8bea844d0ccce95d38233e18565b1ad6f3` (origin/main when this file was created). Every `path:line` below was resolved on that commit. Each citation is written as a line anchor followed by the symbol found on that line, so a reader can check one with `git show 54b1cf8bea84:<path> | sed -n <line>p` and see the symbol. When the engine moves, re-resolve the anchors against the new commit and update the commit named here.

Scope: shell, Node and Python under `engine/` and `tools/`. A row is one state machine, explicit or implicit: a piece of state with a set of values, writers that move it, and events that trigger the writers. The three existing TLC models (`engine/formal/dispatch-claim`, `engine/formal/github-stage-labels`, `engine/formal/unit-lifecycle`) are listed too, so the gap between modeled and unmodeled machines is visible in one place.

This is an inventory, not a bug list. A line that says "unverified" is a question for the modeling issue, not a finding. Only machines with a file:line behind each claim have rows; what was not read is in "Not swept".

Check command. Run from the repo root; it prints `citations=<n> bad=<n>` and each anchor whose line does not contain its symbol (first 40 characters). `bad=0` is expected against the commit named above. Against a later commit, pass that commit and expect drift until the anchors are re-resolved.

```bash
node -e '
const {execSync}=require("child_process"),fs=require("fs"),[sha,md]=process.argv.slice(1),B="\x60";
const re=new RegExp(B+"([\\w./-]+):(\\d+)"+B+" \\("+B+"+(.+?)"+B+"+\\)","g"),src={};let n=0,bad=0,m;
for(const t=fs.readFileSync(md,"utf8");(m=re.exec(t));){n++;const[,p,l,s]=m;src[p]??=execSync("git show "+sha+":"+p,{maxBuffer:1<<28}).toString().split("\n");
const sym=s.replace(/^CI runs /,"").split(B)[0].slice(0,40);if(!(src[p][l-1]||"").includes(sym)){bad++;console.log("BAD",p,l,sym)}}
console.log("citations="+n+" bad="+bad)' 54b1cf8bea84 engine/formal/INVENTORY.md
```

## Ranking

Rank is harm times reach, each 1 to 5.

- Harm: 1 cosmetic or read-only; 2 wasted work, self-corrects; 3 stalled lane or wasted spend, needs a restart; 4 wrong or lost work item, duplicate effort, stuck issue; 5 wrong code on main or live, corrupted ledger, duplicate production effect.
- Reach: how hard it is for the existing tests to reach the bad interleaving. 1 a single-process deterministic test reaches it; 3 needs a multi-step fixture with stubs; 5 needs concurrent processes, crash windows, clock expiry or external-service failures that stubs do not produce.

Ties sort by harm, then by id. Rows U1 to U9 have no complete TLC model. Rows M1 to M5 are covered by an existing model and are scored only for comparison.

## Summary

| Rank | Id | Machine | Model | Harm | Reach | Score | Modeling issue |
|---|---|---|---|---|---|---|---|
| 1 | U1 | Dispatch claim, lease and feeder paths | dispatch-claim covers one slice | 5 | 5 | 25 | #3468 |
| 2 | U2 | Scheduler lock and unit ledger writes | none | 5 | 4 | 20 | none filed |
| 3 | U3 | Release channel, pin, promote, rollback, engine swap | none | 5 | 4 | 20 | #3469 |
| 4 | U4 | Main-red episodes, revert and deploy block | none | 5 | 4 | 20 | none filed |
| 5 | U5 | Land queue requests | none | 4 | 4 | 16 | none filed |
| 6 | U6 | Queue, park, recut and self-fix chain | unit-lifecycle covers stage exits only | 4 | 4 | 16 | #3471 |
| 7 | U7 | Stage-label external effects | github-stage-labels covers the graph only | 4 | 4 | 16 | #3472 |
| 8 | U8 | Coordination effect intents | none | 3 | 5 | 15 | none filed |
| 9 | U9 | Quota holds and budget ledger | none | 4 | 3 | 12 | #3470 |
| - | M1 | Unit ledger stage graph | unit-lifecycle `lifecycle.cfg` | 5 | 3 | 15 | covered |
| - | M2 | Merge lane passes | unit-lifecycle `merge-flock.cfg` | 5 | 3 | 15 | covered |
| - | M3 | Waiting and parked stages | unit-lifecycle `waiting-*.cfg` | 4 | 3 | 12 | covered, gaps in #2025 |
| - | M4 | Issue stage-label graph and stale write | github-stage-labels | 4 | 3 | 12 | covered |
| - | M5 | Implement-unit claim, one ticket and two ticks | dispatch-claim | 5 | 3 | 15 | covered, finding F1 open |

The five seed areas are U1 (#3468), U3 (#3469), U9 (#3470), U6 (#3471) and U7 (#3472). U2, U4, U5 and U8 are outside the seed areas; no modeling issue is filed for them. The three existing models are wired into CI unevenly; that is tracked in #3473 and summarized in the last section.

U2 and U4 rank above some seed rows but are outside the five seed areas. No modeling issue is filed for them yet; that is a deliberate deferral until the five seed models (#3468 to #3472) are under way. U5 and U8 are the same.

## Unmodeled machines

### U1. Dispatch claim, lease and feeder paths (#3468)

- State: one claim record per ticket under `engine/coord.sh:7` (`COORD_DIR=`), with owner, `expires_at` and `released_at`; lease length `engine/coord.sh:8` (`COORD_LEASE_SECONDS=`). Around it, the worker ledger entry `engine/mac-autopilot/scheduler.d/dispatch.sh:746` (`.workers += [$w]`) and the feeder variables set by `engine/issue-pipeline.sh:127` (`PIPELINE_CLAIM_KEY="$key"`).
- Writers: `engine/coord.sh:229` (`coord_acquire() {`), `engine/coord.sh:420` (`coord_renew() {`), `engine/coord.sh:467` (`coord_release() {`), `engine/coord.sh:169` (`_coord_expire_locked() {`) (reached from read, acquire, renew and the sweep `engine/coord.sh:632` (`coord_reap_expired() {`)), and the batch pair `engine/coord.sh:339` (`coord_acquire_many() {`) and `engine/coord.sh:360` (`coord_release_many() {`). Callers: scheduler dispatch `engine/mac-autopilot/scheduler.d/dispatch.sh:288` (`if coord_acquire "$claim_key" "$claim_owner" scheduler-worker`) and `engine/mac-autopilot/scheduler.d/dispatch.sh:646` (`if coord_acquire "$claim_key" "$claim_owner" scheduler-worker`); feeder `engine/issue-pipeline.sh:115` (`pipeline_claim_begin() {`), `engine/issue-pipeline.sh:156` (`pipeline_batch_claim_acquire() {`), `engine/issue-pipeline.sh:145` (`pipeline_claim_keep() {`), fast lane `engine/issue-pipeline.sh:2082` (`coord_acquire_feeder "$claim_key"`); issue upsert `engine/pipeline-issue-upsert.sh:97` (`coord_acquire "$issue_claim_key"`).
- Events: acquire (free or expired to held), renew, release, lease expiry (`release_reason` `lease-expired`), sweep prune of old released claims, batch rollback on a held member, worker death and requeue by `engine/mac-autopilot/scheduler.d/harvest-workers.sh:562` (`recover_orphans() {`), and a claim lost after launch `engine/mac-autopilot/scheduler.d/dispatch.sh:724` (`if ! coord_renew "$claim_key" "$claim_owner" "$pid" "$pid_started"; then`).
- Mode: `ZF_COORD` defaults to off (`engine/config.sh:210` (`[[ -n "${ZF_COORD+x}" ]] || ZF_COORD=off`)), and then `coord-off.sh` is sourced (`engine/config.sh:219` (`source "$ZF_ENGINE_DIR/coord-off.sh"`), `engine/mac-autopilot/scheduler.sh:395` (`if [[ "${ZF_COORD:-off}" == on ]]; then`)) in which every acquire succeeds (`engine/coord-off.sh:28` (`coord_acquire() { return 0; }`)). `coord.sh` is loaded only when `ZF_COORD` is `on` (`engine/config.sh:213` (`source "$ZF_ENGINE_DIR/coord.sh"`)); there `engine/coord.sh:153` (`coord_remote_enabled() {`) routes acquire through shared claim refs (`engine/coord.sh:238` (`if coord_remote_enabled; then`), `engine/coord-remote.sh:356` (`_coord_remote_acquire() {`)) and the local flock-and-rename path (`engine/coord.sh:284` (`_coord_paths "$key" || return 2`)) is not taken. That local path is what the dispatch-claim replay exercises by sourcing the file directly (`engine/formal/dispatch-claim/replay.test.sh:22` (`source "$AGENT_DIR/coord.sh"`)). Which setting a live host runs is host configuration and was not read. With the setting off, the claim step is absent, the shape of the model config `engine/formal/dispatch-claim/no-claim.cfg:6` (`UseClaim = FALSE`), although the live-worker and open-PR checks remain.
- Guards in the local path (the one the replay exercises): per-key flock plus atomic replace in `engine/coord.sh:137` (`_coord_write_locked() {`); release and renew are conditional on the owner (`engine/coord.sh:555` (`coord_assert_owned() {`) is the fresh-owner re-check used after acquire); an expired lease is not revived, stated at `engine/coord.sh:420` (`coord_renew() {`); live-worker checks before and after acquire (`engine/coord.sh:69` (`coord_issue_live_worker() {`), `engine/mac-autopilot/scheduler.d/harvest-workers.sh:633` (`coord_scheduler_live_worker() {`)); expiry stops the owner first through `engine/mac-autopilot/scheduler.d/harvest-workers.sh:659` (`coord_on_expire() {`), which the expire path calls at `engine/coord.sh:195` (`if declare -F coord_on_expire`); the feeder sweeps expiry each run `engine/issue-pipeline.sh:308` (`coord_reap_expired ||`).
- Model: dispatch-claim covers one ticket, two ticks, two workers, and a claim that never expires (`engine/formal/dispatch-claim/README.md:50` (`Verified: one ticket, two ticks`)). Lease expiry and renewal, the feeder path, batch claims, intake unit creation, PR-lane dispatch and in-tick census staleness are listed there as not verified. Coverage of these paths: none.
- Open finding, still present in the code on this commit (the replay still expects the guard to be missing and passes): F1 (`engine/formal/dispatch-claim/README.md:42` (`## Finding F1`)). The open-PR guard in dispatch is skipped for a refill tick (`engine/mac-autopilot/scheduler.d/dispatch.sh:610` (`&& "${TICK_DISPATCH_LOCAL_REFILL:-false}" != true ]]; then`)).
- Rank: harm 5 (duplicate workers and PRs; incident 2026-10-24 per the README), reach 5 (expiry, renewal and crash windows need real clocks and concurrent processes).

### U2. Scheduler lock and unit ledger writes (no modeling issue filed)

- State: the lock directory `engine/mac-autopilot/scheduler.d/locks-views.sh:67` (`scheduler_lock_try() {`) (files `pid`, `start`, `holder-phase` inside it) and the ledger `units.json` named by `engine/state/scheduling-policy.json:9` (`"ledger": ".scratch-supervisor/autopi/units.json"`), with the worker ledger `workers.json`.
- Writers: `engine/mac-autopilot/scheduler.d/units.sh:115` (`set_unit() {`), `engine/mac-autopilot/scheduler.d/units.sh:136` (`units_update() {`), the queued batch writer `dep_q_flush` (U6), worker-ledger writes `engine/mac-autopilot/scheduler.d/dispatch.sh:746` (`.workers += [$w]`), and the 24 sites in 12 files that write `.stage="parked"` (counted with grep over non-test files in `engine/mac-autopilot` and `engine/lib.d`).
- Events: lock take, lock reclaim from a dead or reused pid, row update, row missing (`engine/mac-autopilot/scheduler.d/units.sh:115` (`ledger-write-missed`)), stage transition.
- Guards: mkdir lock with pid read-back (`engine/mac-autopilot/scheduler.d/locks-views.sh:84` (`a rival that wrote its own pid`)) and a start-ticks check for pid reuse (`engine/mac-autopilot/scheduler.d/locks-views.sh:9` (`scheduler_lock_pid_reused() {`)); a separate shape check (callers not traced) (`engine/mac-autopilot/scheduler.d/locks-views.sh:297` (`state_schema_ok() {`): unique ids, a string stage, worker pids); harvest compare-and-set (`engine/mac-autopilot/scheduler.d/units.sh:119` (`harvest_unit_cas_check "$1"`)). Every write goes through `engine/mac-autopilot/scheduler.d/reports.sh:6` (`write_state() {`), which refuses a ledger that is not one document, has duplicate ids or a missing stage, or drops an id that is not archived, and which calls `engine/mac-autopilot/scheduler.d/unit-transition-log.sh:52` (`unit_transition_log_pair() {`) to check each stage change against the policy edges, escalations and initial stages (`engine/mac-autopilot/scheduler.d/unit-transition-log.sh:40` (`unit_transition_declared() {`)). By default an undeclared edge is only logged (`engine/mac-autopilot/scheduler.d/unit-transition-log.sh:53` (`mode="${UNIT_TRANSITION_MODE:-log}"`)); `enforce` mode refuses it (`engine/mac-autopilot/scheduler.d/unit-transition-log.sh:63` (`unit-transition refused unit=$id from=$from to=$to caller=$caller" ||`)). `set_unit` itself does not consult the table. The drift test compares the model's edge block with the policy file, not writes with the table.
- Model: unit-lifecycle models the stage graph and row uniqueness (M1) and the merge-lane lock (M2). The scheduler lock itself, including its reclaim path `engine/mac-autopilot/scheduler.d/locks-views.sh:80` (`rm -rf -- "$SCHED_LOCK"`), is not modeled. Unverified: whether two waiters can both pass the stale check and each believe they own the new directory; the pid read-back above is the only guard visible on that path.
- Rank: harm 5 (ledger corruption or a double pass), reach 4 (needs two scheduler processes racing around a stale lock).

### U3. Release channel, pin, promote, rollback and engine swap (#3469)

- State: the shared channel record on git ref `engine/release/channel.sh:5` (`channel_ref=refs/engine/release-channels`) (`channels.stable`, `channels.candidate`, `history`); the host pin file written by `engine/engine-pin.sh:81` (`write_pin() {`); the pin config snapshot directory written by `tools/pin-vecta.sh:174` (`persist_engine_pin_state() {`); the live engine link, flipped forward at `engine/pin-build.sh:480` (`mv -Tf -- "$home/.engine-live.$$" "$home/engine-live"`) and flipped back by two rollback swaps, at `engine/engine-sync.sh:74` (`mv -Tf -- "$temp_link" "$live_link"`) (inside `engine_sync_rollback`) and at `tools/auto-pin.sh:320` (`engine-live.rollback`) (inside `auto_pin_model_guard`); the failed-version marker `engine/engine-sync.sh:190` (`engine_failed_marker() {`) and the swap history read by `engine/engine-sync.sh:209` (`engine_version_was_live() {`).
- Writers: `engine/release/channel.sh:293` (`channel_promote() {`) and `engine/release/channel.sh:304` (`channel_rollback() {`) (both reached only from the command line, `engine/release/channel.sh:347` (`channel_promote "$2" "$3" "$4"`); grep finds no other caller in `engine/` or `tools/`); the pin tool, run from `tools/auto-pin.sh:254` (`bash tools/pin-vecta.sh "$next" "$pin_snapshot" --engine-pin`) and from `tools/pin-fail-triage.sh:84` (`bash tools/pin-vecta.sh`); `engine/engine-sync.sh:9` (`engine_sync_rollback() {`); `tools/auto-pin.sh:142` (`auto_pin_pass() {`); `tools/auto-pin.sh:314` (`auto_pin_model_guard() {`); `tools/auto-pin.sh:329` (`auto_pin_converge_external_pin() {`); the product-side rollback `engine/release/rollback.sh:21` (`release_run_rollback() {`).
- Events: promote and rollback history entries (`engine/release/channel.sh:237` (`channel_event() {`)), pin build, check and preflight steps (`tools/pin-vecta.sh:420` (`run_bounded_step() {`), run under `tools/pin-vecta.sh:427` (`systemd-run --user --scope`)), the eval-on-pin gate (`engine/engine-sync.sh:360` (`engine_eval_on_pin() {`)), swap, canary rollback, failed marker.
- Guards: channel writes take a local flock (`engine/release/channel.sh:71` (`channel_lock_acquire() {`)) and push with a git compare-and-set (`engine/release/channel.sh:220` (`--force-with-lease="$channel_ref:$expected"`) inside `engine/release/channel.sh:211` (`channel_write() {`)); the record is validated on every event (`engine/release/channel.sh:44` (`channel_record_valid() {`): contiguous history ids, a rollback must name an earlier id); a rollback target is the recorded prior SHA of a promote (`engine/release/channel.sh:312` (`rollback promotion has no recorded prior SHA`)); promote checks only channel name, SHA format and a reason (`engine/release/channel.sh:296` (`requires a full engine SHA`)), so "the pinned SHA passed its candidate checks" is enforced by the pin tool's preflight, not by the channel. Pin writes are tmp-and-rename (`engine/engine-pin.sh:81` (`write_pin() {`)) with a create-if-absent variant (`engine/engine-pin.sh:96` (`if ! ln -- "$tmp" "$pin_file"`)). `tools/pin-vecta.sh` contains no flock; the single-instance guard is in the auto-pin caller (`tools/auto-pin.sh:359` (`flock -n 8`)), the second caller omits `--engine-pin` (what the tool writes in that mode was not read) and its only flock guards an alert marker file.
- Model: none. No file under `engine/formal` names the channel, pin, auto-pin or engine-live code.
- Test reach: a changed `engine/release/channel.sh` or `tools/pin-vecta.sh` selects no formal test (see the selector check at the end).
- Rank: harm 5 (wrong SHA live), reach 4 (cross-process interleavings between the timer, the triage script and an operator).

### U4. Main-red episodes, revert and deploy block (no modeling issue filed)

- State: the episode log `engine/lib.d/main-red.sh:6` (`echo "$QUARANTINE_DIR/main-ci-red-episodes.jsonl"`) (events `open`, scope, `lift`); the deploy-blocked marker read by `engine/lib.d/main-red.sh:464` (`deploy_is_blocked() {`); the revert hold file read by `engine/lib.d/main-red.sh:766` (`main_red_revert_claim_holder() {`); the revert tool's state files, first `tools/main-red-revert.sh:11` (`state=$home/main-red-revert.last`), and its stop file `tools/main-red-revert.sh:10` (`[[ -e $home/main-red-revert.stop ]]`).
- Writers: `engine/lib.d/main-red.sh:68` (`main_ci_red_episode_append_open() {`), `engine/lib.d/main-red.sh:104` (`main_ci_red_episode_append_lift() {`), `engine/lib.d/main-red.sh:749` (`main_red_open_revert_pr() {`), `engine/lib.d/main-red.sh:538` (`main_merge_clear() {`), `tools/main-red-revert.sh`, and `engine/deploy-culprit.sh:133` (`open_deploy_revert_pr() {`).
- Events: main goes red (episode opens), scope extends, a full run on the exact tip turns green (episode lifts), revert PR opens, a deploy is blocked for one SHA, a hold expires, the stop file appears.
- Guards: a quarantine lifts only after a complete run for the exact tip (`engine/lib.d/main-red.sh:20` (`# A main-red quarantine lifts only after`)); the deploy block covers only the exact failed SHA (`engine/lib.d/main-red.sh:474` (`[ "$blocked_sha" = "$candidate_sha" ]`)); revert hold with a time limit (`engine/lib.d/main-red.sh:767` (`hold_secs=${ZF_MAIN_RED_REVERT_HOLD_SECS:-7200}`)); locked prune of the log (`engine/lib.d/main-red.sh:15` (`main_ci_red_episode_prune_locked() {`)). A replay script exists (`engine/main-ci-red-replay.mjs`), which is a test aid, not a model.
- Model: none. `WaitingStates.tla` names the parked reasons `engine/formal/unit-lifecycle/WaitingStates.tla:144` (`"parked/main-red"`) but not the episode log, the revert or the deploy block. Test reach: changes to `engine/lib.d/main-red.sh` select no formal test.
- Rank: harm 5 (a wrong revert lands on main), reach 4 (needs main CI timing, concurrent revert attempts and hold expiry).

### U5. Land queue requests (no modeling issue filed)

- State: the request file's `state` under `engine/land-queue.sh:12` (`QUEUE_DIR="${ZF_LAND_QUEUE_DIR:-$AGENT_HOME/land-queue}"`); values `queued`, `running`, `direct-pending-push` (`engine/land-queue.sh:746` (`.state == "direct-pending-push"`)), `landed`, `failed`, `cancelled`, `pr-opened` (the terminal set is spelled out at `engine/land-queue.sh:67` (`elif ($state == "landed" or $state == "failed"`)), plus `retry_after_epoch` and `batch_owner`.
- Writers: `engine/land-queue.sh:53` (`queue_update_request() {`) is the common state writer, called from `engine/land-queue.sh:1641` (`queue_run() {`), `engine/land-queue.sh:1825` (`queue_recover() {`) and `engine/land-queue.sh:742` (`queue_direct_cancel() {`). Three inline jq writes bypass it: `engine/land-queue.sh:726` (`'.state="landed" | .landed_sha=$head`) (landed), `engine/land-queue.sh:1393` (`'.state="queued" | .updated_epoch=$now | .reason=$reason`) and `engine/land-queue.sh:1473` (`| .state="queued" | .head_sha=$head`) (back to `queued`, the latter inside `engine/land-queue.sh:1483` (`queue_requeue_failed_transient() {`), which is reached only from the command line at `engine/land-queue.sh:2023` (`queue_requeue_failed_transient "$2" "${3:-600}"`)). Requests are created by `engine/land-queue.sh:552` (`queue_enqueue() {`) and `engine/land-queue.sh:628` (`queue_direct_reserve() {`).
- Events: enqueue, run, land, fail, transient retry (`engine/land-queue.sh:1352` (`queue_retry_transient_lander_failure() {`)), cancel, open a PR after a lane refusal (`engine/land-queue.sh:1522` (`queue_open_pr_after_lane_refusal() {`)), recovery of a dead owner (`engine/land-queue.sh:1092` (`queue_register_dead_hand_owner() {`)), interrupted rebase recovery (`engine/land-queue.sh:788` (`queue_recover_interrupted_rebase() {`)).
- Guards: a non-blocking flock per request (`engine/land-queue.sh:1421` (`flock -n "$request_fd"`)) plus a state precondition at run time (`engine/land-queue.sh:1649` (`== queued ]] || return 0`)); atomic tmp-and-rename in the writer (the writer itself takes no lock); lander process identity check (`engine/land-queue.sh:1016` (`queue_lander_process_matches() {`)); the land lane claim is asserted by the direct-main lander (`engine/land-direct-main-lane.sh:52` (`coord_assert_owned lane-land "$LAND_COORD_LANE_OWNER"`)).
- Model: none; the unit-lifecycle merge-lane model covers the scheduler's merge lane, and its README puts `engine_batch_land` and the merge command's second lock out of scope. Test reach: a changed `engine/land-queue.sh` selects no formal test.
- Rank: harm 4 (direct-to-main landings), reach 4 (recovery of dead owners and lander crashes).

### U6. Queue, park, recut and self-fix chain (#3471)

- State: the unit's `stage` values `blocked-external` and `parked` with `parked_reason`, `unpark_condition`, `dep_wait_delivery` and `blocked_on`; `self_fix_pending` and `self_check_fixes`; the issue state's `recut_rounds`; the in-memory write queue `DEP_Q_IDS`, `DEP_Q_EXPRS` and `DEP_ROWS_TOUCHED` (`engine/mac-autopilot/scheduler.d/dependencies.sh:289` (`dep_q_enqueue() {`)).
- Writers: `engine/mac-autopilot/scheduler.d/dependencies.sh:10` (`park_blocked() {`), `engine/mac-autopilot/scheduler.d/dependencies.sh:296` (`dep_q_flush() {`), `engine/mac-autopilot/scheduler.d/dependencies.sh:625` (`dep_dead_sweep() {`), `engine/mac-autopilot/scheduler.d/dependencies.sh:643` (`dep_dead_unpark() {`), `engine/mac-autopilot/scheduler.d/park-label-sweep.sh:50` (`park_label_sweep() {`), `engine/mac-autopilot/scheduler.d/units.sh:286` (`park_fields() {`) and the 24 park sites counted in U2, `engine/lib.d/recut.sh:455` (`route_to_recut() {`), `engine/lib.d/recut.sh:496` (`recut_loop_hold() {`), `engine/mac-autopilot/scheduler.d/self-check.sh:349` (`self_check_harvest() {`), `engine/mac-autopilot/scheduler.d/self-check.sh:387` (`self_fix_dispatch() {`), `engine/mac-autopilot/scheduler.d/stop-loss.sh:697` (`repair_breaker() {`), and the supervisor ruling writer `engine/lib.d/hold-rule.sh:99` (`hold_rule_apply() {`).
- Events: a dependency is declared, delivered, closed or found dead; a park with a reason; an unpark condition met; a queue flush; a recut route; a self-check red; a self-fix dispatch; two repair runs with no push; a supervisor ruling on a hold.
- Guards, by rule named in #3471:
  - A queued dependency is flushed at most once: the queue is copied and cleared before the write (`engine/mac-autopilot/scheduler.d/dependencies.sh:301` (`DEP_Q_IDS=(); DEP_Q_EXPRS=()`)), a second stage write to one unit flushes first (`engine/mac-autopilot/scheduler.d/dependencies.sh:291` (`if [[ -n "${DEP_ROWS_TOUCHED[$1]:-}" ]]; then dep_q_flush; fi`)), and a refused batch is replayed one write at a time (`engine/mac-autopilot/scheduler.d/dependencies.sh:316` (`replaying ${#ids[@]} writes one by one`)).
  - A parked unit has a releasing event: the park classes and unpark conditions live in `engine/mac-autopilot/scheduler.d/park-label-sweep.sh:29` (`park_sweep_class() {`); some parks are known not to have one (see M3).
  - Recut and self-fix retries are bounded: recut by `engine/lib.d/recut.sh:490` (`(( rounds + 1 >= ${RECUT_LOOP_LIMIT:-3} ))`) and a refusal when children exist (`engine/lib.d/recut.sh:458` (`already has recut_children`)); self-fix by `engine/mac-autopilot/scheduler.d/self-check.sh:382` (`if (( fixes < 2 ))`); repair by `engine/mac-autopilot/scheduler.d/stop-loss.sh:696` (`REPAIR_BREAKER_RUNS="${REPAIR_BREAKER_RUNS:-2}"`).
  - Hold rulings require the repository owner (`engine/lib.d/hold-rule.sh:59` (`ruling author is not the repository owner`)).
- Model: unit-lifecycle's `WaitingStates.tla` bounds exits per wait reason (M3). It does not model the commands above or their side effects. A case-insensitive grep of that model for quota, codex, provider, budget, exhaust, credit and unavailab finds no provider-quota reason; the nearest names are `engine/formal/unit-lifecycle/WaitingStates.tla:158` (`"parked/supervisor-budget"`) and `engine/formal/unit-lifecycle/WaitingStates.tla:159` (`"parked/supervisor-cap-exhausted"`), which are supervisor arbitration caps. Its `held/*` and `queue/*` reasons are claim, path, state and queue lookups. Coverage of the command chain: none.
- Test reach: `engine/lib.d/hold-rule.sh` selects no formal test; `engine/mac-autopilot/scheduler.d/dependencies.sh` selects only the unit-lifecycle model test.
- Rank: harm 4 (a stuck or duplicated unit), reach 4 (needs several scheduler ticks and ledger interleavings).

### U7. Stage-label external effects (#3472)

- State: the GitHub labels of an issue (`engine/lib.sh:183` (`ALL_STATE_LABELS=(`) plus `on-hold` and `tracker`) against the local snapshot `engine/lib.d/issue-state.sh:77` (`state_file() {`) (`state`, `hold`), plus whether the issue is open.
- Writers: `engine/lib.d/issue-state.sh:669` (`issue_transition() (`) is the one shared writer; also `engine/lib.d/issue-state.sh:910` (`issue_reconcile_closed_state() {`), `engine/lib.d/holds.sh:48` (`hold_issue() {`), `engine/lib.d/issue-state.sh:995` (`state_requeue() {`) and `engine/lib.d/issue-state.sh:24` (`ensure_state_labels() {`). Human label edits on GitHub are an out-of-band writer.
- Events: a transition with a reason, a label write, a failed label write, a reopen in one PATCH (`engine/lib.d/issue-state.sh:871` (`write_kind="open and label write"`)), close reconciliation, cache-versus-label drift (`engine/lib.d/issue-state.sh:744` (`state drift #$n cached=$from label=$live_from`)).
- Guards: the per-issue flock `engine/lib.d/issue-state.sh:83` (`state_lock_take() {`) is taken at `engine/lib.d/issue-state.sh:697` (`state_lock_take "$n" transition_lock_fd`) before the state read `engine/lib.d/issue-state.sh:700` (`before="$(state_read "$n")"`); the transition table check `engine/lib.d/issue-state.sh:497` (`issue_transition_allowed() {`) with the table at `engine/lib.sh:208` (`declare -gA ISSUE_TRANSITION_TABLE=(`); an expected-hold compare-and-set (`engine/lib.d/issue-state.sh:702` (`hold for #$n changed before release`)); local rollback when the label write fails (`engine/lib.d/issue-state.sh:898` (`issue_transition_rollback_snapshot "$n" "$f" "$before" "$had_state" "$task_state_snapshot"`)); drift is reconciled only on the refusal path.
- Model: github-stage-labels covers the transition graph and a stale read under the lock (M4). Its README excludes failed or retried GitHub writes, human edits, issue closure and reason-specific guards (`engine/formal/github-stage-labels/README.md:11` (`The race model allows one candidate transition`)); that exclusion is exactly this row.
- Rank: harm 4 (an issue stuck in two stages or none), reach 4 (needs partial GitHub failures and human edits).

### U8. Coordination effect intents (no modeling issue filed)

- State: `intents[<key>].state` (`pending`, `complete`, `unknown`) inside the claim record, with class `once` or `idempotent` (`engine/coord/effects.sh:86` (`merge|push|revert) class=idempotent ;;`), `engine/coord/effects.sh:87` (`deploy|mail|comment) class=once ;;`)).
- Writers: `engine/coord/effects.sh:81` (`effect_begin() {`), `engine/coord/effects.sh:119` (`effect_complete() {`), `engine/coord/effects.sh:143` (`effect_unknown() {`), `engine/coord/effects.sh:158` (`effect_reconcile() {`), through `engine/coord/effects.sh:3` (`_effect_write_intent() {`). Users: the merge call `engine/lib.d/merge-lane.sh:143` (`effect_run "$effect_claim" "$effect_key" merge -- guarded_write land_merge_pr`) and the comment call `engine/pipeline-issue-upsert.sh:149` (`effect_run "$comment_claim" "$comment_key" comment`). The effects file is loaded only when `ZF_COORD` is `on` (`engine/config.sh:215` (`source "$ZF_ENGINE_DIR/coord/effects.sh"`)); with the default off, `coord-off.sh` runs the command with no record (`engine/coord-off.sh:63` (`effect_begin() { return 0; }`), `engine/coord-off.sh:73` (`effect_run() {`)).
- Events: begin, complete, mark unknown after an ambiguous result, reconcile, and an operator clear (documented in `engine/coord/README.md`).
- Guards: the owner must hold the claim (`engine/coord/effects.sh:105` (`record="$(coord_assert_owned "$claim" "$owner")" || return $?`)); a repeated key returns the recorded state instead of running again (`engine/coord/effects.sh:108` (`EFFECT_STATE="$(jq -r --arg key "$effect_key"`)); writes pass the expected prior state (`engine/coord/effects.sh:116` (`_effect_write_intent "$claim" "$owner" "$effect_key" "$intent" absent`)).
- Model: none. `engine/coord/sim/` is a simulator used by the coordination tests, not a TLC model.
- Rank: harm 3 (a duplicated once-only effect, only when coordination is on), reach 5 (needs a crash between the effect and its record).

### U9. Quota holds and budget ledger (#3470)

- State: one epoch marker per provider from `engine/lib.d/codex-budget.sh:304` (`_quota_marker_file() {`), its `.alerted` companion `engine/lib.d/codex-budget.sh:504` (`provider_quota_alert_marker_file() {`), a per-model capacity marker `engine/lib.d/codex-budget.sh:274` (`codex_model_capacity_marker_file() {`), the account hold read by `engine/lib.d/codex-budget.sh:376` (`codex_unavailable_until() {`), the reservations file edited in `engine/lib.d/codex-budget.sh:260` (`codex_budget_release() {`), and the daily spend log `engine/lib.d/spend-budget.sh:2` (`spend_file_for_day() {`).
- Writers: `engine/lib.d/codex-budget.sh:558` (`note_provider_quota_exhausted() {`) (under the provider flock, written at `engine/lib.d/codex-budget.sh:573` (`provider_quota_write_until "$provider" "$until" || {`)), `engine/lib.d/codex-budget.sh:534` (`provider_quota_recovered() {`), `engine/lib.d/codex-budget.sh:291` (`codex_model_capacity_hold() {`) (no lock; tmp-and-rename), `engine/lib.d/codex-budget.sh:165` (`codex_budget_reserve() {`), `engine/lib.d/codex-budget.sh:235` (`codex_budget_adopt() {`), `engine/lib.d/codex-budget.sh:260` (`codex_budget_release() {`), and an unlocked append in `engine/lib.d/spend-budget.sh:183` (`record_premium_spend() {`). The account hold is written by head only (`engine/lib.d/codex-budget.sh:374` (`# codex_unavailable -> exit 0 while head`)).
- Events: a provider refuses on quota (hold until the stated reset, or until a fixed backoff: `engine/lib.d/codex-budget.sh:569` (`until=$(( now + PREMIUM_QUOTA_BACKOFF_SECONDS ))`)), a real non-refused result clears the hold only when the alert marker exists (`engine/lib.d/codex-budget.sh:541` (`if [ -f "$alert_marker" ]; then`)), the clock passes the marker (`engine/lib.d/codex-budget.sh:363` (`[ "$now" -lt "$until" ] && return 0`)), reserve, adopt, release, an attempt refunded on a quota refusal (`engine/lib.d/codex-budget.sh:592` (`state_unbump_attempts "$n"`)).
- Guards: provider flock on write (`engine/lib.d/codex-budget.sh:511` (`provider_quota_lock_file() {`)); readers take no lock (`engine/lib.d/codex-budget.sh:351` (`provider_quota_exhausted() {`)); an unparsable reset falls back to the fixed backoff and never to a longer guess (the comment before `engine/lib.d/codex-budget.sh:333` (`parse_quota_reset_epoch() {`)); a model capacity hold makes reserve return 75 (`engine/lib.d/codex-budget.sh:175` (`model capacity hold active for`)).
- Model: none. Test reach: a changed `engine/lib.d/codex-budget.sh` selects no formal test. #3470 says WaitingStates lists quota as a wait reason; a case-insensitive grep of the model at this commit finds no provider-quota reason (see U6).
- Rank: harm 4 (dispatch into a held provider, or a hold with no exit stalls the lane), reach 3 (a marker file and a clock are easy to stage; races between markers and the ledger are not).

## Machines covered by an existing model

### M1. Unit ledger stage graph

- State: the `stage` of each row in `units.json`; the graph is `engine/state/scheduling-policy.json:5` (`"state_machine": {`); terminal stages `engine/lib.d/dispatch-gates.sh:401` (`SCHEDULER_UNIT_TERMINAL_STAGES=`). Writers, events and guards: see U2.
- Model: `UnitLifecycle.tla`, invariants `engine/formal/unit-lifecycle/UnitLifecycle.tla:99` (`ExactlyOneStage ==`) and `engine/formal/unit-lifecycle/UnitLifecycle.tla:102` (`WayOut ==`); config `engine/formal/unit-lifecycle/lifecycle.cfg:3` (`INVARIANT WayOut`). The edge block is generated and checked for drift by `gen-edges.sh` and `table-drift.test.sh`.

### M2. Merge lane passes

- State: the lane lock taken at `engine/lib.d/merge-lane.sh:293` (`acquire_merge_lock() {`) together with the coordination lane claim (`engine/lib.d/merge-lane.sh:307` (`coord_lane_acquire merge "$MERGE_LANE_OWNER" "$wait_seconds"`)); the scheduler callers `engine/mac-autopilot/scheduler.d/merge-lane.sh:175` (`run_merge_lane() {`) and `engine/mac-autopilot/scheduler.d/merge-lane.sh:288` (`run_merge_lane_pass() {`).
- Model: `MergeLane.tla`, invariant `engine/formal/unit-lifecycle/MergeLane.tla:17` (`OnePass ==`); `engine/formal/unit-lifecycle/merge-flock.cfg:3` (`CONSTANT UseLock = TRUE`) passes and `engine/formal/unit-lifecycle/merge-no-lock.cfg:3` (`CONSTANT UseLock = FALSE`) is the expected failure. Outside the model: `engine_batch_land` and the merge command's second lock (`engine/formal/unit-lifecycle/README.md:53` (`The replay covers the three`)).

### M3. Waiting and parked stages

- State: the 24 park sites counted in U2 and the waiting fields listed in the unit-lifecycle README.
- Model: `WaitingStates.tla`, `engine/formal/unit-lifecycle/WaitingStates.tla:415` (`BoundedExit ==`) and `engine/formal/unit-lifecycle/WaitingStates.tla:429` (`NoUnexpectedGaps ==`); `engine/formal/unit-lifecycle/waiting-all.cfg:3` (`INVARIANT BoundedExit`) is expected to fail on the known gaps (#2025). Two gaps are named in the README: a hard-token park can stay parked, and a legacy supervisor park lacks the event the 24-hour sweep needs. Bounded exit within three modeled transitions is not a proof that real executions finish.

### M4. Issue stage-label graph and stale write

- State, writers and guards: see U7.
- Model: `GitHubStageLabels.tla`, `engine/formal/github-stage-labels/GitHubStageLabels.tla:255` (`OneStageLabel ==`), `engine/formal/github-stage-labels/GitHubStageLabels.tla:256` (`EveryStageHasExit ==`), `engine/formal/github-stage-labels/GitHubStageLabels.tla:257` (`NoStaleWrite ==`); configs `serialized` and `deployed-close` pass and `stale-read` is the expected failure (the writer lock is the constant `engine/formal/github-stage-labels/GitHubStageLabels.tla:197` (`CONSTANTS IssueTarget, UnitTarget, UseWriterLock`)). Its replay also runs a stale unit-loop target against the real writer (per the README), but the lock-before-read check is a source grep (`engine/formal/github-stage-labels/replay.test.sh:12` (`lock_line="$(grep -nF`)), so that one pins wording.

### M5. Implement-unit claim, one ticket and two ticks

- State, writers and guards: see U1.
- Model: `DispatchClaim.tla`, `engine/formal/dispatch-claim/DispatchClaim.tla:82` (`OneImplementUnit ==`). Configs `no-claim`, `ledger-lag-1024` and `refill-gap` are expected failures; `fixed` passes but is not implemented in product code. The replay expects the guard to be missing on refill: `engine/formal/dispatch-claim/verify.test.sh:7` (`refill-pr-guard: LAUNCHED`).

## CI wiring of the three models (#3473)

Snapshot at the commit before #3473 landed: dispatch-claim and github-stage-labels now have a TLC test and an `engine/related-tests.d` entry, and `engine/formal-wiring-lint.mjs` refuses a model dir without both. The rows below show the state this PR fixed.

How each model reached CI at that commit. PR and most push runs select suites with `.github/workflows/engine-tests.yml:134` (`node engine/focused-test-paths.mjs --range`); the full suite runs only on a manual dispatch, when no verified base is found, or when a selection file changed (`.github/workflows/engine-tests.yml:115` (`full_suite=true`)).

| Model | Test that runs TLC | TLC in CI | Selected by | Evidence |
|---|---|---|---|---|
| dispatch-claim | none; `verify.test.sh` runs the replay only | no | `dispatch.sh` and `coord.sh` select `replay.test.sh` | `engine/formal/dispatch-claim/README.md:6` (`CI runs `bash engine/formal/dispatch-claim/verify.test.sh``); mapping `engine/related-tests.d/roadmap-path-check.json:5` (`engine/formal/dispatch-claim/replay.test.sh`); README names TLC 1.8.0 (`engine/formal/dispatch-claim/README.md:17` (`tla2tools.jar v1.8.0`)) while the other models and the workflow pin 1.7.4 |
| github-stage-labels | `verify.test.sh` runs `verify-model.sh` when `CI=true` | only on a full-suite run | `issue-state.sh` and `lib.sh` select `replay.test.sh`, not `verify.test.sh`; no `engine/related-tests.d` entry names the model | `engine/formal/github-stage-labels/verify.test.sh:9` (`[[ "${CI:-}" != true ]]`); it downloads the jar itself (`engine/formal/github-stage-labels/verify.test.sh:16` (`curl -fsSL --retry 3`)) instead of the workflow cache |
| unit-lifecycle | `verify-model.test.sh` | yes, when selected | `dispatch.sh`, `lib.sh`, `locks-views.sh` and `dependencies.sh` select `verify-model.test.sh` | mapping `engine/related-tests.d/unit-lifecycle.json:5` (`"engine/formal/unit-lifecycle/verify-model.sh": ["engine/formal/unit-lifecycle/verify-model.test.sh"]`); jar cache `engine/formal/unit-lifecycle/verify-model.test.sh:7` (`TLA_JAR_CACHE=`) and workflow cache `.github/workflows/engine-tests.yml:208` (`path: ~/.cache/zenoforge/tla2tools-v1.7.4.jar`) |

Selector check. To see what a source change would select, a one-line change to a copy of the file was written to a commit object off every branch, and `node engine/focused-test-paths.mjs --range <this commit> <probe commit>` was run. Formal tests in the selection:

| Changed file | Formal tests selected |
|---|---|
| `engine/lib.d/issue-state.sh` | `github-stage-labels/replay.test.sh` |
| `engine/lib.sh` | `github-stage-labels/replay.test.sh`, `unit-lifecycle/verify-model.test.sh` |
| `engine/issue-pipeline.sh` | `github-stage-labels/replay.test.sh` |
| `engine/coord.sh` | `dispatch-claim/replay.test.sh` |
| `engine/mac-autopilot/scheduler.d/dispatch.sh` | `dispatch-claim/replay.test.sh`, `unit-lifecycle/verify-model.test.sh` |
| `engine/mac-autopilot/scheduler.d/locks-views.sh` | `unit-lifecycle/replay.test.sh`, `unit-lifecycle/verify-model.test.sh` |
| `engine/mac-autopilot/scheduler.d/dependencies.sh` | `unit-lifecycle/verify-model.test.sh` |
| `engine/release/channel.sh`, `tools/pin-vecta.sh`, `engine/lib.d/codex-budget.sh`, `engine/lib.d/hold-rule.sh`, `engine/land-queue.sh`, `engine/lib.d/main-red.sh` | none |

Reading: a change to the label writer or the claim code runs the replay, which needs no TLC, so a model-breaking change can pass PR CI. The unmodeled rows U2 to U9 have no formal test to select, and new models (#3468 to #3472) land unwired unless #3473 adds the mapping and a landing check.

## Not swept

These were not read for this inventory, so they have no row. They are candidates for the next pass, not claims of safety.

- `engine/hotfix/` (the `hf-*.sh` hotfix lane), `engine/supervisor/`, `engine/eval/`, `engine/night/`, `engine/factory/`.
- The remote coordination path (`engine/coord/renewd.sh`, `engine/coord/checkpoint.sh`, `engine/coord/place.sh`) beyond the effect intents in U8.
- Capacity admission (`engine/execution-admission.sh`), GitHub budget and backoff markers (`engine/lib.d/gh-budget.sh`), batch-state markers (`engine/lib.d/batch-state-marker.sh`), release-station verdict cache (`engine/lib.d/release-station.sh`).
- Advisor, triage and run-state files under `engine/` (for example `engine/advisor-core.sh`), worker wrapper breakers (`engine/bin/worker`), tick guard (`engine/mac-autopilot/scheduler.d/tick-guard.sh`), the merge gate `tools/merge-pr.sh`.
- Durable hold records in `engine/lib.d/holds.sh` beyond the transition path in U7.
- `engine/mac-autopilot/founder_reqs.py:62` (`def stage_of(`) computes a requirement stage ladder from the ledger and labels; it is a read-only projection with no writer, so it has no row.
