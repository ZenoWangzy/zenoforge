# Focused policy tests run one admission stage with a fresh per-call cancellation ledger.
# 一拍内的 run/job 快照在准入各阶段间共享（8ca4eceaa）：每次聚焦调用先清缓存重新取；
# 夹具预置的 TICK_UNFINISHED 就是一份完整快照（含 in_progress，各阶段不再单独回读 gh）。
# Cases redefine cpu_busy between calls in the same second, so the 10 s CPU-sample reuse is off here (luna-gate.test.sh covers it).
export LUNA_CPU_SAMPLE_TTL=0
reset_gate_fixture_reads() {
  tick_prs_changed
  if [[ -n "${GH_KEY_CACHE_DIR:-}" ]]; then
    rm -f -- "$GH_KEY_CACHE_DIR"/*.json "$GH_KEY_CACHE_DIR"/*.ok 2>/dev/null || :
  fi
  if [[ -n "${GH_TICK_CACHE_DIR:-}" ]]; then
    rm -f -- "$GH_TICK_CACHE_DIR"/*.json "$GH_TICK_CACHE_DIR"/*.ok 2>/dev/null || :
  fi
  if [[ -n "${GH_ETAG_DIR:-}" ]]; then
    rm -f -- "$GH_ETAG_DIR"/*.body "$GH_ETAG_DIR"/*.etag 2>/dev/null || :
  fi
  TICK_PR_CHECK_RUNS=()
}
ci_tick_reset() {
  CI_RUN_JOBS_CACHE=()
  GATED_CENSUS_LOADED=false
  TICK_UNFINISHED_LOADED=false
  TICK_UNFINISHED_IN_PROGRESS_OK=false
  TICK_UNFINISHED_ALL_OK=false
  if [[ -n "${GH_TICK_CACHE_DIR:-}" ]]; then
    rm -f -- "$GH_TICK_CACHE_DIR"/*.json "$GH_TICK_CACHE_DIR"/*.ok 2>/dev/null || :
  fi
  if [[ -n "${TICK_UNFINISHED:-}" ]]; then
    TICK_UNFINISHED_LOADED=true; TICK_UNFINISHED_IN_PROGRESS_OK=true; TICK_UNFINISHED_ALL_OK=true
  fi
  return 0
}
ci_wip_gate_test() { local CI_HOTFIX_BRANCHES='[]'; local -A CI_ADMISSION_CANCELLED=(); ci_tick_reset; ci_assign_wip; }
ci_admission_test() { ci_tick_reset; ci_admission; }
ci_defer_ci_test() { local CI_HOTFIX_BRANCHES='[]'; local -A CI_ADMISSION_CANCELLED=(); ci_tick_reset; ci_defer_unapproved; }
ci_defer_classified_test() {
  local CI_HOTFIX_BRANCHES
  local -A CI_ADMISSION_CANCELLED=()
  CI_HOTFIX_BRANCHES="$(ci_hotfix_branches)" || CI_HOTFIX_BRANCHES='[]'
  ci_tick_reset
  ci_defer_unapproved
}
copy_decision_stage_map() {
  local repo="$1" source_map="$2"
  mkdir -p "$repo/engine/eval"
  cp -- "$source_map" "$repo/engine/eval/decision-stages.sh"
}

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/gates"
sup="$fixture/supervisor"
mkdir -p "$fixture/bin"
ln -sf "$script_dir/test-gh-shim.sh" "$fixture/bin/gh"
export PATH="$fixture/bin:$PATH"
mkdir -p "$sup/autopi/alerts" "$fixture/repo"
if ! git -C "$fixture/repo" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git -C "$fixture/repo" init -q -b main
  git -C "$fixture/repo" config user.name fixture
  git -C "$fixture/repo" config user.email fixture@example.invalid
  copy_decision_stage_map "$fixture/repo" "$script_dir/../eval/decision-stages.sh"
  mkdir -p "$fixture/repo/docs/agents"
  mkdir -p "$fixture/repo/.github/workflows"
  : > "$fixture/repo/engine/alpha.sh"
  : > "$fixture/repo/engine/shared-helper.sh"
  : > "$fixture/repo/docs/agents/beta.md"
  cat > "$fixture/repo/.github/workflows/pipeline-suites.yml" <<'YAML'
name: Pipeline suites
on:
  pull_request:
    paths:
      - 'engine/**'
YAML
  git -C "$fixture/repo" add engine/eval/decision-stages.sh engine/alpha.sh engine/shared-helper.sh docs/agents/beta.md .github/workflows/pipeline-suites.yml
  git -C "$fixture/repo" commit -qm fixture
  git -C "$fixture/repo" update-ref refs/remotes/origin/main HEAD
fi
# Repair now reads the failure itself, rather than sending just its path.
printf 'VERDICT: REQUEST-CHANGES\nNew review failure\n' > "$sup/r.md"
printf 'VERDICT: REQUEST-CHANGES\nNew review failure\n' > "$sup/review-14.md"
# 顾问与本机预检默认开；各自的用例里显式打开，其余用例按原状态机断言
jq '.auto_merge = true | .advisor = false | .precheck = false' "$script_dir/config.template.json" > "$sup/autopi/config.json"
echo '{"units":[]}' > "$sup/autopi/units.json"
echo '{"workers":[]}' > "$sup/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$sup/autopi" ZF_REPO_DIR="$fixture/repo"
# 本套件在本机跑时也会撞到生产 luna-slots 路径：指向 fixture，隔离在用的门。
export LUNA_SLOTS="$fixture/luna-slots"; mkdir -p "$LUNA_SLOTS"
export CODEX_SESSIONS_DIR="$fixture/sessions"
export GH_KEY_CACHE_DIR="$fixture/gh-key-cache"
export ZF_TEST_EVIDENCE_LEDGER="$sup/test-evidence.jsonl"
export ZF_AGENT_GIT_USER_EMAIL=zenoforge-agent@users.noreply.github.com
# Existing state-machine fixtures intentionally use synthetic check names. The scheduler must select this target override.
mkdir -p "$fixture/repo/.zenoforge/mac-autopilot"
export REQUIRED_PR_CHECKS_FILE="$fixture/repo/.zenoforge/mac-autopilot/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
unset REQUIRED_PR_CHECKS_FILE
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
REPO=test/repo
[[ "$REQUIRED_PR_CHECKS_FILE" == "$fixture/repo/.zenoforge/mac-autopilot/required-pr-checks.json" ]] || {
  echo 'scheduler-gates.test.sh: target required checks override did not win' >&2
  exit 1
}
ensure_clone_source="$(declare -f ensure_clone)"
checkout_pr_head_source="$(declare -f checkout_pr_head)"
unset AUTOPI_TEST_LIBRARY_ONLY
# Gate orchestration has a real-tree fixture in scheduler-self-check.test.sh.
self_check_before_review_implementation="$(declare -f self_check_before_review)"
self_check_before_review() { return 0; }
# Scheduler gate cases use synthetic SHAs without real diffs; this fixture
# models them as changes that do not affect prompt-evaluation stages.
decision_eval_stages() { printf '\n'; }
# A real tick caches the open-PR census and drops it when the scheduler changes a PR; these fixtures edit the PR table
# between calls, so every read starts empty (the 60 s cross-process census file and the per-process caches included).
tick_prs_real_def="$(declare -f tick_prs)"; eval "${tick_prs_real_def/tick_prs ()/tick_prs_real ()}"
tick_prs() { tick_prs_changed; tick_prs_real; }
# The reproduction worker is detached and slow; the older red-main fixtures below do not exercise it.
main_red_real="$(declare -f main_red_attribution)"
main_red_attribution() { MAIN_RED_REVERTED=0; MAIN_RED_PENDING=0; }
# This suite tests scheduler gates and state transitions; reviewer-family
# availability is covered by review-family.test.sh.
pick_review_for_unit() { PICK_MODEL="claude-haiku-5-5"; PICK_EFFORT=high; return 0; }
dispatch_issue_collect() {
  local numbers
  numbers="$(printf '%s\n' "$@" | jqf -Rn '[inputs | tonumber]')" || return 1
  DISPATCH_ISSUE_STATES="$(jqf -cn --argjson numbers "$numbers" 'reduce $numbers[] as $number ({};
    . + {($number | tostring):{number:$number,state:"OPEN",assignees:[],labels:[]}})')"
}
dispatch_teammate_pr_collect() { DISPATCH_TEAMMATE_PR_CENSUS='[]'; }

# Dispatch cases that do not test admission must not sample the host's load or processes.
# The focused admission cases replace these probes and files with their own inputs.
scheduler_gate_capacity_fixture() {
  LUNA_PROC_MEMINFO="$fixture/dispatch-meminfo" LUNA_PROC_PSI_MEMORY="$fixture/dispatch-psi"
  # box_has_room also reads the worker slice's CPU quota and scopes (E9); the host's live slice refused dispatch here.
  LUNA_WORKER_SLICE_DIR="$fixture/no-slice"
  LUNA_MIN=0 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_TARGET=85 LUNA_AGE_ADMIT_SECONDS=1200
  printf 'MemAvailable: 6291456 kB\n' > "$LUNA_PROC_MEMINFO"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$LUNA_PROC_PSI_MEMORY"
  codex_runs() { echo 0; }
  cpu_busy() { echo 0; }
}
