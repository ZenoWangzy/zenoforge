#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/dispatch-install-guard"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$fixture/agent"
mkdir -p "$fixture/repo/engine/bin"
git -C "$fixture/repo" init --quiet --initial-branch=main
git -C "$fixture/repo" config user.name Fixture
git -C "$fixture/repo" config user.email fixture@example.invalid
printf 'worker\n' > "$fixture/repo/engine/bin/worker"
git -C "$fixture/repo" add engine/bin/worker
git -C "$fixture/repo" commit --quiet -m fixture
git -C "$fixture/repo" update-ref refs/remotes/origin/main HEAD
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=8 | .implement_cap=8 | .hotfix_lane.supervisor_owned=false' \
  "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[{"id":"fixture-pr","lane":"pr"},{"id":"fixture-dm","lane":"direct-main"}]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
WORKERS="$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
NOW_EPOCH="$(date +%s)"
SCHED_LOCK_HELD=true
DRY_RUN=0
ROOT="$fixture/repo"
SUP="$fixture/supervisor"
A="$fixture/agent"
# A pinned engine resolves its binaries the way a deployed one does; the shim must be this checkout's.
export ZF_ENGINE_DIR="$engine_dir"

fail() { echo "dispatch-install-guard.test.sh: $*" >&2; exit 1; }

build_codex_command() { CODEX_COMMAND=(true); WORKER_STDOUT_REPORT=0; CODEX_MODE=fresh; CODEX_PATH_REASON=fixture; CODEX_SESSION_ID=""; CODEX_USAGE_START='{}'; }
worker_write_guard_env() { :; }
worker_pidfile() { printf '%s\n' "$fixture/worker.pid"; }
coord_unit_key() { printf 'unit:%s\n' "$1"; }
coord_new_owner() { printf 'fixture\n'; }
coord_acquire() { return 0; }
coord_assert_owned() { return 0; }
coord_scheduler_live_worker() { return 1; }
coord_renew() { return 0; }
captured_launch=()
launch_count=0
worker_scope_launch() { launch_count=$((launch_count + 1)); captured_launch=("$@"); WORKER_SCOPE_PID=$$; WORKER_SCOPE_PID_START=1; WORKER_SCOPE_LAUNCHER_PID=$$; [[ -z "${DISPATCH_LOCK_PROBE:-}" ]] || : > "$DISPATCH_LOCK_PROBE"; }
# dispatch() reads WORKER_SCOPE_MODE after the launch; only the live tick's worker_scope_prepare sets it.
WORKER_SCOPE_MODE=''

dispatch_path_word() { # -> the PATH=<...> word of the last worker environment; rc 1 when absent
  local arg
  for arg in "${captured_launch[@]}"; do
    [[ "$arg" == PATH=* ]] && { printf '%s\n' "$arg"; return 0; }
  done
  return 1
}
dispatch_test_policy_word() {
  local arg
  for arg in "${captured_launch[@]}"; do
    [[ "$arg" == ZF_TESTS_CI_ONLY=* ]] && { printf '%s\n' "$arg"; return 0; }
  done
  return 1
}
dispatch_case() { # type provider unit log -> rc 0 = dispatched, path_word set
  local rc=0
  dispatch "$1" codex high "$3" "$4" report.md prompt "" "$ROOT" "" "" "$2" || rc=$?
  (( rc == 0 )) || fail "dispatch $1/$2 returned $rc"
  path_word="$(dispatch_path_word)" || fail "dispatch $1/$2: worker environment carries no PATH"
}

guard_first="PATH=$engine_dir/bin/install-guard:"
dispatch_case implement codex fixture-pr impl-codex.log
[[ "$path_word" == "$guard_first"* ]] || fail "implement/codex: install-guard not first on the worker PATH: $path_word"
[[ "$(dispatch_test_policy_word)" == ZF_TESTS_CI_ONLY=1 ]] || fail 'implement/codex: PR CI-only test policy missing from worker environment'
impl_path_word="$path_word"
dispatch_case implement zcode fixture-pr impl-zcode.log
[[ "$path_word" == "$guard_first"* ]] || fail "implement/zcode: install-guard not first on the worker PATH: $path_word"
[[ "$path_word" == "$impl_path_word" ]] || fail "implement workers of two providers got different PATH words"
dispatch_case implement claude fixture-pr impl-claude.log
[[ "$path_word" == "$guard_first"* ]] || fail "implement/claude: install-guard not first on the worker PATH: $path_word"
echo "ok - implement workers (codex, zcode, claude) get install-guard first on PATH"

dispatch_case repair codex fixture-pr repair-codex.log
[[ "$(dispatch_test_policy_word)" == ZF_TESTS_CI_ONLY=1 ]] || fail 'repair/codex: PR CI-only test policy missing from worker environment'
echo 'ok - repair workers receive the PR CI-only test policy'

dispatch_case review codex fixture-pr review.log
[[ "$path_word" == "$guard_first"* ]] || fail "review: install-guard not first on the worker PATH: $path_word"
[[ "$path_word" == "$impl_path_word" ]] || fail "review worker PATH differs from the implement worker PATH"
dispatch_case rereview codex fixture-pr rereview.log
[[ "$path_word" == "$guard_first"* ]] || fail "rereview: install-guard not first on the worker PATH: $path_word"
echo "ok - review and rereview workers share the same PATH"

mkdir -p "$fixture/resource"
export AUTOPI_RESOURCE_SAMPLE_FILE="$fixture/resource/latest.json"
python3 - "$AUTOPI_RESOURCE_SAMPLE_FILE" <<'PYTEST'
import json, pathlib, sys, time
now = time.time()
data = {'at':now, 'boot':pathlib.Path('/proc/sys/kernel/random/boot_id').read_text().strip(), 'cpu_pct':20,
'scheduler':{'sample_seconds':2,'window_seconds':30,'cpu_urgent_below_pct':85,'cpu_min_pct':90,'cpu_ceiling_pct':97},
'window':{'at':now,'samples':15,'cpu_samples_pct':[80]*15,'mean_cpu_pct':80},
'memory':{'available_mib':200,'reserve_mib':100,'worker_mib':100,'reclaim_first':False,'oom_events':0}}
pathlib.Path(sys.argv[1]).write_text(json.dumps(data))
PYTEST
dispatch_case review codex fixture-pr resource-first.log
resource_before="$launch_count"
if dispatch review codex high fixture-pr resource-second.log report.md prompt "" "$ROOT" "" "" codex; then fail 'same window admitted a second worker beyond memory budget'; fi
[[ "$launch_count" == "$resource_before" ]] || fail 'refused worker reached launch'
unset AUTOPI_RESOURCE_SAMPLE_FILE
printf '%s\n' '{"workers":[]}' > "$WORKERS"

printf '%s\n' '{"workers":[]}' > "$WORKERS"
review_prompt="$fixture/review-contract.md"
printf 'review prompt v1\n' > "$review_prompt"
REVIEW_CONTRACT_MD="$review_prompt"
version_a="$(sha256sum -- "$review_prompt" | cut -d' ' -f1)"
dispatch_case review codex fixture-pr review-v1.log
[[ "$(jq -r '.workers[-1].prompt_version // empty' "$WORKERS")" == "$version_a" ]] \
  || fail 'review worker did not record the effective review prompt version'
printf 'review prompt v2\n' > "$review_prompt"
version_b="$(sha256sum -- "$review_prompt" | cut -d' ' -f1)"
dispatch_case rereview codex fixture-pr rereview-v2.log
[[ "$(jq -r '.workers[-1].prompt_version // empty' "$WORKERS")" == "$version_b" && "$version_a" != "$version_b" ]] \
  || fail 'rereview worker did not record its changed effective review prompt version'
WORKER_DOCS_FILE="$fixture/worker-docs.json"
PRODUCT_LANE_SKILLS="$fixture/product-lane-skills.txt"
printf '{"skipped_docs":["skip-v1"],"on_demand_docs":[],"boundary_selectors":[]}' > "$WORKER_DOCS_FILE"
printf 'skills-v1\n' > "$PRODUCT_LANE_SKILLS"
printf 'project rules v1\n' > "$ROOT/CLAUDE.md"
unset IMPLEMENTATION_PROMPT_VERSION
dispatch_case implement codex fixture-pr implement-prompt-version.log
implementation_version="$(jq -r '.workers[-1].prompt_version // empty' "$WORKERS")"
[[ "$(jq -r '.workers[-1].prompt // empty' "$WORKERS")" == 'engine/mac-autopilot/scheduler.d/dispatch-queue.sh' &&
  "$(jq -r '.workers[-1].prompt_stage // empty' "$WORKERS")" == implement &&
  "$implementation_version" =~ ^[0-9a-f]{64}$ ]] \
  || fail 'implementation worker did not record its prompt builder identity and version'
printf '{"skipped_docs":["skip-v2"],"on_demand_docs":[],"boundary_selectors":[]}' > "$WORKER_DOCS_FILE"
unset IMPLEMENTATION_PROMPT_VERSION
dispatch_case implement codex fixture-pr implement-worker-docs-v2.log
implementation_version_b="$(jq -r '.workers[-1].prompt_version // empty' "$WORKERS")"
[[ "$implementation_version" != "$implementation_version_b" ]] || fail 'worker docs change did not change the implementation prompt version'
printf 'project rules v2\n' > "$ROOT/CLAUDE.md"
unset IMPLEMENTATION_PROMPT_VERSION
dispatch_case implement codex fixture-pr implement-project-rules-v2.log
implementation_version_c="$(jq -r '.workers[-1].prompt_version // empty' "$WORKERS")"
[[ "$implementation_version_b" != "$implementation_version_c" ]] || fail 'project instructions change did not change the implementation prompt version'
printf 'skills-v2\n' > "$PRODUCT_LANE_SKILLS"
unset IMPLEMENTATION_PROMPT_VERSION
dispatch_case implement codex fixture-pr implement-product-skills-v2.log
implementation_version_d="$(jq -r '.workers[-1].prompt_version // empty' "$WORKERS")"
[[ "$implementation_version_c" != "$implementation_version_d" ]] || fail 'product skill map change did not change the implementation prompt version'

# env(1) applies assignments left to right, so direct-main rebuilds the word instead of appending a second one.
dispatch_case implement codex fixture-dm impl-dm.log
[[ "$path_word" == "PATH=$engine_dir/non-product-test-shim:$engine_dir/bin/install-guard:"* ]] \
  || fail "direct-main: test blocker no longer ahead of install-guard on the worker PATH: $path_word"
echo "ok - direct-main keeps its test blocker ahead of install-guard"

workdir="$fixture/worktree"; mkdir -p "$workdir" "$fixture/realbin"
cat > "$fixture/realbin/vitest" <<'SH'
#!/bin/sh
printf 'LOCAL vitest' >> "$FAKE_LOG"
printf ' %s' "$@" >> "$FAKE_LOG"
printf '\n' >> "$FAKE_LOG"
SH
chmod +x "$fixture/realbin/vitest"
cat > "$fixture/test-exec" <<'SH'
#!/bin/sh
printf 'HOST %s' "$1" >> "$RUNNER_LOG"
shift
for arg do printf ' %s' "$arg" >> "$RUNNER_LOG"; done
printf '\n' >> "$RUNNER_LOG"
SH
chmod +x "$fixture/test-exec"
mkdir -p "$fixture/config-root"
printf '{"engine":{"test_exec":"%s"}}\n' "$fixture/test-exec" > "$fixture/config-root/config.json"
export FAKE_LOG="$fixture/local.log" RUNNER_LOG="$fixture/host.log"
export WORKER_SCRATCH_ROOT="$fixture/scratch"
mkdir -p "$WORKER_SCRATCH_ROOT/tmp/dispatch-install-guard"
export TMPDIR="$WORKER_SCRATCH_ROOT/tmp/dispatch-install-guard"
worker_path_value="${impl_path_word#PATH=}" # = <install-guard>:<this suite's PATH>
suite_env=(env "PATH=$engine_dir/bin/install-guard:$fixture/realbin:${worker_path_value#*:}" "ZF_CONFIG_ROOT=$fixture/config-root" ZF_TESTS_CI_ONLY=1)
: > "$FAKE_LOG"; : > "$RUNNER_LOG"
rc=0
(cd "$workdir" && "${suite_env[@]}" vitest run) >"$fixture/out" 2>"$fixture/err" || rc=$?
[[ "$rc" == 64 ]] || fail "whole-suite vitest run through the worker PATH returned $rc, want refusal 64"
grep -Fxq 'zenoforge: worker tests are run by PR CI; do not run test files, suites, or local receipt commands' "$fixture/err" \
  || fail 'whole-suite PR CI refusal message missing from the worker stderr'
[[ ! -s "$FAKE_LOG" ]] || fail 'whole-suite command reached the real vitest'
[[ ! -s "$RUNNER_LOG" ]] || fail 'whole-suite command was sent to the test host'
grep -q '^suite-guard refused-ci-only ' "$TMPDIR/suite-guard.log" || fail 'refusal was not counted in the suite-guard log'
: > "$FAKE_LOG"; : > "$RUNNER_LOG"
(cd "$workdir" && "${suite_env[@]}" vitest run pkg.test.ts) >"$fixture/out" 2>"$fixture/err" && fail 'selected test run was not refused' || rc=$?
[[ "$rc" == 64 ]] || fail "selected test run returned $rc, want refusal 64"
grep -Fxq 'zenoforge: worker tests are run by PR CI; do not run test files, suites, or local receipt commands' "$fixture/err" \
  || fail 'selected-test PR CI refusal message missing from the worker stderr'
[[ ! -s "$FAKE_LOG" && ! -s "$RUNNER_LOG" ]] || fail 'selected test reached a local runner or test host'
rc=0
(cd "$workdir" && "${suite_env[@]}" bash "$engine_dir/../tools/test-receipt.sh" true) >"$fixture/out" 2>"$fixture/err" || rc=$?
[[ "$rc" == 64 ]] || fail "local test receipt command returned $rc, want refusal 64"
[[ ! -s "$FAKE_LOG" && ! -s "$RUNNER_LOG" ]] || fail 'test receipt command reached a local runner or test host'
echo 'ok - test files, suites, and local receipt commands are refused for implement/repair workers'

export ZF_REPO=fixture-owner/fixture-repo ZF_REPO_DIR="$fixture/repo"
unset REPO GH_REPO
SCHEDULER_LIB_CONTEXT_FOR=''
SCHEDULER_LIB_REPO=''
SCHEDULER_LIB_REPO_DIR=''
jq '.units += [{id:"fixture-path",issue:777001,lane:"pr"}]' "$UNITS" > "$UNITS.next"
mv "$UNITS.next" "$UNITS"
path_transition=''
path_comment=''
path_body=''
path_issue_labels='[]'
path_issue_reads_file="$fixture/path-issue-reads"
: > "$path_issue_reads_file"
gh() {
  if [[ "$1 ${2:-}" == 'issue view' ]]; then
    printf '%s\n' read >> "$path_issue_reads_file"
    [[ " $* " == *' --repo fixture-owner/fixture-repo '* ]] || return 1
    jq -cn --arg body "$path_body" --argjson labels "$path_issue_labels" \
      '{number:777001,state:"OPEN",body:$body,labels:$labels}'
  elif [[ "$1 ${2:-}" == 'api repos/fixture-owner/fixture-repo/issues/777002/sub_issues?per_page=100' ]]; then
    printf '%s\n' '[{"number":777003,"state":"open","closed_at":null,"labels":[]}]'
  fi
}
scheduler_issue_transition() { path_transition="$1:$2:$3"; }
dispatch_issue_path_comment() { path_comment="$*"; }
coord_issue_key() { printf 'issue:%s\n' "$1"; }
scheduler_mark_canary_after_worker_start() { :; }
scheduler_issue_state() { [[ "$1" == 777002 ]] || return 1; printf '%s\n' '{"state":"tracker","tracker_parent":true,"recut_children":[]}'; }
factory_events_file="$AGENT_HOME/metrics/efficiency-$(date -u +%Y-%m).jsonl"
DISPATCH_ISSUE_STATES='{}'
assert_path_refusal() {
  local reason="$1"
  grep -Fq "reason=$reason" "$LOG" || fail "missing dispatch log reason=$reason"
  jq -se --arg reason "$reason" 'any(.[]; .event_type == "factory.dispatch.decision" and .unit_id == "fixture-path" and .result == "refused" and .refusal == $reason)' "$factory_events_file" \
    >/dev/null || fail "missing factory refusal event reason=$reason"
}
path_body=$'## Paths\n- engine/bin/worker'
path_issue_labels='[{"name":"ready-for-agent"},{"name":"on-hold"}]'
rc=0
dispatch_issue_path_admission 777001 fixture-path || rc=$?
[[ "$rc" == 1 ]] || fail "on-hold issue admission returned $rc with REPO unset"
assert_path_refusal issue-not-ready
echo 'ok - dispatch issue-path admission refuses on-hold without REPO'

for label in session-owned awaiting-release; do
  path_issue_labels="$(jq -cn --arg label "$label" '[{name:"ready-for-agent"},{name:$label}]')"
  rc=0
  dispatch_issue_path_admission 777001 fixture-path || rc=$?
  [[ "$rc" == 1 ]] || fail "issue with $label returned $rc"
  assert_path_refusal issue-not-ready
done
echo 'ok - queued issues owned elsewhere or awaiting release are not dispatched'

path_issue_labels='[]'
: > "$path_issue_reads_file"
rc=0
dispatch_issue_path_admission 777001 fixture-path || rc=$?
[[ "$rc" == 1 ]] || fail "issue without ready-for-agent returned $rc with REPO unset"
assert_path_refusal issue-not-ready
echo 'ok - dispatch issue-path admission requires ready-for-agent without REPO'

saved_zf_repo="$ZF_REPO"
unset ZF_REPO ZF_GH_REPO
SCHEDULER_LIB_CONTEXT_FOR=''
SCHEDULER_LIB_REPO=''
SCHEDULER_LIB_REPO_DIR=''
scheduler_lib_context || fail 'scheduler lib context failed while preparing the unknown-repository case'
[[ -z "$SCHEDULER_LIB_REPO" ]] || fail "unknown-repository fixture resolved $SCHEDULER_LIB_REPO"
export ZF_REPO="$saved_zf_repo"
: > "$path_issue_reads_file"
rc=0
dispatch_issue_path_admission 777001 fixture-path || rc=$?
[[ "$rc" == 1 ]] || fail "unknown repository admission returned $rc"
[[ ! -s "$path_issue_reads_file" ]] || fail 'unknown repository still queried the issue'
assert_path_refusal issue-repo-unknown
echo 'ok - dispatch issue-path admission refuses when scheduler repo context is empty'

SCHEDULER_LIB_CONTEXT_FOR=''
SCHEDULER_LIB_REPO=''
SCHEDULER_LIB_REPO_DIR=''
path_issue_labels='[{"name":"ready-for-agent"}]'
REAL_NODE="$(command -v node)"
ROADMAP_PATH_CALLS="$fixture/roadmap-path-calls"
export REAL_NODE ROADMAP_PATH_CALLS
roadmap_probe="$fixture/roadmap-probe"
mkdir -p "$roadmap_probe"
cat > "$roadmap_probe/node" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == */roadmap-path-check.mjs ]]; then printf '%s\n' invoked >> "$ROADMAP_PATH_CALLS"; fi
exec "$REAL_NODE" "$@"
SH
chmod +x "$roadmap_probe/node"
: > "$ROADMAP_PATH_CALLS"
: > "$path_issue_reads_file"
PATH="$roadmap_probe:$PATH" dispatch_issue_path_admission 777001 fixture-path \
  || fail 'ready issue with an existing path was refused with REPO unset'
[[ "$(wc -l < "$path_issue_reads_file")" == 1 ]] || fail 'ready issue admission did not read the fresh issue snapshot'
[[ "$(wc -l < "$ROADMAP_PATH_CALLS")" == 1 ]] || fail 'ready issue admission did not run the roadmap path checker exactly once'
echo 'ok - dispatch issue-path admission runs roadmap-path check without REPO'

path_body=$'## Paths\n- .agents/skills/web-advisor-provider/ask.cjs'
launches_before="$launch_count"
rc=0
dispatch_start implement fixture-model high fixture-path invalid-path.log report.md prompt "" "$ROOT" "" "" codex || rc=$?
[[ "$rc" != 0 ]] || fail 'dispatcher accepted a ticket naming only an external path'
[[ "$launch_count" == "$launches_before" ]] || fail 'dispatcher launched a worker for an external-only path'
[[ "$path_transition" == '777001:needs-triage:path-admission' ]] || fail 'dispatcher did not move the invalid ticket to needs-triage'
[[ "$path_comment" == *'.agents/skills/web-advisor-provider/ask.cjs'* ]] || fail 'dispatcher comment omitted the named external path'
path_body=$'## Paths\n- engine/bin/worker'
path_transition=''
path_comment=''
dispatch_start implement fixture-model high fixture-path valid-path.log report.md prompt "" "$ROOT" "" "" codex \
  || fail 'dispatcher refused the existing engine/bin/worker path'
[[ "$launch_count" == "$((launches_before + 1))" ]] || fail 'dispatcher did not start for the existing engine path'
[[ -z "$path_transition" ]] || fail 'dispatcher moved a valid engine path back to needs-triage'

jq '.units += [{id:"fixture-tracker",issue:777002,lane:"pr"}]' "$UNITS" > "$UNITS.next"
mv "$UNITS.next" "$UNITS"
launches_before="$launch_count"
: > "$path_issue_reads_file"
rc=0
dispatch_start implement fixture-model high fixture-tracker tracker.log report.md prompt "" "$ROOT" "" "" codex || rc=$?
[[ "$rc" != 0 ]] || fail 'dispatcher accepted a tracker parent for implementation'
[[ "$launch_count" == "$launches_before" ]] || fail 'dispatcher launched a worker for a real tracker parent'
[[ ! -s "$path_issue_reads_file" ]] || fail 'dispatcher read issue path after identifying a tracker parent'
[[ $(grep -Fc 'dispatch skipped unit=fixture-tracker reason=tracker-parent issue=#777002' "$LOG") == 1 ]] \
  || fail 'dispatcher did not log exactly one tracker-parent skip'

printf '%s\n' '{"workers":[]}' > "$WORKERS"
SCHED_LOCK="$fixture/worker-ledger.lock"
SCHED_LOCK_HELD=false
HARVEST_STATION_ACTIVE=true
HS_LOCK_WAIT=0; HS_LOCK_HOLD=0; HS_HOLD_FROM=0
LOCK_HOLD_US=0
HARVEST_STATION_DEADLINE=$((SECONDS + 2))
DISPATCH_LOCK_PROBE="$fixture/worker-launch-started"
stuck_worker_stop() { :; }
mkdir "$SCHED_LOCK"
printf '%s\n' "$$" > "$SCHED_LOCK/pid"
( dispatch_rc=0; dispatch_start implement fixture-model high fixture-pr locked-worker.log report.md prompt "" "$ROOT" "" "" codex || dispatch_rc=$?; printf '%s\n' "$HS_LOCK_WAIT" > "$fixture/worker-lock-wait"; exit "$dispatch_rc" ) > "$fixture/locked-dispatch.out" 2>&1 & locked_dispatch_pid=$!
for _ in $(seq 100); do [[ -e "$DISPATCH_LOCK_PROBE" ]] && break; command sleep 0.01; done
if [[ ! -e "$DISPATCH_LOCK_PROBE" ]]; then rm -rf "$SCHED_LOCK"; wait "$locked_dispatch_pid" || :; fail 'locked dispatch did not launch its worker'; fi
dispatch_rc=0
wait "$locked_dispatch_pid" || dispatch_rc=$?
rm -rf "$SCHED_LOCK"
! jqf -e '.workers[] | select(.log == "locked-worker.log")' "$WORKERS" >/dev/null \
  || fail 'dispatch wrote its worker ledger row while the scheduler lock was held'
[[ "$dispatch_rc" != 0 ]] || fail 'dispatch finished despite the held scheduler lock'
[[ "$(cat "$fixture/worker-lock-wait")" =~ ^[0-9]+$ ]] && (( $(cat "$fixture/worker-lock-wait") > 0 )) \
  || fail 'dispatch did not wait for the held scheduler lock before its worker write'
HARVEST_STATION_ACTIVE=false
SCHED_LOCK_HELD=true
unset DISPATCH_LOCK_PROBE

echo "dispatch-install-guard.test.sh: pass (worker PATH starts at $engine_dir/bin/install-guard)"
