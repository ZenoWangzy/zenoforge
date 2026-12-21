#!/usr/bin/env bash
# scheduler 门禁/状态机回归：批准绑定 head、结论解析、报告不复用、回合断路、批量回退顺序、
# 非裁决不回退、BLOCK 重派条件、门禁 [skip ci] 评估点、分支清理只删 [gone]、隔离 clone、
# 正文 Blocked by 派发前拦截。
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

source "$(dirname -- "${BASH_SOURCE[0]}")/test-scheduler-gates-fixture.sh"
export AP_SYSTEM_TMP="$fixture/sys-tmp" AP_SYSTEM_TMP_FS=ext4 AP_SYSTEM_SHM="$fixture/sys-shm" AP_SYSTEM_SHM_FS=ext4
mkdir -p "$AP_SYSTEM_TMP" "$AP_SYSTEM_SHM"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../bin" && pwd -P)/luna-capacity.sh"; scheduler_gate_capacity_fixture
intake_author_gate() { return 0; } # the author gate has its own test (intake-author.test.sh)
scheduler_gate_dispatch_provider_fixture() {
  local zcode_bin="$fixture/bin/zcode" claude_bin="$fixture/bin/claude" zcode_model
  zcode_model="$(jq -r '.models.review_cross[0] // empty' <<<"$CFG")"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$zcode_bin"
  chmod +x "$zcode_bin"
  # CI runners have no claude CLI; the routes below expect the claude family to be installed, as on a dev host.
  printf '#!/usr/bin/env bash\nexit 0\n' > "$claude_bin"
  chmod +x "$claude_bin"
  export PATH="$fixture/bin:$PATH"
  export ZF_ZCODE_BIN="$zcode_bin"
  ZCODE_QUOTA_SNAPSHOT_FILE="$fixture/zcode-quota.json"
  ZCODE_PROVIDER_CONFIG_FILE="$fixture/zcode-provider.json"
  jq -n --argjson now "$NOW_EPOCH" '{freshness:"fresh",read_at:$now,max_age_seconds:900,five_h_pct:1,week_pct:1,cap_5h:85,cap_week:100}' > "$ZCODE_QUOTA_SNAPSHOT_FILE"
  jq -n --arg model "$zcode_model" '{config:{defaultModelSelection:{modelId:$model}}}' > "$ZCODE_PROVIDER_CONFIG_FILE"
  CFG="$(jq 'del(.models.routing_file) | .models.implement_share={codex:100,claude:0,zcode:0}' <<<"$CFG")"
}

# 合并门评估链：越过 [skip ci] 与只改产品路径的提交，停在第一个改流水线路径的非 skip 提交（含）
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
gr="$fixture/gate-repo"; command git init -q -b main "$gr"
mkdir -p "$gr/.github/workflows" "$gr/engine" "$gr/packages/x"
cat > "$gr/.github/workflows/pipeline-suites.yml" <<'YAML'
on:
  pull_request:
    paths:
      - 'engine/**'
  workflow_dispatch:
YAML
command git -C "$gr" add -A; command git -C "$gr" commit -qm base
echo a > "$gr/engine/a.sh"; command git -C "$gr" add -A; command git -C "$gr" commit -qm 'pipeline change'; g1="$(command git -C "$gr" rev-parse HEAD)"
echo b > "$gr/packages/x/b.ts"; command git -C "$gr" add -A; command git -C "$gr" commit -qm 'product change'; g2="$(command git -C "$gr" rev-parse HEAD)"
echo c > "$gr/engine/c.sh"; command git -C "$gr" add -A; command git -C "$gr" commit -qm '[skip ci] direct landing'; g3="$(command git -C "$gr" rev-parse HEAD)"
command git -C "$gr" update-ref refs/remotes/origin/main "$g3"
[[ "$(ROOT="$gr" gate_eval_sha | tr '\n' ' ')" == "$g3 $g2 $g1 " ]] || fail "gate chain did not walk past product commits: $(ROOT="$gr" gate_eval_sha | tr '\n' ' ')"

fail() { echo "scheduler-gates.test.sh: $*" >&2; exit 1; }
units() { reset_gate_fixture_reads; local report="$sup/review-implementation.md"; if [[ -e "$A/.direct-main-lanes-migrated" ]]; then mv -- "$A/.direct-main-lanes-migrated" "$A/.direct-main-lanes-migrated.test-reset"; fi; printf '## decision-log\nTried the scheduler fixture, kept the expected state transition, and verified the result.\nNext lever: none\n\n## how\nThe scheduler checks implementation reports before review.\n\n## why\nCommit 97ed8be added this report gate for issue #880.\n' > "$report"; jq --arg report "$report" '.units |= map(if has("implementation_report") then . else . + {implementation_report:$report} end)' <<<"$1" > "$UNITS"; echo '{"workers":[]}' > "$WORKERS"; }
field() { jq -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }
command_arg() { local flag="$1" i; for ((i=0; i<${#CODEX_COMMAND[@]}; i++)); do [[ "${CODEX_COMMAND[i]}" == "$flag" ]] && { printf '%s' "${CODEX_COMMAND[i + 1]:-}"; return 0; }; done; return 1; }

H1=1111111111111111111111111111111111111111
H2=2222222222222222222222222222222222222222
M1=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
M2=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
M3=cccccccccccccccccccccccccccccccccccccccc
source "$script_dir/test-scheduler-gates-gh-fixture.sh"
feature_repo="$(cd "$script_dir/../.." && pwd -P)"
reject_block='{"findings":[{"id":"F1","severity":"P1","file":"src/a.ts","line":4,"rule":"Defect","status":"open","summary":"x","introduced_by":"candidate","base_evidence":"absent in base","rerun_command":"pnpm vitest run a","rerun_output":"FAIL a"}],"dispositions":[]}'
alive() { [[ " ${ALIVE_PIDS:-} " == *" $1 "* ]]; }
ensure_clone() {
  local clone="$fixture/wt-$1" remote="$fixture/wt-$1-origin.git"
  if ! command git -C "$clone" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    mkdir -p "$clone"
    command git -C "$clone" init -q -b main
    command git -C "$clone" config user.name fixture
    command git -C "$clone" config user.email fixture@example.invalid
    command git -C "$clone" commit -q --allow-empty -m fixture
    command git init -q --bare "$remote"
    command git --git-dir="$remote" symbolic-ref HEAD refs/heads/main
    command git -C "$clone" remote add origin "$remote"
    command git -C "$clone" push -q -u origin main
  fi
  printf '%s' "$clone"
}
live_workers() { echo 0; }
live_by_type() { echo 0; }
DISPATCHED=()
dispatch() { DISPATCHED+=("$1:$4:$8"); DISPATCH_PR_HEAD="${10:-}"; DISPATCH_PROMPT="$7"; }
ensure_clone_stub="$(declare -f ensure_clone)"
checkout_pr_head_stub='checkout_pr_head() { :; }'

scheduler_gate_policy_fixture() {
  local policy_path="$fixture/policy.mjs"
  cat > "$policy_path" <<'JS'
import { readFileSync } from 'node:fs';
const paths = JSON.parse(process.argv[3] === '-' ? readFileSync(0, 'utf8') : process.argv[3]);
console.log(paths.every((p) => !p.startsWith('packages/') && !p.startsWith('.github/')) ? 'eligible' : 'not-eligible');
JS
  POLICY_SCRIPT="$policy_path"
}

scheduler_gate_findings_fixture() {
  fence='```'
  findings_report() { # 文件 块内容（空串 = 不写块）
    printf 'VERDICT: REQUEST-CHANGES\n\n## 阻断\nF1 总额算错\n' > "$sup/$1"
    if [[ -n "$2" ]]; then printf '\n%sreview-findings\n%s\n%s\n' "$fence" "$2" "$fence" >> "$sup/$1"; fi
  }
  harvest_rc() { # 单元 报告 [worker 类型] —— 以 history 里已有 1 次打回的单元收割一份打回报告
    units "{\"units\":[{\"id\":\"$1\",\"stage\":\"review\",\"history\":[{\"stage\":\"review-request-changes\",\"at\":\"2026-10-19T10:00:00Z\"}]}]}"
    jq -n --arg u "$1" --arg r "$2" --arg t "${3:-review}" --arg sha "$H1" '{workers:[{pid:4300,unit:$u,type:$t,log:"x.log",report:$r,sha:$sha}]}' > "$WORKERS"
    harvest_workers || :
  }

  good_block='{"findings":[{"id":"F1","severity":"P1","file":"src/a.ts","line":42,"rule":"Defect","status":"open","summary":"x","introduced_by":"candidate","base_evidence":"New branch is absent from origin/main.","rerun_command":"pnpm vitest run a","rerun_output":"FAIL a expected 1 got 2"},
  {"id":"F2","severity":"P0","file":"src/路径 c.ts","line":9,"rule":"Spec","status":"resolved","summary":"fixed \"quoted\"","introduced_by":"pre_existing","base_evidence":"The same behavior is present at src/路径 c.ts:7 on origin/main.","rerun_command":"pnpm vitest run a","rerun_output":"FAIL a expected 1 got 2"}],"dispositions":[]}'
  good_block="$(jq -c '.findings += [{id:"F3",severity:"P3",file:"src/style.ts",line:3,rule:"Maintainability",status:"open",summary:"Simplify this helper.",introduced_by:"candidate",base_evidence:"The helper was added on this branch.",rerun_command:"pnpm lint",rerun_output:"style.ts:3 helper"}]' <<<"$good_block")"
}

claude_reviewer_case() {
  local review_repo="$fixture/claude-review-repo" cli_tools allowed_tools denied_tools
  git init -q -b main "$review_repo"

  # Dispatch units carry their lane alongside the review stage and PR/branch identity.
  printf '%s\n' '{"units":[{"id":"issue-50","issue":50,"stage":"review-pending","branch":"main","lane":"direct-main","title":"fixture review","history":[]}]}' > "$UNITS"
  build_codex_command review claude-haiku-5-5 xhigh issue-50 'review prompt' '' "$review_repo" claude
  cli_tools="$(command_arg --tools)"; allowed_tools="$(command_arg --allowedTools)"; denied_tools="$(command_arg --disallowedTools)"
  [[ "$cli_tools" == 'Read,Grep,Glob,Bash' && "$allowed_tools" != *"Write"* && "$allowed_tools" != *"Edit("* && "$allowed_tools" != *"git push"* \
    && "$(command_arg --permission-mode)" == plan && "$denied_tools" == *'Edit,Write,'* ]] || fail "non-PR Claude reviewer is not read-only: $cli_tools / $allowed_tools / $denied_tools"

  git -C "$review_repo" switch -c feat-x >/dev/null
  printf '%s\n' '{"units":[{"id":"issue-51","issue":51,"pr":51,"stage":"review-pending","branch":"feat-x","lane":"pr","title":"fixture review","history":[]}]}' > "$UNITS"
  build_codex_command review claude-haiku-5-5 xhigh issue-51 'review prompt' '' "$review_repo" claude
  cli_tools="$(command_arg --tools)"; allowed_tools="$(command_arg --allowedTools)"; denied_tools="$(command_arg --disallowedTools)"
  [[ "$cli_tools" == 'Read,Grep,Glob,Bash' && "$allowed_tools" != *'Edit('* && "$allowed_tools" != *'Write('* && "$allowed_tools" != *'Bash(git push'* \
    && "$(command_arg --permission-mode)" == plan && "$denied_tools" == *'Edit,Write,'* && "$denied_tools" == *'Bash(git push:*)'* \
    && "$denied_tools" == *'Bash(bash *.test.sh)'* ]] || fail "PR-lane Claude reviewer is not read-only: $cli_tools / $allowed_tools / $denied_tools"
}

priority_admission_case() {
  local mem="$fixture/priority-meminfo" psi="$fixture/priority-psi"
  local LUNA_MIN=0 LUNA_MAX=10 LUNA_AGE_ADMIT_SECONDS=1200 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_TARGET=85
  local LUNA_PROC_MEMINFO="$mem" LUNA_PROC_PSI_MEMORY="$psi" AUTOPI_PRIORITY_HOLD_MAX_SECONDS=1200
  local PRIORITY_GATE_RUNS=0 PRIORITY_GATE_CPU_BUSY=100 runs_fn cpu_fn
  runs_fn="$(declare -f codex_runs)"; cpu_fn="$(declare -f cpu_busy)"
  codex_runs() { printf '%s\n' "$PRIORITY_GATE_RUNS"; }
  cpu_busy() { printf '%s\n' "$PRIORITY_GATE_CPU_BUSY"; }
  units '{"units":[{"id":"issue-9","stage":"review-pending","history":[]}]}'
  printf 'MemAvailable: 6291456 kB\n' > "$mem"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$psi"
  : > "$LUNA_SLOTS/wait-opt-$$"
  room_for issue-9 implement "" true false && fail 'CPU-full opt waiter released normal dispatch below the run cap'
  room_for issue-9 repair "" true false true && fail 'CPU-full opt waiter released repair dispatch'
  room_for issue-9 review || fail 'priority waiter held review'
  room_for issue-9 rereview || fail 'priority waiter held rereview'
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=12 avg60=12 avg300=12 total=12\n' > "$psi"
  room_for issue-9 implement "" true false && fail 'memory-full opt waiter released normal dispatch below the run cap'
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$psi"
  PRIORITY_GATE_CPU_BUSY=0; PRIORITY_GATE_RUNS=$(( $(luna_run_cap) - 1 ))
  room_for issue-9 implement "" true false || fail 'opt waiter held normal dispatch while shared capacity was available'
  PRIORITY_GATE_RUNS="$(luna_run_cap)"
  room_for issue-9 implement "" true false && fail 'opt waiter did not hold normal dispatch at the shared run cap'
  rm -f "$LUNA_SLOTS/wait-opt-$$"; : > "$LUNA_SLOTS/wait-hotfix-$$"
  PRIORITY_GATE_RUNS=$(( $(luna_run_cap) - 1 )) # the host gate now also admits a normal start, so the hotfix case needs headroom
  room_for issue-9 implement "" true false || fail 'normal dispatch held while hotfix admission was open'
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=12 avg60=12 avg300=12 total=12\n' > "$psi"
  room_for issue-9 implement "" true false || fail 'memory PSI held normal dispatch below 90% CPU'
  PRIORITY_GATE_CPU_BUSY=90; unset LUNA_CPU_BUSY_AT LUNA_CPU_BUSY_VALUE
  room_for issue-9 implement "" true false && fail 'memory PSI admitted normal dispatch at 90% CPU'
  rm -f "$LUNA_SLOTS/wait-hotfix-$$"; : > "$LUNA_SLOTS/wait-opt-$$"
  AUTOPI_PRIORITY_HOLD_MAX_SECONDS=1800; PRIORITY_GATE_RUNS=0; PRIORITY_GATE_CPU_BUSY=100
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$psi"
  touch -d "@$(($(date +%s) - 1300))" "$LUNA_SLOTS/wait-opt-$$"
  room_for issue-9 implement "" true false || fail 'aged opt waiter remained held after shared age admission opened'
  touch "$LUNA_SLOTS/wait-opt-$$"; AUTOPI_PRIORITY_HOLD_MAX_SECONDS=60
  set_unit issue-9 ".priority_hold={since_epoch:$(( $(date +%s) - 61 )),alerted:false}"
  : > "$A/scheduler.log"; : > "$A/alerts/waste.md"
  room_for issue-9 implement "" true false && fail 'CPU-full priority hold unexpectedly admitted normal dispatch'
  grep -q 'PRIORITY-HOLD-STARVE unit=issue-9 waiter=wait-opt-' "$A/scheduler.log" \
    || fail 'starvation threshold ignored AUTOPI_PRIORITY_HOLD_MAX_SECONDS'
  rm -f "$LUNA_SLOTS"/wait-*
  eval "$runs_fn"; eval "$cpu_fn"
}

priority_admission_pacing_case() {
  local gate="$fixture/priority-admission-gate" mem="$fixture/priority-admission-meminfo" psi="$fixture/priority-admission-psi"
  local stamp="$gate/state/luna-admission.timestamp" runs_fn cpu_fn
  local LUNA_GATE_HOME="$gate" LUNA_ADMIT_PACE_S=90 LUNA_ADMIT_AVAIL_MB=3328 LUNA_WORKER_PEAK_MB=512
  local LUNA_MIN=0 LUNA_MAX=10 LUNA_CPU_TARGET=101 LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=90 LUNA_CPU_SAMPLE_TTL=999
  local LUNA_PROC_MEMINFO="$mem" LUNA_PROC_PSI_MEMORY="$psi" LUNA_WORKER_SLICE_DIR="$fixture/no-slice"
  local PRIORITY_GATE_RUNS=0
  runs_fn="$(declare -f codex_runs)"; cpu_fn="$(declare -f cpu_busy)"
  codex_runs() { printf '%s\n' "$PRIORITY_GATE_RUNS"; }
  cpu_busy() { printf '0\n'; }
  mkdir -p "$gate" "$LUNA_WORKER_SLICE_DIR"
  printf 'MemAvailable: 8192000 kB\n' > "$mem"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=5 avg60=1 avg300=0 total=0\n' > "$psi"
  rm -f -- "$stamp"
  priority_admission_has_room normal 0 luna reserve || fail "scheduler room reservation failed: $BOX_ROOM_WHY"
  [[ ! -e "$stamp" ]] || fail 'scheduler room reservation consumed the worker admission window'
  LUNA_PRIORITY=normal box_has_room 0 luna || fail "worker admission failed after its reservation: $BOX_ROOM_WHY"
  LUNA_PRIORITY=normal box_has_room 0 zc && fail 'a second, different worker was admitted in the first worker pace window'
  [[ "$BOX_ROOM_WHY" == *'admission pace'* ]] || fail "second worker was refused for the wrong reason: $BOX_ROOM_WHY"
  eval "$runs_fn"; eval "$cpu_fn"
}

priority_memory_case() {
  local mem="$fixture/priority-memory-meminfo" psi="$fixture/priority-memory-psi"
  local LUNA_MIN=0 LUNA_MAX=10 LUNA_AGE_ADMIT_SECONDS=1200 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_TARGET=101
  local LUNA_PROC_MEMINFO="$mem" LUNA_PROC_PSI_MEMORY="$psi" AUTOPI_PRIORITY_HOLD_MAX_SECONDS=1200
  local PRIORITY_GATE_RUNS=0 PRIORITY_GATE_CPU_BUSY=90 PRIORITY_GATE_WAITER=wait-opt-test PRIORITY_GATE_AGE=0 runs_fn cpu_fn box_fn higher_priority_fn dispatch_fn size_start_fn prompt_fn footprint_brief_fn dispatch_attempt_fn set_unit_fn box_calls=0 dispatch_calls=0
  local TICK_DISPATCH_PENDING_ACTIVE=true
  local -A TICK_PRIORITY_ADMISSION_CACHE=()
  runs_fn="$(declare -f codex_runs)"; cpu_fn="$(declare -f cpu_busy)"; box_fn="$(declare -f box_has_room)"
  eval "$(sed '1s/^box_has_room ()/box_has_room_uncached ()/' <<<"$box_fn")"
  codex_runs() { printf '%s\n' "$PRIORITY_GATE_RUNS"; }
  cpu_busy() { printf '%s\n' "$PRIORITY_GATE_CPU_BUSY"; }
  unset LUNA_CPU_BUSY_AT LUNA_CPU_BUSY_VALUE
  box_has_room() { box_calls=$((box_calls + 1)); box_has_room_uncached "$@"; }
  higher_priority_fn="$(declare -f higher_priority_waiting)"
  higher_priority_waiting() { PRIORITY_WAITING_WAITER="$PRIORITY_GATE_WAITER"; PRIORITY_WAITING_AGE_SECONDS="$PRIORITY_GATE_AGE"; return 0; }
  units '{"units":[{"id":"issue-9","stage":"implement-pending","history":[]},{"id":"issue-10","stage":"implement-pending","history":[]}]}'
  printf 'MemAvailable: 3072000 kB\n' > "$mem" # 3000 MB, below the 3328 MB normal floor; runs remain below LUNA_MAX.
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$psi"
  : > "$LUNA_SLOTS/wait-opt-$$"
  room_for issue-9 implement "" true false && fail 'low-memory opt waiter released normal dispatch below the run cap'
  room_for issue-10 implement "" true false && fail 'low-memory opt waiter released a second normal dispatch'
  [[ "$PRIORITY_GATE_RUNS" -lt "$(luna_run_cap)" && "$box_calls" == 1 ]] \
    || fail "low-memory opt admission was not sampled once under the cap (runs=$PRIORITY_GATE_RUNS calls=$box_calls)"
  TICK_PRIORITY_ADMISSION_CACHE=(); box_calls=0
  priority_admission_has_room normal 0 && fail 'low-memory normal admission unexpectedly opened for a fresh waiter'
  priority_admission_has_room normal 1200 && fail 'low-memory normal admission unexpectedly opened for an aged waiter'
  [[ "$box_calls" == 2 ]] || fail "normal admission reused a sample across waiter ages (calls=$box_calls)"

  # A successful normal start invalidates the sample before the next unit; without it, this waiter sees stale `admit`.
  printf 'MemAvailable: 6291456 kB\n' > "$mem"
  TICK_PRIORITY_ADMISSION_CACHE=(); box_calls=0; dispatch_calls=0
  dispatch_fn="$(declare -f dispatch)"; size_start_fn="$(declare -f size_admission_write_start)"
  prompt_fn="$(declare -f incident_worker_prompt)"; footprint_brief_fn="$(declare -f footprint_recurrence_brief)"
  dispatch_attempt_fn="$(declare -f dispatch_attempt_fields)"; set_unit_fn="$(declare -f set_unit)"
  dispatch() { dispatch_calls=$((dispatch_calls + 1)); return 0; }
  size_admission_write_start() { return 0; }
  incident_worker_prompt() { printf '%s' "${3:-}"; }
  footprint_recurrence_brief() { :; }
  dispatch_attempt_fields() { :; }
  set_unit() { return 0; }
  dispatch_if_room issue-9 implement implement priority.log priority.md gpt-6-luna max 'test prompt' '' "$fixture/repo" '' '' \
    '{"id":"issue-9","stage":"implement-pending","history":[]}' false codex || fail 'first normal unit did not dispatch'
  [[ "$dispatch_calls" == 1 && "$box_calls" == 1 ]] || fail "first normal dispatch did not use one admission sample (dispatches=$dispatch_calls calls=$box_calls)"
  printf 'MemAvailable: 3072000 kB\n' > "$mem"
  : > "$A/scheduler.log"
  room_for issue-10 implement "" true false && fail 'second normal unit reused admission after the first dispatch'
  [[ "$box_calls" == 2 ]] || fail "admission was not resampled after dispatch (calls=$box_calls)"
  grep -q 'higher-priority run waiting' "$A/scheduler.log" || fail 'second normal unit was not held by the priority yield gate'
  eval "$dispatch_fn"; eval "$size_start_fn"; eval "$prompt_fn"; eval "$footprint_brief_fn"
  eval "$dispatch_attempt_fn"; eval "$set_unit_fn"

  PRIORITY_GATE_WAITER=wait-hotfix-test
  rm -f "$LUNA_SLOTS/wait-opt-$$"; : > "$LUNA_SLOTS/wait-hotfix-$$"
  TICK_PRIORITY_ADMISSION_CACHE=(); box_calls=0
  room_for issue-9 implement "" true false && fail 'low-memory hotfix waiter released normal dispatch'
  room_for issue-10 implement "" true false && fail 'low-memory hotfix waiter released a second normal dispatch'
  [[ "$box_calls" == 2 ]] || fail "hotfix and normal admission were not each sampled once per tick (calls=$box_calls)"
  rm -f "$LUNA_SLOTS"/wait-*
  eval "$higher_priority_fn"; eval "$box_fn"; eval "$runs_fn"; eval "$cpu_fn"
}

if [[ -n "${SCHED_TEST_CASE:-}" ]]; then
  case "$SCHED_TEST_CASE" in
    priority_hold_admission) priority_admission_case; echo 'scheduler-gates.test.sh: priority_hold_admission PASS'; exit 0 ;;
    priority_admission_pacing) priority_admission_pacing_case; echo 'scheduler-gates.test.sh: priority_admission_pacing PASS'; exit 0 ;;
    priority_hold_memory) priority_memory_case; echo 'scheduler-gates.test.sh: priority_hold_memory PASS'; exit 0 ;;
    claude_reviewer) claude_reviewer_case; echo 'scheduler-gates.test.sh: claude_reviewer PASS'; exit 0 ;;
    *) : ;;
  esac
fi

scheduler_gate_case_index=0
scheduler_gate_case_matched=false
scheduler_gate_run_case() {
  local case_name="$1" case_index="$scheduler_gate_case_index" case_fn start_s end_s
  scheduler_gate_case_index=$((scheduler_gate_case_index + 1))
  if [[ -n "${SCHED_TEST_CASE:-}" ]]; then
    [[ "${SCHED_TEST_CASE//-/_}" == "$case_name" ]] || return 0
    scheduler_gate_case_matched=true
  elif (( case_index % 20 != ${SCHED_TEST_PART:-0} )); then
    return 0
  fi
  case_fn="scheduler_gate_case_$case_name"
  start_s="$(date +%s)"
  "$case_fn"
  end_s="$(date +%s)"
  printf 'scheduler-gates.test.sh: case %s PASS duration_s=%s\n' "$case_name" "$((end_s - start_s))"
  [[ -z "${SCHED_TEST_CASE:-}" ]] || exit 0
}

scheduler_gate_case_review_target() (
# An approved predecessor can release a labelled dependent onto its PR head.
stack_sha=0123456789012345678901234567890123456789
dep_states_real="$(declare -f dep_states)"
pr_view_real="$(declare -f pr_view)"
stack_initial_branch_real="$(declare -f stack_initial_branch)"
dep_states() { printf '1\tOPEN\t\n'; }
stack_initial_branch() { return 0; }
# 8ca4eceaa 起批准的 stack 前驱从一拍 open-PR census（tick_prs）读 head，census 缺失才回退 gh pr view；
# 夹具按 census 应答，与生产路径一致（e5c021f3b 同款：新 API 调用由夹具回答）。
tick_prs_wrapper_def="$(declare -f tick_prs)"
tick_prs() { printf '[{"number":101,"headRefOid":"%s","headRefName":"agent/issue-1","isDraft":false,"title":"issue-1","labels":[],"body":"","statusCheckRollup":[]}]' "$stack_sha"; }
pr_view() {
  case "$2" in
    state) echo OPEN ;;
    headRefOid) echo "$stack_sha" ;;
  esac
}
# stack_approved_dependency reads the predecessor PR through gh (open-PR census, then gh pr view), not pr_view.
gh() {
  case "$1 $2" in
    'pr list') printf '[{"number":101,"headRefOid":"%s"}]\n' "$stack_sha" ;;
    'pr view') printf '{"state":"OPEN","headRefOid":"%s"}\n' "$stack_sha" ;;
    *) return 1 ;;
  esac
}
DEP_CHECK_SECONDS=0
printf '0\n' > "$A/dep-check.epoch"
units "$(jq -cn --arg sha "$stack_sha" '{units:[
  {id:"issue-1",issue:1,lane:"pr",pr:101,branch:"agent/issue-1",stage:"ready-to-merge",approved_sha:$sha,reviewed_pr_head:$sha,history:[]},
  {id:"issue-2",issue:2,lane:"pr",branch:"agent/issue-2",labels:["stack-pilot"],stage:"blocked-external",blocked_on:1,history:[]}
]}')"
release_dependency_blocks
[[ "$(field issue-2 .stage)" == implement-pending \
  && "$(field issue-2 '.history[-1].stage')" == stacked_on \
  && "$(field issue-2 '.history[-1].result')" == "issue-1@$stack_sha" \
  && "$(field issue-2 .stacked_on_sha)" == "$stack_sha" ]] \
  || fail 'approved predecessor did not dispatch its labelled dependent on the approved head'
printf '0\n' > "$A/dep-check.epoch"
units "$(jq -cn --arg sha "$stack_sha" '{units:[
  {id:"issue-1",issue:1,lane:"pr",pr:101,branch:"agent/issue-1",stage:"ready-to-merge",approved_sha:$sha,reviewed_pr_head:$sha,history:[]},
  {id:"issue-2",issue:2,lane:"pr",branch:"agent/issue-2",stage:"blocked-external",blocked_on:1,history:[]}
]}')"
release_dependency_blocks
[[ "$(field issue-2 .stage)" == blocked-external && "$(field issue-2 '.stacked_on // "none"')" == none ]] \
  || fail 'unit without the pilot label changed its dependency behavior'
stack_cfg_real="$CFG"; CFG="$(jq '.stacking.enabled=false' <<<"$CFG")"
printf '0\n' > "$A/dep-check.epoch"
units "$(jq -cn --arg sha "$stack_sha" '{units:[
  {id:"issue-1",issue:1,lane:"pr",pr:101,branch:"agent/issue-1",stage:"ready-to-merge",approved_sha:$sha,reviewed_pr_head:$sha,history:[]},
  {id:"issue-2",issue:2,lane:"pr",branch:"agent/issue-2",labels:["stack-pilot"],stage:"blocked-external",blocked_on:1,history:[]}
]}')"
release_dependency_blocks
[[ "$(field issue-2 .stage)" == blocked-external && "$(field issue-2 '.stacked_on // "none"')" == none ]] \
  || fail 'the autopilot stacking switch did not disable the pilot label'
CFG="$stack_cfg_real"
printf '0\n' > "$A/dep-check.epoch"
eval "$dep_states_real"
eval "$pr_view_real"
eval "$stack_initial_branch_real"
eval "$tick_prs_wrapper_def"
feature_repo="$(cd "$script_dir/../.." && pwd -P)"
unset -f gh

# Fetching a review target must leave only the object in the clone, not a PR remote-tracking ref.
pr_fetch_fixture="$fixture/pr-fetch"
mkdir -p "$pr_fetch_fixture"
command git init -q --bare "$pr_fetch_fixture/remote.git"
command git init -q -b main "$pr_fetch_fixture/source"
command git -C "$pr_fetch_fixture/source" config user.email t@example.invalid
command git -C "$pr_fetch_fixture/source" config user.name t
mkdir -p "$pr_fetch_fixture/source/packages/fixture" "$pr_fetch_fixture/source/packages/dependent"
cat > "$pr_fetch_fixture/source/pnpm-workspace.yaml" <<'YAML'
packages:
  - packages/*
YAML
cat > "$pr_fetch_fixture/source/package.json" <<'JSON'
{"private":true}
JSON
cat > "$pr_fetch_fixture/source/packages/fixture/package.json" <<'JSON'
{"name":"@stub/fixture","version":"1.0.0","scripts":{"test":"vitest run"}}
JSON
cat > "$pr_fetch_fixture/source/packages/dependent/package.json" <<'JSON'
{"name":"@stub/dependent","version":"1.0.0","scripts":{"test":"vitest run"},"dependencies":{"@stub/fixture":"workspace:*"}}
JSON
command git -C "$pr_fetch_fixture/source" add package.json pnpm-workspace.yaml packages/fixture/package.json packages/dependent/package.json
command git -C "$pr_fetch_fixture/source" commit -q -m base
pr_fetch_base="$(command git -C "$pr_fetch_fixture/source" rev-parse HEAD)"
command git -C "$pr_fetch_fixture/source" remote add origin "$pr_fetch_fixture/remote.git"
command git -C "$pr_fetch_fixture/source" push -q origin main
command git --git-dir="$pr_fetch_fixture/remote.git" symbolic-ref HEAD refs/heads/main
command git -C "$pr_fetch_fixture/source" checkout -q -b topic
command git -C "$pr_fetch_fixture/source" commit -q --allow-empty -m PR-head
pr_fetch_head="$(command git -C "$pr_fetch_fixture/source" rev-parse HEAD)"
command git -C "$pr_fetch_fixture/source" push -q origin HEAD:refs/heads/topic
command git --git-dir="$pr_fetch_fixture/remote.git" update-ref refs/pull/40/head "$pr_fetch_head"
command git clone -q "$pr_fetch_fixture/remote.git" "$pr_fetch_fixture/clone"
checkout_pr_head "$pr_fetch_fixture/clone" 40 "$pr_fetch_head" "$pr_fetch_head" || fail 'checkout_pr_head failed'
if command git -C "$pr_fetch_fixture/clone" show-ref --verify --quiet refs/remotes/origin/pr/40; then
  fail 'review fetch retained a PR remote-tracking ref'
fi
command git --git-dir="$pr_fetch_fixture/remote.git" update-ref refs/pull/40/head "$pr_fetch_base"
if checkout_pr_head "$pr_fetch_fixture/clone" 40 "$pr_fetch_head" "$pr_fetch_head"; then
  fail 'review checkout accepted a PR head that moved after observation'
fi
command git --git-dir="$pr_fetch_fixture/remote.git" update-ref refs/pull/40/head "$pr_fetch_head"
command git -C "$pr_fetch_fixture/clone" config user.email t@example.invalid
command git -C "$pr_fetch_fixture/clone" config user.name t
command git -C "$pr_fetch_fixture/clone" checkout -q -b local-repair "$pr_fetch_head"
command git -C "$pr_fetch_fixture/clone" commit -q --allow-empty -m local-repair
pr_fetch_candidate="$(command git -C "$pr_fetch_fixture/clone" rev-parse HEAD)"
checkout_pr_head "$pr_fetch_fixture/clone" 40 "$pr_fetch_candidate" "$pr_fetch_head" \
  || fail 'review checkout rejected a local repair descendant of the observed PR head'
[[ "$(command git -C "$pr_fetch_fixture/clone" rev-parse HEAD)" == "$pr_fetch_candidate" ]] \
  || fail 'review clone did not check out the local repair candidate'

precheck_clone="$pr_fetch_fixture/precheck-clone"
command git clone -q "$pr_fetch_fixture/remote.git" "$precheck_clone"

command git -C "$pr_fetch_fixture/source" checkout -q main
command git -C "$pr_fetch_fixture/source" commit -q --allow-empty -m main-update
pr_fetch_main_update="$(command git -C "$pr_fetch_fixture/source" rev-parse HEAD)"
command git -C "$pr_fetch_fixture/source" push -q origin main
command git -C "$precheck_clone" fetch -q origin main
if ! ( ROOT="$precheck_clone"; pr_behind_main 40 "$pr_fetch_head" ); then
  fail 'slot sync did not identify a PR head behind main'
fi
command git --git-dir="$pr_fetch_fixture/remote.git" update-ref refs/pull/40/head "$pr_fetch_base"
if ( ROOT="$precheck_clone"; pr_behind_main 40 "$pr_fetch_head" ); then
  fail 'slot sync accepted a PR head that moved after observation'
fi

command git -C "$pr_fetch_fixture/source" checkout -q topic
command git -C "$pr_fetch_fixture/source" merge -q --no-ff main -m update-branch
pr_fetch_updated_head="$(command git -C "$pr_fetch_fixture/source" rev-parse HEAD)"
command git -C "$pr_fetch_fixture/source" push -q origin HEAD:refs/heads/topic
command git --git-dir="$pr_fetch_fixture/remote.git" update-ref refs/pull/40/head "$pr_fetch_updated_head"
( ROOT="$precheck_clone"; approval_carries 40 "$pr_fetch_head" "$pr_fetch_updated_head" ) \
  || fail 'approval was not carried across a clean main update'
if command git -C "$precheck_clone" show-ref --verify --quiet refs/remotes/origin/pr/40; then
  fail 'approval check retained a PR remote-tracking ref'
fi
command git --git-dir="$pr_fetch_fixture/remote.git" update-ref refs/pull/40/head "$pr_fetch_base"
if ( ROOT="$precheck_clone"; approval_carries 40 "$pr_fetch_head" "$pr_fetch_updated_head" ); then
  fail 'approval was carried after the PR head moved'
fi

)
scheduler_gate_run_case review_target

scheduler_gate_case_verdict_parser() (
scheduler_gate_policy_fixture
# ---------- 结论解析：只认唯一的整行 VERDICT；旧报告和统一契约都可读 ----------
r="$fixture/r.md"
printf '总结论（APPROVE / REQUEST-CHANGES / BLOCK）\n' > "$r"; [[ -z "$(verdict_of "$r")" ]] || fail 'template echo parsed as a verdict'
printf '不能 APPROVE，需要修改\n' > "$r"; [[ -z "$(verdict_of "$r")" ]] || fail 'prose APPROVE parsed as a verdict'
printf 'VERDICT: APPROVE / VERDICT: BLOCK\n' > "$r"; [[ -z "$(verdict_of "$r")" ]] || fail 'echoed option list parsed as a verdict'
printf 'VERDICT: APPROVE\nVERDICT: BLOCK\n' > "$r"; [[ -z "$(verdict_of "$r")" ]] || fail 'conflicting verdicts accepted'
printf '**VERDICT: REQUEST-CHANGES**\nbody\n' > "$r"; [[ "$(verdict_of "$r")" == NOT_READY ]] || fail 'legacy bold verdict line not parsed'
printf '# VERDICT: APPROVE\n' > "$r"; [[ "$(verdict_of "$r")" == READY ]] || fail 'legacy heading verdict line not parsed'
printf 'VERDICT: READY\n' > "$r"; [[ "$(verdict_of "$r")" == READY ]] || fail 'canonical ready verdict not parsed'
printf 'VERDICT: NOT_READY\n' > "$r"; [[ "$(verdict_of "$r")" == NOT_READY ]] || fail 'canonical not-ready verdict not parsed'
printf 'VERDICT: INPUT_INCOMPLETE\n' > "$r"; [[ "$(verdict_of "$r")" == INPUT_INCOMPLETE ]] || fail 'canonical incomplete verdict not parsed'
printf '## Verdict\nNOT_READY\n\n## Findings\n' > "$r"; [[ "$(verdict_of "$r")" == NOT_READY ]] || fail 'bare verdict under a Verdict heading not parsed'
printf '## Verdict\n**READY**\n' > "$r"; [[ "$(verdict_of "$r")" == READY ]] || fail 'bold bare verdict under a Verdict heading not parsed'
printf '## Verdict\nREADY once F1 is fixed\n' > "$r"; [[ -z "$(verdict_of "$r")" ]] || fail 'prose under a Verdict heading parsed as a verdict'
cat > "$r" <<'EOF'
Review report without a verdict line.

```review-findings
{"findings":[{"id":"F3","severity":"P1","file":"packages/example-pack/src/order-entry.ts","line":945,"rule":"Defect","status":"open","summary":"order-revision-3618 fails for the stated region.","introduced_by":"candidate","base_evidence":"The failing revision is present on the reviewed candidate.","rerun_command":"pnpm vitest run a","rerun_output":"FAIL a expected 1 got 2"}],"dispositions":[]}
```
EOF
[[ "$(verdict_of "$r")" == NOT_READY ]] || fail 'missing verdict with an open P1 finding was not classified NOT_READY'
sed 's/"severity":"P1"/"severity":"P2"/' "$r" > "$r.p2"
[[ -z "$(verdict_of "$r.p2")" ]] || fail 'open P2 finding was treated as a missing-verdict fallback'
sed 's/"status":"open"/"status":"resolved"/' "$r" > "$r.resolved"
[[ -z "$(verdict_of "$r.resolved")" ]] || fail 'resolved P1 finding was treated as a missing-verdict fallback'
{ printf 'VERDICT: READY\nVERDICT: NOT_READY\n'; cat "$r"; } > "$r.conflicting"
[[ -z "$(verdict_of "$r.conflicting")" ]] || fail 'conflicting explicit verdicts were overridden by findings'

)
scheduler_gate_run_case verdict_parser

scheduler_gate_case_review_refill() (
scheduler_gate_policy_fixture
# ---------- 回收：批准绑定被评审的 head，会话按角色分存 ----------
alive() { [[ " ${ALIVE_PIDS:-} " == *" $1 "* ]]; }
units '{"units":[{"id":"pr-1","pr":1,"stage":"review","history":[]}]}'
printf 'VERDICT: APPROVE\n' > "$sup/review-1-T1.md"
printf 'session id: 11111111-2222-3333-4444-555555555555\n' > "$sup/review-1-T1.worker.log"
jq -n --arg sha "$H1" --arg pr_head "$H2" '{workers:[{pid:4242,unit:"pr-1",type:"review",log:"review-1-T1.worker.log",report:"review-1-T1.md",sha:$sha,pr_head:$pr_head}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-1 .stage)" == ready-to-merge ]] || fail 'APPROVE did not reach ready-to-merge'
[[ "$(field pr-1 .approved_sha)" == "$H1" && "$(field pr-1 .reviewed_sha)" == "$H1" \
  && "$(field pr-1 .reviewed_pr_head)" == "$H2" ]] || fail 'approved candidate and observed PR head were not recorded independently'
[[ "$(field pr-1 .review_report)" == review-1-T1.md ]] || fail 'review report not recorded'
[[ "$(field pr-1 '.session_ids.review')" == 11111111-2222-3333-4444-555555555555 ]] || fail 'review session not stored under review role'
[[ "$(jq -r '.workers[0].harvested' "$WORKERS")" == true ]] || fail 'worker not marked harvested'

# 补派的本地收割（harvest_workers true）：带报告的 review、rereview、repair 立即收，释放槽位；land、无报告和仍在跑的留给慢拍；每次最多 2 个。
reject_block_local='{"findings":[{"id":"F1","severity":"P1","file":"src/a.ts","line":4,"rule":"Defect","status":"open","summary":"x","introduced_by":"candidate","base_evidence":"absent in base","rerun_command":"pnpm vitest run a","rerun_output":"FAIL a"}],"dispositions":[]}'
units '{"units":[{"id":"pr-31","pr":31,"stage":"review","history":[]},{"id":"pr-32","pr":32,"stage":"rereview","hotpatch":true,"history":[]},{"id":"pr-33","pr":33,"stage":"repair","history":[]}]}'
printf 'VERDICT: READY\n' > "$sup/review-31.md"
printf 'VERDICT: NOT_READY\n\n```review-findings\n%s\n```\n' "$reject_block_local" > "$sup/review-32.md"
printf 'repaired F1\n' > "$sup/repair-33.md"
jq -n --arg sha "$H1" --arg pr_head "$H2" '{workers:[
  {pid:4251,unit:"pr-31",type:"review",log:"x.log",report:"review-31.md",sha:$sha,pr_head:$pr_head},
  {pid:4252,unit:"pr-32",type:"rereview",log:"x.log",report:"review-32.md",sha:$sha,pr_head:$pr_head},
  {pid:4253,unit:"pr-33",type:"repair",log:"x.log",report:"repair-33.md",sha:$sha}]}' > "$WORKERS"
harvest_workers true || :
[[ "$(field pr-31 .stage)" == ready-to-merge && "$(field pr-31 .approved_sha)" == "$H1" ]] || fail 'refill did not harvest a finished review worker'
[[ "$(field pr-32 .stage)" == repair-pending ]] || fail 'refill did not harvest a finished rereview worker'
[[ "$(field pr-33 .stage)" == repair ]] || fail 'refill harvested a third worker past its cap of 2'
harvest_workers true || :
[[ "$(field pr-33 .stage)" == rereview-pending ]] || fail "refill did not harvest a finished repair worker ($(jq -c '.units[2]' "$UNITS"))"
# 留给慢拍：land 报告、没有报告的 review、仍在运行的 review；超过 2 个的第三个等下一次补派。
units '{"units":[{"id":"pr-41","pr":41,"stage":"landing","history":[]},{"id":"pr-42","pr":42,"stage":"review","history":[]},{"id":"pr-43","pr":43,"stage":"review","history":[]},{"id":"pr-44","pr":44,"stage":"review","history":[]},{"id":"pr-45","pr":45,"stage":"review","history":[]},{"id":"pr-46","pr":46,"stage":"review","history":[]}]}'
printf 'LANDED %s\n' "$H1" > "$sup/land-41.md"
printf 'VERDICT: READY\n' > "$sup/review-43.md"; printf 'VERDICT: READY\n' > "$sup/review-44.md"
printf 'VERDICT: READY\n' > "$sup/review-45.md"; printf 'VERDICT: READY\n' > "$sup/review-46.md"; rm -f "$sup/review-42.md"
jq -n --arg sha "$H1" --arg pr_head "$H2" '{workers:[
  {pid:4261,unit:"pr-41",type:"land",log:"x.log",report:"land-41.md",sha:$sha},
  {pid:4262,unit:"pr-42",type:"review",log:"x.log",report:"review-42.md",sha:$sha,pr_head:$pr_head},
  {pid:4263,unit:"pr-43",type:"review",log:"x.log",report:"review-43.md",sha:$sha,pr_head:$pr_head},
  {pid:4264,unit:"pr-44",type:"review",log:"x.log",report:"review-44.md",sha:$sha,pr_head:$pr_head},
  {pid:4265,unit:"pr-45",type:"review",log:"x.log",report:"review-45.md",sha:$sha,pr_head:$pr_head},
  {pid:4266,unit:"pr-46",type:"review",log:"x.log",report:"review-46.md",sha:$sha,pr_head:$pr_head}]}' > "$WORKERS"
ALIVE_PIDS=4263; harvest_workers true || :; ALIVE_PIDS=
[[ "$(field pr-41 .stage)" == landing && "$(field pr-42 .stage)" == review && "$(field pr-43 .stage)" == review ]] \
  || fail 'refill harvested a land, report-less or still-running worker'
[[ "$(jq -r '[.workers[] | select(.harvested == true) | .unit] | sort | join(",")' "$WORKERS")" == pr-44,pr-45 ]] \
  || fail "refill did not stop at 2 harvests ($(jq -c '[.workers[] | select(.harvested == true) | .unit]' "$WORKERS"))"
ALIVE_PIDS=; harvest_workers || :
[[ "$(field pr-41 .stage)" != landing && "$(field pr-46 .stage)" == ready-to-merge ]] || fail 'the slow tick did not harvest what the refill left'

)
scheduler_gate_run_case review_refill

scheduler_gate_case_review_findings() (
scheduler_gate_policy_fixture
scheduler_gate_findings_fixture
review_findings_subcase="${SCHED_TEST_SUBCASE:-all}"
if [[ "$review_findings_subcase" == all || "$review_findings_subcase" == verdict ]]; then
# 无 VERDICT 行的报告：绝不 APPROVE；第一次重评一次，第二次才转人工
units '{"units":[{"id":"pr-2","pr":2,"stage":"review","history":[]}]}'
printf 'looks fine, APPROVE\n' > "$sup/review-2-T1.md"
jq -n --arg sha "$H1" '{workers:[{pid:4243,unit:"pr-2",type:"review",log:"x.log",report:"review-2-T1.md",sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-2 .stage)" == review-pending && "$(field pr-2 '.approved_sha // "none"')" != "$H1" ]] || fail 'report without VERDICT line was not rerun once'
units '{"units":[{"id":"pr-2","pr":2,"stage":"review","history":[{"stage":"verdict-missing"}]}]}'
jq -n --arg sha "$H1" '{workers:[{pid:4243,unit:"pr-2",type:"review",log:"x.log",report:"review-2-T1.md",sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-2 .stage)" == supervisor-review && "$(field pr-2 '.approved_sha // "none"')" != "$H1" ]] || fail 'second report without VERDICT line was not escalated'

# 打回/BLOCK/转人工的 PR head 不会原样合并：排队中的 CI 立即取消；热修单元不取消
cancel_stub="$(declare -f cancel_branch_runs)"; CANCELS=()
cancel_branch_runs() { CANCELS+=("$1|$2"); }
pr_view_stub="$(declare -f pr_view)"; pr_view() { [[ "$2" == headRefName ]] && echo fix/branch; }
units '{"units":[{"id":"pr-3","pr":3,"stage":"review","history":[]},{"id":"pr-4","pr":4,"stage":"review","hotpatch":true,"history":[]}]}'
# 带合规发现块的打回才进修复（无块的打回走 review-findings-missing 重问，不取消 CI）。
reject_block='{"findings":[{"id":"F1","severity":"P1","file":"src/a.ts","line":4,"rule":"Defect","status":"open","summary":"x","introduced_by":"candidate","base_evidence":"absent in base","rerun_command":"pnpm vitest run a","rerun_output":"FAIL a"}],"dispositions":[]}'
printf 'VERDICT: REQUEST-CHANGES\n\n```review-findings\n%s\n```\n' "$reject_block" > "$sup/review-3-T1.md"
printf 'VERDICT: REQUEST-CHANGES\n\n```review-findings\n%s\n```\n' "$reject_block" > "$sup/review-4-T1.md"
jq -n --arg sha "$H1" '{workers:[{pid:4244,unit:"pr-3",type:"review",log:"x.log",report:"review-3-T1.md",sha:$sha},{pid:4245,unit:"pr-4",type:"review",log:"x.log",report:"review-4-T1.md",sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-3 .stage)" == repair-pending && "${CANCELS[*]:-}" == "fix/branch|review requested changes; head will change" ]] || fail "request-changes did not cancel the PR's queued CI, or a hot patch was cancelled (${CANCELS[*]:-none})"
CANCELS=(); to_supervisor pr-3 "x" >/dev/null
[[ "${CANCELS[*]:-}" == "fix/branch|parked for the supervisor" ]] || fail 'supervisor escalation did not cancel the PR CI'
[[ "$(field pr-3 '.history[-1].decision.decision')" == 'Hand off to supervisor' \
  && "$(field pr-3 '.history[-1].decision.why')" == x \
  && "$(field pr-3 '.history[-1].decision.evidence')" == x \
  && "$(field pr-3 '.history[-1].decision.rejected[0]')" == 'Continue automated handling' \
  && "$(field pr-3 '.history[-1].decision.owner')" == scheduler ]] || fail 'supervisor handoff did not record its structured decision'

# 打回时把结构化发现记进台账（.review_findings，每次打回一条）：只记 P0/P1 及其状态；块缺失或畸形记为 missing。
# 缺块/畸形块的打回不再进修复：先同 head 重问一次（history 记 review-findings-missing），重问再失败转 supervisor。
issue_2741_report='review-4005-20261028T182435Z.md'
cat > "$sup/$issue_2741_report" <<'EOF'
Review of order-revision-3618. The deterministic self-check was red.

```review-findings
{"findings":[{"id":"F3","severity":"P1","file":"packages/example-pack/src/order-entry.ts","line":945,"rule":"Defect","status":"open","summary":"order-revision-3618 fails for the stated region.","introduced_by":"candidate","base_evidence":"The failing revision is present on the reviewed candidate.","rerun_command":"pnpm vitest run a","rerun_output":"FAIL a expected 1 got 2"}],"dispositions":[]}
```
EOF
issue_2741_gh_saved="$(declare -f gh 2>/dev/null || true)"; ISSUE_2741_COMMENTS=()
gh() { [[ "$1 $2" != 'issue comment' ]] || ISSUE_2741_COMMENTS+=("$*"); return 0; }
units "$(jq -cn --argjson history '[{"stage":"supervisor-escalated","result":"review worker tool denial"},{"stage":"verdict-missing","result":"review-4005-20261028T182435Z.md"}]' \
  '{units:[{id:"issue-2741",issue:2741,stage:"review",self_check_status:"red",self_check_output:"self-check failed: order-revision-3618",history:$history}]}')"
jq -n --arg report "$issue_2741_report" --arg sha "$H1" \
  '{workers:[{pid:439400,unit:"issue-2741",type:"review",log:"issue-2741.worker.log",report:$report,sha:$sha}]}' > "$WORKERS"
harvest_workers || :
if [[ -n "$issue_2741_gh_saved" ]]; then eval "$issue_2741_gh_saved"; else unset -f gh; fi
[[ "$(field issue-2741 .stage)" == repair-pending \
  && "$(field issue-2741 .repair_hint)" == *F3* \
  && "$(field issue-2741 .repair_hint)" == *order-revision-3618* \
  && "$(field issue-2741 '.history[-1].stage')" == review-request-changes \
  && "$(field issue-2741 '.review_findings[0].findings[0].id')" == F3 \
  && ${#ISSUE_2741_COMMENTS[@]} == 0 ]] \
  || fail "issue-2741 missing-verdict replay did not enter repair with F3 and no comment (stage=$(field issue-2741 .stage), hint=$(field issue-2741 .repair_hint), comments=${ISSUE_2741_COMMENTS[*]:-none})"

# A real needs-info decision from finish-first writes both the comment and label; unreachable states are parked without a question.
mkdir -p "$AGENT_HOME/state"
printf '%s\n' '{"state":"finish-first"}' > "$AGENT_HOME/state/2742.json"
printf '%s\n' '{"state":"awaiting-release"}' > "$AGENT_HOME/state/2743.json"
printf '%s\n' '{"state":"finish-first","tracker_parent":true}' > "$AGENT_HOME/state/2744.json"
scheduler_issue_transition_saved="$(declare -f scheduler_issue_transition)"
needs_info_gh_saved="$(declare -f gh 2>/dev/null || true)"
NEEDS_INFO_ACTIONS=()
gh() {
  if [[ "$1 $2" == 'issue comment' ]]; then NEEDS_INFO_ACTIONS+=("comment:$3"); fi
  return 0
}
scheduler_issue_transition() {
  local issue="$1" to="$2" reason="$3" state_file="$AGENT_HOME/state/$1.json"
  scheduler_issue_transition_allowed "$issue" "$to" "$reason" || return 1
  jqf --arg state "$to" '.state=$state' "$state_file" > "$state_file.tmp" && mv "$state_file.tmp" "$state_file"
  NEEDS_INFO_ACTIONS+=("label:$issue:$to")
}
scheduler_issue_needs_info_transition_after_comment() {
  [[ $# == 6 ]] || return 64
  local issue="$1" expected_from="$6" state_file="$AGENT_HOME/state/$1.json"
  local last_action_index=$(( ${#NEEDS_INFO_ACTIONS[@]} - 1 ))
  (( last_action_index >= 0 )) || return 1
  [[ "${NEEDS_INFO_ACTIONS[$last_action_index]}" == "comment:$issue" \
    && "$(jqf -r .state "$state_file")" == "$expected_from" ]] || return 1
  scheduler_issue_transition "$issue" needs-info supervisor-needs-info
}
scheduler_issue_transition_allowed 2742 needs-info supervisor-needs-info \
  || fail 'finish-first did not permit the needs-info transition'
if scheduler_issue_transition_allowed 2742 needs-info unrelated; then
  fail 'finish-first needs-info transition accepted a non-supervisor reason'
fi
units '{"units":[{"id":"issue-2742","issue":2742,"stage":"supervisor-review","history":[]}]}'
supervisor_needs_info issue-2742 'Which contract version is required?' 'arbiter found a missing product requirement'
[[ "$(jqf -r .state "$AGENT_HOME/state/2742.json")" == needs-info \
  && "$(field issue-2742 .stage)" == needs-human \
  && "${NEEDS_INFO_ACTIONS[*]}" == 'comment:2742 label:2742:needs-info' ]] \
  || fail "finish-first needs-info did not land the question and label together (state=$(jqf -r .state "$AGENT_HOME/state/2742.json"), unit=$(field issue-2742 .stage), actions=${NEEDS_INFO_ACTIONS[*]:-none})"
NEEDS_INFO_ACTIONS=()
units '{"units":[{"id":"issue-2743","issue":2743,"stage":"supervisor-review","history":[]}]}'
supervisor_needs_info issue-2743 'Which contract version is required?' 'arbiter asked for a requirement'
[[ "$(jqf -r .state "$AGENT_HOME/state/2743.json")" == awaiting-release \
  && "$(field issue-2743 .stage)" == parked \
  && "$(field issue-2743 '.history[-1].stage')" == supervisor-park \
  && ${#NEEDS_INFO_ACTIONS[@]} == 0 ]] \
  || fail "unreachable needs-info transition posted a question or was not parked (state=$(jqf -r .state "$AGENT_HOME/state/2743.json"), unit=$(field issue-2743 .stage), actions=${NEEDS_INFO_ACTIONS[*]:-none})"
NEEDS_INFO_ACTIONS=()
units '{"units":[{"id":"issue-2744","issue":2744,"stage":"supervisor-review","history":[]}]}'
supervisor_needs_info issue-2744 'Which contract version is required?' 'arbiter asked for a requirement'
[[ "$(jqf -r .state "$AGENT_HOME/state/2744.json")" == finish-first \
  && "$(field issue-2744 .stage)" == parked \
  && ${#NEEDS_INFO_ACTIONS[@]} == 0 ]] \
  || fail "tracker parent was asked despite refusing active state labels (unit=$(field issue-2744 .stage), actions=${NEEDS_INFO_ACTIONS[*]:-none})"
eval "$scheduler_issue_transition_saved"
if [[ -n "$needs_info_gh_saved" ]]; then eval "$needs_info_gh_saved"; else unset -f gh; fi
fi

if [[ "$review_findings_subcase" == all || "$review_findings_subcase" == record ]]; then
findings_report rf-1-T1.md "$good_block"
harvest_rc pr-f1 rf-1-T1.md
[[ "$(field pr-f1 .stage)" == repair-pending ]] || fail 'a rejection with a findings block did not reach repair-pending'
[[ "$(field pr-f1 '.review_findings | length')" == 1 \
  && "$(field pr-f1 '.review_findings[0].findings | map(.id) | join(",")')" == F1,F2 \
  && "$(field pr-f1 '.review_findings[0].all_findings | map(.id) | join(",")')" == F1,F2,F3 \
  && "$(field pr-f1 '.review_findings[0].all_findings[2].severity')" == P3 ]] \
  || fail "blocking and complete finding IDs were not recorded per round: $(field pr-f1 '.review_findings | tojson')"
[[ "$(field pr-f1 '.review_findings[0].at')" == "$STAMP" ]] || fail 'findings record lacks the rejection time'
[[ "$(field pr-f1 '.history[-1].reason // empty')" == Defect ]] || fail 'review-request-changes history lacks its finding category'
findings_report rf-2-T1.md "$good_block"
harvest_rc pr-f2 rf-2-T1.md rereview
[[ "$(field pr-f2 '.review_findings[0].block')" == ok && "$(field pr-f2 .stage)" == repair-pending ]] || fail 'a rereview rejection was not recorded like a review rejection'
# 同一发现类别在第二个单元复现时只开一张机械规则工单（经 pipeline-issue-upsert，stub 记下参数）。
class_log="$fixture/class-upsert.log"; : > "$class_log"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$class_log" > "$fixture/class-upsert.sh"
class_prev_upsert="${REVIEW_CLASS_UPSERT:-}"; class_prev_state="${REVIEW_CLASS_STATE:-}"
export REVIEW_CLASS_UPSERT="$fixture/class-upsert.sh" REVIEW_CLASS_STATE="$fixture/class-state-e2e.json"
findings_report rc-1-T1.md "$good_block"; harvest_rc pr-c1 rc-1-T1.md
[[ ! -s "$class_log" ]] || fail 'a first sighting opened a rule ticket'
findings_report rc-2-T1.md "$good_block"; harvest_rc pr-c2 rc-2-T1.md
# F1 has no reviewer class, so review_finding_class_key hashes its rule, file and 20-line range (0d47bf3).
class_expected="finding-$(printf '%s' '["defect","src/a.ts",41,60]' | sha1sum | cut -c1-12)"
[[ "$(wc -l < "$class_log")" == 1 && "$(cat "$class_log")" == *"--class review-$class_expected "* ]] || fail "second unit did not open exactly one rule ticket: $(cat "$class_log")"
export REVIEW_CLASS_UPSERT="$class_prev_upsert" REVIEW_CLASS_STATE="$class_prev_state"
findings_report rf-3-T1.md '[]'
harvest_rc pr-f3 rf-3-T1.md
[[ "$(field pr-f3 '.review_findings[0] | [.block, (.findings | length)] | tojson')" == '["ok",0]' ]] || fail 'an empty findings block was not recorded as present with no findings'
# Legacy array reports on disk still deserialize, with attribution left unknown rather than invented.
findings_report rf-legacy-T1.md '[{"id":"F1","severity":"P1","file":"src/old.ts","line":3,"status":"open"}]'
harvest_rc pr-legacy rf-legacy-T1.md
[[ "$(field pr-legacy '.review_findings[0] | [.block, .findings[0].introduced_by, .findings[0].base_evidence] | tojson')" == '["ok",null,null]' ]] \
  || fail 'a legacy findings array was not preserved as unattributed history'
fi

if [[ "$review_findings_subcase" == all || "$review_findings_subcase" == validation ]]; then
# 缺失、畸形一律记 missing（findings 为空），且绝不带着零发现进修复：第一次重问（review-pending + 契约重问标记）
findings_report rf-4-T1.md ''
harvest_rc pr-f4 rf-4-T1.md
[[ "$(field pr-f4 '.review_findings[0] | [.block, (.findings | length)] | tojson')" == '["missing",0]' \
  && "$(field pr-f4 .stage)" == review-pending \
  && "$(field pr-f4 '.history[-1].stage')" == review-findings-missing \
  && -z "$(field pr-f4 '.repair_hint // empty')" ]] \
  || fail 'a rejection without a findings block entered repair instead of one re-ask'
# 重问再失败：按评审失败转 supervisor，不当成本轮结论
findings_report rf-4b-T1.md ''
units '{"units":[{"id":"pr-f4b","stage":"review","history":[{"stage":"review-findings-missing","result":"rf-4a.md"}]}]}'
jq -n --arg u pr-f4b --arg r rf-4b-T1.md --arg sha "$H1" '{workers:[{pid:4301,unit:$u,type:"review",log:"x.log",report:$r,sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-f4b '.history[-1].stage')" == supervisor-escalated && "$(field pr-f4b .stage)" == supervisor-review ]] \
  || fail "a second unparseable rejection was not treated as a review failure (stage=$(field pr-f4b .stage))"
n=0
for bad in 'not json' '{"id":"F1"}' '[{"id":"F1","severity":"P1","line":42,"status":"open"}]' '[{"id":"F1","severity":"P9","file":"a.ts","line":1,"status":"open"}]' \
  '[{"id":"F1","severity":"P1","file":"a.ts","line":"42","status":"open"}]' '[{"id":"F1","severity":"P1","file":"a.ts","line":1,"status":"maybe"}]'; do
  n=$((n+1)); findings_report "rf-bad-$n-T1.md" "$bad"; harvest_rc "pr-fb$n" "rf-bad-$n-T1.md"
  [[ "$(field "pr-fb$n" '.review_findings[0].block')" == missing && "$(field "pr-fb$n" .stage)" == review-pending ]] || fail "malformed findings block not counted as missing or not re-asked: $bad"
done
bad_canonical='{"findings":[{"id":"F1","severity":"P1","file":"a.ts","line":1,"rule":"Defect","status":"open","summary":"x","introduced_by":"candidate"}],"dispositions":[]}'
findings_report rf-bad-canonical-T1.md "$bad_canonical"
harvest_rc pr-bad-canonical rf-bad-canonical-T1.md
[[ "$(field pr-bad-canonical '.review_findings[0].block')" == missing ]] \
  || fail 'a canonical finding without base evidence was accepted'
# A canonical finding without a rerunnable command and its output is dropped, not counted; the drop stays visible.
# Pre-contract objects (no rerun fields at all) take the same path: accepted as a block, every finding dropped.
unverified_block="$(jq -c '.findings += [(.findings[0] | .id="F9" | .severity="P2" | del(.rerun_output)), (.findings[0] | .id="F8" | .severity="P3" | .rerun_command="  " | del(.rerun_output))]' <<<"$good_block")"
findings_report rf-drop-T1.md "$unverified_block"
harvest_rc pr-drop rf-drop-T1.md
[[ "$(field pr-drop '.review_findings[0] | [.block, (.findings|map(.id)|join(",")), (.all_findings|map(.id)|join(",")), .dropped, (.dropped_findings|map(.id)|join(","))] | tojson')" == '["ok","F1,F2","F1,F2,F3",2,"F9,F8"]' \
  && "$(field pr-drop '.review_findings[0].dropped_findings[0].reason')" == 'no rerunnable evidence: missing rerun_output' ]] \
  || fail "findings without rerun evidence were not dropped and counted: $(field pr-drop '.review_findings[0] | tojson')"
findings_report rf-precontract-T1.md "$(jq -c '.findings |= map(.severity="P2" | del(.rerun_command,.rerun_output))' <<<"$good_block")"
harvest_rc pr-precontract rf-precontract-T1.md
[[ "$(field pr-precontract '.review_findings[0] | [.block, (.findings|length), .dropped] | tojson')" == '["ok",0,3]' ]] \
  || fail 'a pre-contract report was not dropped finding by finding'
{ printf 'VERDICT: REQUEST-CHANGES\n\n%sreview-findings\n[{"id":"F1","severity":"P1","file":"a.ts","line":1,"status":"open"}]\n' "$fence"; } > "$sup/rf-open-T1.md"
harvest_rc pr-fopen rf-open-T1.md
[[ "$(field pr-fopen '.review_findings[0].block')" == missing ]] || fail 'a findings block that is never closed was accepted'
# 有块：进修复并带修复提示；无块：同 head 重问，绝不进修复、不带提示
findings_report rf-5-T1.md "$good_block"; harvest_rc pr-same rf-5-T1.md
[[ "$(field pr-same .stage)" == repair-pending && "$(field pr-same '.repair_hint // empty')" == 'F1 src/a.ts:42 — x' ]] \
  || fail "a rejection with findings did not reach repair with its hint (stage=$(field pr-same .stage))"
findings_report rf-5-T1.md ''; harvest_rc pr-same rf-5-T1.md
[[ "$(field pr-same .stage)" == review-pending \
  && "$(field pr-same '.history[-1].stage')" == review-findings-missing \
  && -z "$(field pr-same '.repair_hint // empty')" ]] \
  || fail "a rejection without findings reached repair instead of a re-ask (stage=$(field pr-same .stage))"
fi


)
scheduler_gate_run_case review_findings

scheduler_gate_case_review_finding_contracts() (
scheduler_gate_policy_fixture
scheduler_gate_findings_fixture
cancel_stub="$(declare -f cancel_branch_runs)"; CANCELS=()
cancel_branch_runs() { CANCELS+=("$1|$2"); }
pr_view_stub="$(declare -f pr_view)"; pr_view() { [[ "$2" == headRefName ]] && echo fix/branch; }
# ---- 契约测试：两个评审后端（codex 文件报告、claude stdout 报告）的真实报告形状都过同一个解析器 ----
# claude 后端 11-03 观测形状（review-5027）：文件级发现写成 line:0，一个不合 schema 的 finding 废掉整块。
claude_line0_block='{"findings":[{"id":"F1","severity":"P1","file":"packages/fleet-gateway/src/openai-compat/chat-completions.ts","line":1198,"rule":"Defect","status":"open","summary":"流式 Run 被浏览器会话启动阻塞。","introduced_by":"candidate","base_evidence":"origin/main 无此调用。","rerun_command":"git grep -n startComputerSessionForRun","rerun_output":"chat-completions.ts:1198"},{"id":"F5","severity":"P2","file":"packages/employee-runtime/Dockerfile","line":0,"rule":"Standards","status":"open","summary":"PR 正文 blast-radius 段不完整。","introduced_by":"candidate","base_evidence":"契约要求 level-4 证明。","rerun_command":"gh pr view 5027 --json body","rerun_output":"正文无该段"}],"dispositions":[]}'
findings_report rf-claude-line0-T1.md "$claude_line0_block"
harvest_rc pr-claude-line0 rf-claude-line0-T1.md
[[ "$(field pr-claude-line0 '.review_findings[0].block')" == missing && "$(field pr-claude-line0 .stage)" == review-pending ]] \
  || fail 'claude shape with a file-level line:0 finding was not rejected as missing and re-asked'
# 同一形状把文件级发现改 line:1 即合规：打回照常进修复
claude_line1_block="$(jq -c '.findings[1].line = 1' <<<"$claude_line0_block")"
findings_report rf-claude-line1-T1.md "$claude_line1_block"
harvest_rc pr-claude-line1 rf-claude-line1-T1.md
[[ "$(field pr-claude-line1 '.review_findings[0].block')" == ok && "$(field pr-claude-line1 .stage)" == repair-pending ]] \
  || fail 'claude shape with line:1 file-level findings was not accepted'
# codex 后端形状：canonical 块缺 base_evidence 仍拒（已有 bad_canonical 用例），此处断言同一解析器两条路径共用
[[ -z "$(findings_block_of "$sup/rf-bad-canonical-T1.md" 2>/dev/null)" ]] || fail 'codex canonical shape without base_evidence was accepted'
# 11-08 gpt-6-luna 形状（issue-4739 两份报告）：块用 ~~~review-findings 围栏、前文另有反引号代码块。同一合规 JSON 必须读得出；
# ~~~ 开栏只认 ~~~ 收栏，没有收栏的块仍算缺失。
tilde_report="$sup/rf-tilde-fence-T1.md"
printf 'VERDICT: NOT_READY\n\n```text\nsample output\n```\n\n~~~review-findings\n%s\n~~~\n' "$claude_line1_block" > "$tilde_report"
[[ "$(findings_block_of "$tilde_report" | jq -r '.findings[0].id')" == F1 ]] || fail 'a ~~~review-findings block was not read'
printf 'VERDICT: NOT_READY\n\n~~~review-findings\n%s\n```\n' "$claude_line1_block" > "$tilde_report"
[[ -z "$(findings_block_of "$tilde_report" 2>/dev/null)" ]] || fail 'a ~~~ block closed by a backtick fence was accepted'

# 重问 prompt 段：点名上一份报告与契约要点（正整数 line），供 review-pending 派发附加
reask="$(findings_reask_rule '{"review_report":"rf-4-T1.md"}')"
[[ "$reask" == *rf-4-T1.md* && "$reask" == *"$REVIEW_CONTRACT_MD"* && "$reask" == *'正整数'* ]] \
  || fail "findings re-ask rule lost the report, the contract path or the positive-line requirement: $reask"
# Author dispositions are attached to the existing unit finding history and included in rereview context.
disposition_report="$sup/repair-dispositions-T1.md"
printf 'Repair delivered.\n\n%sreview-findings\n{"findings":[],"dispositions":[{"id":"F1","disposition":"fixed","reason":"The query now binds the authenticated tenant before returning records."}]}\n%s\n' "$fence" "$fence" > "$disposition_report"
units '{"units":[{"id":"pr-disposition","stage":"repair","author_dispositions_pending":true,"history":[{"stage":"review-request-changes"}],"review_findings":[{"round":1,"report":"review.md","block":"ok","findings":[{"id":"F1","severity":"P1","file":"src/a.ts","line":42,"rule":"Defect","status":"open","summary":"tenant read","introduced_by":"candidate","base_evidence":"absent in base"}],"dispositions":[]}] }]}'
jq -n --arg report "$(basename "$disposition_report")" --arg sha "$H1" '{workers:[{pid:4302,unit:"pr-disposition",type:"repair",log:"repair-dispositions.worker.log",report:$report,sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-disposition '.review_findings[0].disposition_block')" == ok \
  && "$(field pr-disposition .author_dispositions_pending)" == false \
  && "$(field pr-disposition .stage)" == rereview-pending ]] || fail 'repair disposition was not persisted before rereview'
disposition_context="$(review_dispositions_context "$(jq -c '.units[0]' "$UNITS")")"
[[ "$disposition_context" == *"F1: fixed"* && "$disposition_context" == *"binds the authenticated tenant"* ]] \
  || fail 'rereview context omitted the persisted author disposition'
# A later CI repair does not overwrite dispositions from an earlier review repair.
ci_repair_report="$sup/ci-repair-after-review-T1.md"
printf 'CI repair delivered.\n' > "$ci_repair_report"
units '{"units":[{"id":"pr-ci-repair","stage":"repair","history":[{"stage":"ci-red"}],"review_findings":[{"disposition_block":"ok","dispositions":[{"id":"F1","disposition":"fixed","reason":"review repair already recorded"}]}]}]}'
jq -n --arg report "$(basename "$ci_repair_report")" --arg sha "$H1" '{workers:[{pid:4304,unit:"pr-ci-repair",type:"repair",log:"ci-repair.worker.log",report:$report,sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-ci-repair '.review_findings[0].dispositions[0].reason')" == 'review repair already recorded' \
  && "$(field pr-ci-repair '.review_findings[0].disposition_block')" == ok ]] \
  || fail 'a CI repair replaced stored author dispositions with a missing review response'
# An incomplete author response stays visible while the normal rereview continues.
incomplete_disposition_report="$sup/repair-incomplete-dispositions-T1.md"
printf '%sreview-findings\n{"findings":[],"dispositions":[]}\n%s\n' "$fence" "$fence" > "$incomplete_disposition_report"
units '{"units":[{"id":"pr-incomplete-disposition","stage":"repair","author_dispositions_pending":true,"history":[],"review_findings":[{"findings":[{"id":"F1"}],"all_findings":[{"id":"F1"},{"id":"F2"}]}]}]}'
jq -n --arg report "$(basename "$incomplete_disposition_report")" --arg sha "$H1" '{workers:[{pid:4303,unit:"pr-incomplete-disposition",type:"repair",log:"repair-incomplete.worker.log",report:$report,sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-incomplete-disposition '.review_findings[0].disposition_block')" == incomplete \
  && "$(field pr-incomplete-disposition .author_dispositions_pending)" == false \
  && "$(field pr-incomplete-disposition .stage)" == rereview-pending ]] || fail 'missing finding disposition was hidden or became a new merge gate'
# 批准不记录发现
{ printf 'VERDICT: APPROVE\n\n%sreview-findings\n[]\n%s\n' "$fence" "$fence"; } > "$sup/rf-6-T1.md"
units '{"units":[{"id":"pr-fa","stage":"review","history":[]}]}'
jq -n --arg sha "$H1" '{workers:[{pid:4301,unit:"pr-fa",type:"review",log:"x.log",report:"rf-6-T1.md",sha:$sha,pr_head:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-fa 'has("review_findings")')" == false ]] || fail 'an approval wrote a findings record'
eval "$cancel_stub"; eval "$pr_view_stub"
)
scheduler_gate_run_case review_finding_contracts

scheduler_gate_case_review_worker_recovery() (
scheduler_gate_policy_fixture

# Old approval workers without the separately captured PR head fail closed.
units '{"units":[{"id":"pr-2b","pr":2,"stage":"review","history":[]}]}'
printf 'VERDICT: APPROVE\n' > "$sup/review-2b-T1.md"
jq -n --arg sha "$H1" '{workers:[{pid:4243,unit:"pr-2b",type:"review",log:"x.log",report:"review-2b-T1.md",sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-2b .stage)" == supervisor-review && "$(field pr-2b '.approved_sha // "none"')" == none ]] || fail 'approval without a captured PR head was accepted'

# 无产出死亡：到上限先换全新会话重试一次，再死才转人工
units '{"units":[{"id":"pr-3","pr":3,"stage":"review","session_ids":{"review":"s1"},"history":[{"stage":"worker-no-output","result":"review","at":"x"}]}]}'
jq -n '{workers:[{pid:4244,unit:"pr-3",type:"review",log:"none.log",report:"missing.md"}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-3 .stage)" == review-pending && "$(field pr-3 '.session_ids | length')" == 0 ]] || fail 'second zero-output death did not get one fresh-session retry'
jq -n '{workers:[{pid:4245,unit:"pr-3",type:"review",log:"none.log",report:"missing.md"}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-3 .stage)" == supervisor-review ]] || fail 'death after the fresh-session retry did not stop redispatch'

# 运行中的 repair 不会因旧修复报告存在而被提前推进
units '{"units":[{"id":"pr-4","pr":4,"stage":"repair","history":[]}]}'
printf 'old fix\n' > "$sup/impl-4-fix.md"
jq -n '{workers:[{pid:5000,unit:"pr-4",type:"repair",log:"impl-4-fix-T2.worker.log",report:"impl-4-fix-T2.md"}]}' > "$WORKERS"
ALIVE_PIDS=5000
harvest_workers || :; recover_orphans || :
[[ "$(field pr-4 .stage)" == repair ]] || fail 'live repair advanced on a stale report'
ALIVE_PIDS=""
# 竞态：worker 在收割判活之后退出，孤儿自愈不得再派（下一拍收割它的报告）；记录收割后无记录才回 pending
units '{"units":[{"id":"pr-4","pr":4,"stage":"repair","history":[]}]}'
jq -n '{workers:[{pid:5001,unit:"pr-4",type:"repair",log:"impl-4-fix-T3.worker.log",report:"impl-4-fix-T3.md"}]}' > "$WORKERS"
recover_orphans || :
[[ "$(field pr-4 .stage)" == repair ]] || fail 'worker that exited after the harvest check was re-dispatched as an orphan'
jq -n '{workers:[{pid:5001,unit:"pr-4",type:"repair",harvested:true}]}' > "$WORKERS"
recover_orphans || :
[[ "$(field pr-4 .stage)" == repair-pending ]] || fail 'unit without any unharvested worker record was not recovered'
)
scheduler_gate_run_case review_worker_recovery

# ---------- 派发：复审基线、回合断路 ----------

scheduler_gate_case_dispatch_core() (
# 供应商桩自检：后续票（就绪、降级、车道规则）的用例都靠它，桩错了它们会假绿。
# open PR 表只回问到的 --json 字段再套 --jq；ready/--undo 幂等（重复调用仍成功），每次调用都留痕；update-branch 留痕。
(
  GH_PR_TABLE="$fixture/gh-prs-selfcheck.json"; echo '[]' > "$GH_PR_TABLE"; : > "$GH_PR_CALLS"
  gh_pr_open 41 "$H1" true MERGEABLE agent/issue-41
  gh_pr_open 42 "$H2" false CONFLICTING hand/x
  [[ "$(gh pr list --state open --json number,headRefOid,isDraft,mergeable,headRefName --jq 'map("\(.number):\(.headRefOid[0:1]):\(.isDraft):\(.mergeable):\(.headRefName)") | join(" ")')" == "41:1:true:MERGEABLE:agent/issue-41 42:2:false:CONFLICTING:hand/x" ]] \
    || fail 'stub PR listing lacks number, head, draft state, mergeable or branch'
  [[ "$(gh pr list --json number --jq '.[0] | keys | join(",")')" == number ]] || fail 'stub PR listing returned fields that were not asked for'
  gh pr ready 41 && gh pr ready 41 || fail 'repeated ready was not idempotent'
  [[ "$(gh_pr_is_draft 41)" == false ]] || fail 'ready did not flip the PR out of draft'
  gh pr ready 41 --undo && gh pr ready 41 --undo || fail 'repeated return to draft was not idempotent'
  [[ "$(gh_pr_is_draft 41)" == true && "$(gh_pr_is_draft 42)" == false ]] || fail 'return to draft missed its PR or touched another one'
  gh pr update-branch 42 || fail 'stub update-branch failed'
  [[ "$(grep -v '^pr list' "$GH_PR_CALLS" | tr '\n' '|')" == "pr ready 41|pr ready 41|pr ready 41 --undo|pr ready 41 --undo|pr update-branch 42|" ]] || fail "stub did not record every flip and update-branch call ($(tr '\n' '|' < "$GH_PR_CALLS"))"
  [[ "$(gated_unit pr-41 41 agent/issue-41 "$H1" | jq -r '[.id, .pr, .branch, .stage, .approved_sha, .gated] | join(" ")')" == "pr-41 41 agent/issue-41 ready-to-merge $H1 true" ]] || fail 'gated unit row helper lacks a field'
)
DISPATCHED=()

# The implement dispatch passes the approved predecessor ref and SHA to the isolated clone.
stack_ensure_clone_real="$(declare -f ensure_clone)"; STACK_ENSURE_ARGS=()
ensure_clone() { printf '%s\n' "$@" > "$fixture/stack-ensure.args"; printf '%s' "$fixture/repo"; }
# This case isolates stacked-clone dispatch; reviewer availability has focused coverage elsewhere.
review_identity_available_real="$(declare -f review_identity_available)"
review_identity_available() { return 0; }
units "$(jq -cn --arg sha "$H2" '{units:[{id:"issue-23",issue:23,lane:"pr",branch:"agent/issue-23",stage:"implement-pending",task:"continue the dependent unit",stacked_on:"issue-1@sha",stacked_on_unit:"issue-1",stacked_on_branch:"agent/issue-1",stacked_on_sha:$sha,history:[]}]}')"
dispatch_pending || :
mapfile -t STACK_ENSURE_ARGS < "$fixture/stack-ensure.args"
[[ "${DISPATCHED[0]:-}" == implement:issue-23:* && ${#STACK_ENSURE_ARGS[@]} == 6 \
  && "${STACK_ENSURE_ARGS[4]}" == agent/issue-1 && "${STACK_ENSURE_ARGS[5]}" == "$H2" ]] \
  || fail "stacked implement dispatch did not start its clone at the approved predecessor head (dispatch=${DISPATCHED[*]:-none} args=${STACK_ENSURE_ARGS[*]:-none} stage=$(field issue-23 .stage))"
eval "$review_identity_available_real"
eval "$stack_ensure_clone_real"
DISPATCHED=(); STACK_ENSURE_ARGS=(); rm -f "$fixture/stack-ensure.args"

# #4361：pipeline-system（direct-main）车道按文件范围并发，没有自己的单元上限。
# 两张 lane ticket 的 expected_paths 不相交 → 同一拍都派发；相交 → 后一张等待。
lane_dispatch_real="$(declare -f dispatch)"
dispatch() { # 真实 dispatch 会登记 worker；footprint_room 读 workers 台账判占用
  DISPATCHED+=("$1:$4")
  jq --argjson pid "$$" --arg unit "$4" --arg type "$1" \
    '.workers += [{pid:$pid,unit:$unit,type:$type,harvested:false}]' \
    "$WORKERS" > "$WORKERS.lane-tmp" && mv "$WORKERS.lane-tmp" "$WORKERS"
}
mkdir -p "$AGENT_HOME/state"
lane_dispatch_tick() { # path-a path-b：写入两张 lane 票的单元与 state，跑一拍派发
  jq -cn --arg pa "$1" --arg pb "$2" '{units:[
    {id:"issue-91",issue:91,lane:"direct-main",branch:"agent/auto-issue-91",stage:"implement-pending",task:"lane fix a",history:[]},
    {id:"issue-92",issue:92,lane:"direct-main",branch:"agent/auto-issue-92",stage:"implement-pending",task:"lane fix b",history:[]}]}' > "$UNITS"
  echo '{"workers":[]}' > "$WORKERS"
  printf '{"expected_paths":["%s"]}' "$1" > "$AGENT_HOME/state/91.json"
  printf '{"expected_paths":["%s"]}' "$2" > "$AGENT_HOME/state/92.json"
  DISPATCHED=()
  dispatch_pending || :
}
lane_dispatch_tick "engine/alpha.sh" "docs/agents/beta.md"
[[ ${#DISPATCHED[@]} == 2 && "$(field issue-91 .stage)" == implement && "$(field issue-92 .stage)" == implement ]] \
  || fail "disjoint pipeline-system scopes were not dispatched together (${DISPATCHED[*]:-none}, 91=$(field issue-91 .stage), 92=$(field issue-92 .stage))"
lane_dispatch_tick "engine/shared-helper.sh" "engine/shared-helper.sh"
# Footprint only orders: the overlapping ticket is deferred behind issue-91 and still starts in the second pass, so no slot idles.
[[ ${#DISPATCHED[@]} == 2 && "${DISPATCHED[0]}" == implement:issue-91 && "$(field issue-92 .stage)" == implement ]] \
  || fail "overlapping pipeline-system scope was refused or ran out of order (dispatched=${DISPATCHED[*]:-none}, 92=$(field issue-92 .stage))"
grep -Fq 'footprint wait unit=issue-92 owner=issue-91' "$LOG" || fail 'the overlap was not logged as a deferral'
rm -f "$AGENT_HOME/state/91.json" "$AGENT_HOME/state/92.json" "$WORKERS.lane-tmp"
eval "$lane_dispatch_real"
DISPATCHED=()

)
scheduler_gate_run_case dispatch_core

scheduler_gate_case_dispatch_pr_and_arbiter() (
scheduler_gate_dispatch_provider_fixture
# A stacked product unit opens its PR against the predecessor branch.
checkout_pr_head() { :; }
stack_gh_real="$(declare -f gh)"; stack_pr_changed_real="$(declare -f tick_prs_changed)"
stack_gated_label_real="$(declare -f ensure_gated_label)"
ensure_gated_label() { :; }
gh() {
  case "$1 $2" in
    'pr list') if [[ "${STACK_PR_EXISTING:-0}" == 1 ]]; then echo '102 true'; else echo ''; fi ;;
    'pr create') printf '%s\n' "$*" > "$fixture/stack-pr-create.args"; echo 'https://github.com/example/repo/pull/102' ;;
    'pr edit') printf '%s\n' "$*" >> "$fixture/stack-pr-edit.args" ;;
  esac
}
stack_tick_prs="$TICK_PRS"; tick_prs_changed; tick_prs_changed() { :; } # the stub answers the live per-head lookup; a census (or the 60 s shared file) left by an earlier case would answer instead
TICK_PRS='[]'
scheduler_pr_open agent/issue-23 'stack child' 'Refs #23' agent/issue-1
[[ "$SCHED_PR_NUM" == 102 && "$(cat "$fixture/stack-pr-create.args")" == *'--draft --label agent/ci-gated --base agent/issue-1'* ]] \
  || fail 'stacked unit PR did not target its predecessor branch'
STACK_PR_EXISTING=1
TICK_PRS='[{"number":102,"headRefName":"agent/issue-23","isDraft":true}]'
scheduler_pr_open agent/issue-23 'stack child' 'Refs #23' agent/issue-1
[[ "$SCHED_PR_NUM" == 102 && "$(tail -1 "$fixture/stack-pr-edit.args")" == 'pr edit 102 --base agent/issue-1' ]] \
  || fail 'an existing stacked unit PR did not retarget its predecessor branch'
# #1038: with the census loaded the same PR is found without the live lookup (the stub would answer none and create).
STACK_PR_EXISTING=0; rm -f "$fixture/stack-pr-edit.args" "$fixture/stack-pr-create.args"
TICK_PRS='[{"number":102,"headRefName":"agent/issue-23","isDraft":true}]'
scheduler_pr_open agent/issue-23 'stack child' 'Refs #23' agent/issue-1
[[ "$SCHED_PR_NUM" == 102 && ! -e "$fixture/stack-pr-create.args" && "$(tail -1 "$fixture/stack-pr-edit.args")" == 'pr edit 102 --base agent/issue-1' ]] \
  || fail 'a census-known stacked unit PR did not retarget its predecessor branch'
TICK_PRS="$stack_tick_prs"
eval "$stack_gh_real"; eval "$stack_pr_changed_real"; eval "$stack_gated_label_real"

units "{\"units\":[{\"id\":\"pr-5\",\"pr\":5,\"stage\":\"rereview-pending\",\"reviewed_sha\":\"$H1\",\"reviewed_pr_head\":\"$H1\",\"review_report\":\"review-5-T1.md\",\"implement_identity\":\"codex:gpt-6-luna:max\",\"history\":[]}]}"
dispatch_pending || :
[[ "$(field pr-5 .stage)" == rereview-pending && "$(field pr-5 .arbiter)" == true && ${#DISPATCHED[@]} == 0 ]] || fail 'unchanged head did not turn into one arbiter review'
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == review:pr-5:* && "$DISPATCH_PROMPT" == *"仲裁评审"* ]] || fail "arbiter review not dispatched as a full review (${DISPATCHED[*]:-none})"
[[ "$DISPATCH_PROMPT" == *".agents/skills/code-review/SKILL.md"* ]] || fail 'arbiter review prompt does not reference the canonical review contract'
DISPATCHED=()
units "{\"units\":[{\"id\":\"pr-5\",\"pr\":5,\"stage\":\"rereview-pending\",\"reviewed_sha\":\"$H1\",\"reviewed_pr_head\":\"$H1\",\"review_report\":\"review-5-T1.md\",\"history\":[{\"stage\":\"arbiter-review\",\"result\":\"head $H1 unchanged since last review\"}]}]}"
dispatch_pending || :
[[ "$(field pr-5 .stage)" == supervisor-review && ${#DISPATCHED[@]} == 0 ]] || fail 'unchanged head after an arbiter review was redispatched'
# A supervisor requeue on the same head does not give it a fresh arbiter review: only a moved head does.
units "{\"units\":[{\"id\":\"pr-5\",\"pr\":5,\"stage\":\"rereview-pending\",\"reviewed_sha\":\"$H1\",\"reviewed_pr_head\":\"$H1\",\"review_report\":\"review-5-T1.md\",\"history\":[{\"stage\":\"arbiter-review\",\"result\":\"head $H1 unchanged since last review\"},{\"stage\":\"supervisor-requeue\",\"decision\":{\"owner\":\"supervisor\"}}]}]}"
dispatch_pending || :
[[ "$(field pr-5 .stage)" == supervisor-review && ${#DISPATCHED[@]} == 0 ]] || fail 'a supervisor requeue on the same head reset its arbiter budget'
# An arbiter review of an earlier head does not count against the current head.
units "{\"units\":[{\"id\":\"pr-5\",\"pr\":5,\"stage\":\"rereview-pending\",\"reviewed_sha\":\"$H1\",\"reviewed_pr_head\":\"$H1\",\"review_report\":\"review-5-T1.md\",\"history\":[{\"stage\":\"arbiter-review\",\"result\":\"head $H2 unchanged since last review\"}]}]}"
dispatch_pending || :
[[ "$(field pr-5 .stage)" == rereview-pending && "$(field pr-5 .arbiter)" == true && ${#DISPATCHED[@]} == 0 ]] || fail 'an arbiter review of an earlier head escalated a later no-push repair'
# 合并后被 revert 的单元：原 PR 已 MERGED，repair 推的提交挂不上去；repair 交付后用同一分支开新 PR（#4009 空转 4 小时）
DISPATCHED=(); gh_reopen_saved="$(declare -f gh)"
gh() { if [[ "$*" == *'pulls?state=open&per_page=100'* ]]; then printf 'HTTP/2.0 200 OK\nEtag: "stub"\n\n[]\n'; else case "$1 $2" in "pr list") echo "" ;; "pr create") printf '%s' "$*" > "$fixture/reopen.args"; echo "https://github.com/example-maintainer/example-repo/pull/4100" ;; *) eval "${gh_reopen_saved/gh ()/gh_r ()}"; gh_r "$@" ;; esac; fi; }
units "{\"units\":[{\"id\":\"issue-3451\",\"issue\":3451,\"title\":\"reply lost\",\"pr\":4009,\"branch\":\"agent/issue-3451\",\"stage\":\"rereview-pending\",\"reopen_pr\":true,\"reviewed_sha\":\"$H1\",\"reviewed_pr_head\":\"$H1\",\"history\":[{\"stage\":\"merge-reverted\"},{\"stage\":\"repair-delivered\"}]}]}"
dispatch_pending || :
[[ "$(field issue-3451 .pr):$(field issue-3451 '.reopen_pr // "none"'):$(field issue-3451 '.reviewed_sha // "none"'):$(field issue-3451 .stage)" == "4100:none:none:rereview-pending" && ${#DISPATCHED[@]} == 0 ]] \
  || fail "reverted merge not re-delivered on a new PR ($(field issue-3451 .pr) $(field issue-3451 .stage)); calls=$(cat "$GH_PR_CALLS"); log=$(tail -n 12 "$LOG")"
[[ "$(cat "$fixture/reopen.args")" == *"--head agent/issue-3451"* && "$(cat "$fixture/reopen.args")" == *"Refs #3451"* && "$(cat "$fixture/reopen.args")" == *"Re-delivery of #4009"* ]] || fail "re-delivery PR args wrong: $(cat "$fixture/reopen.args")"
eval "$gh_reopen_saved"; DISPATCHED=()

# supervisor 批准后 CI 测试红转 repair：批准前的失败回合不再计入断路
DISPATCHED=()
units "{\"units\":[{\"id\":\"pr-5c\",\"pr\":5,\"stage\":\"repair-pending\",\"loop_total_allowed\":12,\"review_report\":\"r.md\",\"history\":[{\"stage\":\"arbiter-review\"},$(printf '{"stage":"review-request-changes"},%.0s' 1 2 3 4 5){\"stage\":\"supervisor-approve\"},{\"stage\":\"ci-test-red\"}]}]}"
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == repair:pr-5c:* ]] || fail "rounds before a supervisor approval tripped the loop-breaker ($(field pr-5c .stage)); why=${DISPATCH_WHY_LAST[pr-5c]:-none}; skips=${DISPATCH_SKIPS[*]:-}; rounds=$(loop_rounds "$(jq -c '.units[0]' "$UNITS")"); budget=$(ticket_budget_reason "$(jq -c '.units[0]' "$UNITS")"); log=$(tail -n 20 "$LOG")"
DISPATCHED=()
# A repair whose failure evidence cannot be read goes to the supervisor, not into a silent skip every tick.
units "{\"units\":[{\"id\":\"pr-5d\",\"pr\":5,\"stage\":\"repair-pending\",\"review_report\":\"gone.md\",\"history\":[{\"stage\":\"review-request-changes\"}]}]}"
dispatch_pending || :
[[ "$(field pr-5d .stage)" == supervisor-review && ${#DISPATCHED[@]} == 0 ]] || fail "unreadable repair evidence was skipped silently ($(field pr-5d .stage))"
DISPATCHED=()

)
scheduler_gate_run_case dispatch_pr_and_arbiter

scheduler_gate_case_stop_loss_budget() (
scheduler_gate_dispatch_provider_fixture
checkout_pr_head() { :; }
# 止损预算（#4363）：第 4 轮（implement+repair，每个 write-start 一轮）或超 4h 墙钟不再派发——
# 原票自动 on-hold 并评论附原因，单元转 supervisor；supervisor 裁决后预算重新给满；无 issue 的单元只转 supervisor。
stoploss_gh_saved="$(declare -f gh)"
: > "$fixture/stop-loss-calls"
gh() {
  case "$1 $2" in
    "issue comment") printf 'issue comment %s\n' "$*" >> "$fixture/stop-loss-calls" ;;
    "issue list") printf '[]\n' ;;
    "issue view")
      if [[ " $* " == *" -q "* ]]; then return 0; fi
      jq -cn --argjson n "$3" '{number:$n,labels:[]}'
      ;;
    "issue edit") printf 'issue edit %s\n' "$*" >> "$fixture/stop-loss-calls" ;;
    "label list") printf '[]\n' ;;
    "label create") return 0 ;;
    *) eval "${stoploss_gh_saved/gh ()/gh_sl ()}"; gh_sl "$@" ;;
  esac
}
# 止损搁置走 hold.sh（on-hold 的唯一写入口）：fixture root 放一个记录桩。
mkdir -p "$fixture/repo/engine"
printf '#!/usr/bin/env bash\nprintf "hold.sh %%s\\n" "$*" >> %q\n' "$fixture/stop-loss-calls" > "$fixture/repo/engine/hold.sh"
chmod +x "$fixture/repo/engine/hold.sh"
sl_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
sl_rounds() { printf '{"stage":"write-start","at":"%s"},' "$sl_at"; printf '{"stage":"review-request-changes"},'; }
# 第 4 轮：已花 3 轮的 repair-pending 单元不再派发。
units "{\"units\":[{\"id\":\"issue-707\",\"issue\":707,\"pr\":55,\"branch\":\"agent/issue-707\",\"lane\":\"pr\",\"title\":\"stuck fix\",\"stage\":\"repair-pending\",\"review_report\":\"r.md\",\"history\":[$(sl_rounds)$(sl_rounds)$(sl_rounds){\"stage\":\"review-request-changes\"}]}]}"
dispatch_pending || :
[[ "$(field issue-707 .stage)" == supervisor-review && ${#DISPATCHED[@]} == 0 ]] || fail "a 4th round was dispatched past the stop-loss budget ($(field issue-707 .stage))"
[[ "$(field issue-707 .note)" == *"stop-loss: rounds 3 of 3"* ]] || fail "stop-loss note lacks the spent rounds ($(field issue-707 .note))"
[[ "$(field issue-707 '.history[-1].decision.evidence')" == *"3 rounds (implement+repair)"* ]] || fail "stop-loss decision lacks the budget evidence"
grep -q -- '--holder scheduler-stop-loss' "$fixture/stop-loss-calls" && grep -q -- '--kind stop-loss' "$fixture/stop-loss-calls" \
  && grep -q -- '--hold 707' "$fixture/stop-loss-calls" \
  || fail "the over-budget issue was not held through hold.sh ($(cat "$fixture/stop-loss-calls"))"
grep -qF '止损预算' "$fixture/stop-loss-calls" || fail "the hold carries no reason comment"

# 墙钟：第 2 轮前就超过 4h 同样搁置（原因带 wall 与分钟数）。
sl_old="$(date -u -d '5 hours ago' +%Y-%m-%dT%H:%M:%SZ)"
units "{\"units\":[{\"id\":\"issue-708\",\"issue\":708,\"pr\":55,\"branch\":\"agent/issue-708\",\"lane\":\"pr\",\"title\":\"slow fix\",\"stage\":\"repair-pending\",\"review_report\":\"r.md\",\"history\":[{\"stage\":\"write-start\",\"at\":\"$sl_old\"},{\"stage\":\"write-end\",\"at\":\"$sl_at\"},{\"stage\":\"review-request-changes\"}]}]}"
dispatch_pending || :
[[ "$(field issue-708 .stage)" == supervisor-review && "$(field issue-708 .note)" == *"wall "*"min of 240min after 1 rounds"* ]] \
  || fail "a unit over the 4h wall clock was not held with a wall reason ($(field issue-708 .stage) $(field issue-708 .note))"
# 预算内照常派发；rereview 不消耗轮数预算，不受它拦截。
units "{\"units\":[{\"id\":\"issue-709\",\"issue\":709,\"pr\":55,\"branch\":\"agent/issue-709\",\"lane\":\"pr\",\"title\":\"fine fix\",\"stage\":\"repair-pending\",\"review_report\":\"r.md\",\"history\":[$(sl_rounds)$(sl_rounds){\"stage\":\"review-request-changes\"}]}]}"
DISPATCHED=(); dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == repair:issue-709:* ]] || fail "a unit inside the 3-round budget was not dispatched ($(field issue-709 .stage))"
units "{\"units\":[{\"id\":\"pr-5e\",\"pr\":5,\"stage\":\"rereview-pending\",\"review_report\":\"review-5-T1.md\",\"arbiter\":true,\"history\":[{\"stage\":\"arbiter-review\"},$(sl_rounds)$(sl_rounds)$(sl_rounds){\"stage\":\"review-request-changes\"}]}]}"
DISPATCHED=(); dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == review:pr-5e:* ]] || fail "a rereview (not a budget round) was blocked by the stop-loss ($(field pr-5e .stage))"
[[ "$(grep -c '^hold.sh' "$fixture/stop-loss-calls")" == 2 ]] || fail "in-budget dispatches must not hold their issue ($(cat "$fixture/stop-loss-calls"))"
# supervisor 裁决后预算重新给满：3 轮 + supervisor-approve 之后照常派发。
units "{\"units\":[{\"id\":\"issue-710\",\"issue\":710,\"pr\":55,\"branch\":\"agent/issue-710\",\"lane\":\"pr\",\"title\":\"ruled fix\",\"stage\":\"repair-pending\",\"review_report\":\"r.md\",\"history\":[$(sl_rounds)$(sl_rounds)$(sl_rounds){\"stage\":\"supervisor-approve\"},{\"stage\":\"ci-test-red\"}]}]}"
DISPATCHED=(); dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == repair:issue-710:* ]] || fail "a supervisor ruling did not refill the stop-loss budget ($(field issue-710 .stage))"
# 工单 token 是仪表盘指标，不是停单开关（#4486）：生命周期 raw token 再高（大头是缓存读取）、
# 只要轮数和墙钟在止损预算内就照常派发，不 park、不写预算 note。#4053 的硬停按 raw token 按
# 生命周期累计（实测 ~96% 是缓存读取），解除 PAUSE 后 36 次误停正常与已批准单元（10-29 05:10Z）。
high_cache_log="impl-issue-711-20261029T000000Z.worker.log"
printf 'tokens used\n40,586,714\n' > "$sup/$high_cache_log"
units "$(jq -cn --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{units:[
  {id:"issue-711",issue:711,pr:711,branch:"agent/issue-711",lane:"pr",stage:"repair-pending",review_report:"r.md",history:[{stage:"supervisor-requeue"},{stage:"write-start",at:$now},{stage:"review-request-changes"}]}]}')"
DISPATCHED=(); dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == repair:issue-711:* && "$(field issue-711 .stage)" == repair \
  && "$(field issue-711 '.history | map(select(.stage=="supervisor-budget-park")) | length')" == 0 \
  && "$(field issue-711 '.note // ""')" != *"budget"* ]] \
  || fail "a high-cache-read unit inside the rounds+wall budget was stopped or noted as over budget (stage=$(field issue-711 .stage), dispatches=${DISPATCHED[*]:-none})"
rm -f "$sup/$high_cache_log"
# 派发路径不再包 spend runner：worker 命令就是 codex 本身，token 用量不构成停止条件。
if grep -Fq 'workorder_spend_runner' "$script_dir/scheduler.sh" "$script_dir"/scheduler.d/*.sh; then
  fail "the dispatch path still wraps workers with the token spend runner"
fi
# 无 GitHub issue 的单元（如 main-red）超预算只转 supervisor，不写 issue。
units "{\"units\":[{\"id\":\"main-red-abc\",\"main_red\":true,\"critical\":true,\"lane\":\"direct-main\",\"branch\":\"agent/main-red-abc\",\"stage\":\"implement-pending\",\"history\":[$(sl_rounds)$(sl_rounds)$(sl_rounds){\"stage\":\"write-end\"}]}]}"
dispatch_pending || :
[[ "$(field main-red-abc .stage)" == supervisor-review ]] || fail "an issue-less unit was not parked at the stop-loss ($(field main-red-abc .stage))"
[[ "$(grep -c '^hold.sh' "$fixture/stop-loss-calls")" == 2 ]] || fail "an issue-less unit must not produce issue writes ($(cat "$fixture/stop-loss-calls"))"
eval "$stoploss_gh_saved"
DISPATCHED=()

)
scheduler_gate_run_case stop_loss_budget

scheduler_gate_case_stop_loss_recut() (
sl_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
# A no-PR unit at the current rounds+wall stop-loss enters the real recut route.
recut_gh_bin="$fixture/recut-gh-bin"; mkdir -p "$recut_gh_bin"
recut_gh_log="$fixture/recut-gh.log"
cat > "$recut_gh_bin/gh" <<EOF
#!/usr/bin/env bash
case "\${1:-}:\${2:-}" in
  issue:view)
    if [[ " \$* " == *" -q "* ]]; then exit 0; fi
    printf '{"number":%s,"labels":[]}\\n' "\$3"
    ;;
  issue:list) printf '[]\\n' ;;
  issue:edit|issue:comment) printf '%s\\n' "\$*" >> "$recut_gh_log" ;;
  label:list) printf '[]\\n' ;;
  label:create) exit 0 ;;
  *) printf 'unexpected GH call in recut fixture: %s\\n' "\$*" >&2; exit 90 ;;
esac
EOF
chmod +x "$recut_gh_bin/gh"
recut_gh_function_saved="$(declare -f gh)"; recut_path_saved="$PATH"
unset -f gh
PATH="$recut_gh_bin:$PATH"
mkdir -p "$AGENT_HOME/state"
stoploss_model_policy="$AGENT_HOME/model-policy.json"
cp -- "$MODEL_POLICY_DEFAULT" "$fixture/stoploss-model-policy.saved"
jq '.switches["roadmap-order"] = false | .roles.advisor.disabled = false' "$MODEL_POLICY_DEFAULT" > "$stoploss_model_policy"
printf '%s\n' '{"attempts":1,"state":"ready-for-agent","recut_refused_at":"2026-10-28T00:00:00Z"}' > "$AGENT_HOME/state/713.json"
budget_recut_unit="issue-713-$$"
units "$(jq -cn --arg id "$budget_recut_unit" --arg at "$sl_at" '{units:[{id:$id,issue:713,stage:"implement-pending",history:[{stage:"write-start",at:$at},{stage:"write-start",at:$at},{stage:"write-start",at:$at}]}]}')"
dispatch_pending || :
[[ "$(field "$budget_recut_unit" .stage)" == blocked-external \
  && "$(field "$budget_recut_unit" '.size_recut_pending // false')" == true \
  && "$(field "$budget_recut_unit" '.history[-1].stage')" == supervisor-budget-recut \
  && "$(jq -r '.state' "$AGENT_HOME/state/713.json")" == needs-recut \
  && "$(jq -r 'has("recut_refused_at")' "$AGENT_HOME/state/713.json")" == false ]] \
  || fail "an over-budget no-PR issue did not enter a fresh needs-recut episode (unit=$(field "$budget_recut_unit" .stage; field "$budget_recut_unit" .note), state=$(cat "$AGENT_HOME/state/713.json"))"
grep -Fq 'issue edit 713 --repo' "$recut_gh_log" \
  && grep -Fq -- '--add-label needs-recut' "$recut_gh_log" \
  || fail "the no-PR budget route did not write the needs-recut label through lib.sh ($(cat "$recut_gh_log" 2>/dev/null))"

recut_tracker_routes="$fixture/recut-tracker-routes"; : > "$recut_tracker_routes"
recut_state_real="$(declare -f scheduler_issue_state)"; recut_transition_real="$(declare -f scheduler_issue_transition)"
scheduler_issue_state() { cat "$AGENT_HOME/state/$1.json"; }
scheduler_issue_transition() { printf '%s:%s:%s\n' "$1" "$2" "$3" >> "$recut_tracker_routes"; }
printf '%s\n' '{"state":"tracker","recut_children":[7171]}' > "$AGENT_HOME/state/717.json"
units '{"units":[{"id":"issue-717","issue":717,"lane":"pr","stage":"parked","recut_routed":true,"history":[]}]}'
supervisor_budget_recut issue-717 'already split tracker parent' || fail 'a previously routed tracker parent should close cleanly'
[[ "$(field issue-717 .stage)" == closed && "$(cat "$recut_tracker_routes")" == '717:tracker:recut-parent-retired' ]] \
  || fail "budget recut closed a tracker without its container label: $(cat "$recut_tracker_routes")"
eval "$recut_state_real"; eval "$recut_transition_real"

# Preserve unfinished work before recut: cleanup must not discard uncommitted worktree contents.
WT_ROOT_SAVED="$WT_ROOT"; WT_ROOT="$fixture/budget-wt"; budget_wip_unit="issue-716-$$"; mkdir -p "$WT_ROOT/wt-$budget_wip_unit"
command git -C "$WT_ROOT/wt-$budget_wip_unit" init -q
echo wip > "$WT_ROOT/wt-$budget_wip_unit/wip.txt"
units "$(jq -cn --arg id "$budget_wip_unit" '{units:[{id:$id,issue:716,stage:"implement-pending",history:[]}]}')"
supervisor_budget_recut "$budget_wip_unit" "ticket stop-loss budget: test"
[[ "$(field "$budget_wip_unit" .stage)" == parked && "$(field "$budget_wip_unit" .note)" == *"unpushed work"* ]] \
  && ! grep -Fq 'issue edit 716' "$recut_gh_log" \
  || fail "an over-budget unit with uncommitted worktree work was closed or routed (716=$(field "$budget_wip_unit" .stage))"
budget_stash_unit="issue-717-$$"; mkdir -p "$WT_ROOT/wt-$budget_stash_unit"
command git -C "$WT_ROOT/wt-$budget_stash_unit" init -q
command git -C "$WT_ROOT/wt-$budget_stash_unit" config user.email t@example.invalid
command git -C "$WT_ROOT/wt-$budget_stash_unit" config user.name t
echo base > "$WT_ROOT/wt-$budget_stash_unit/tracked.txt"
command git -C "$WT_ROOT/wt-$budget_stash_unit" add tracked.txt
command git -C "$WT_ROOT/wt-$budget_stash_unit" commit -q -m stash-base
echo stashed > "$WT_ROOT/wt-$budget_stash_unit/tracked.txt"
command git -C "$WT_ROOT/wt-$budget_stash_unit" stash push -q -m budget-recut-test
units "$(jq -cn --arg id "$budget_stash_unit" '{units:[{id:$id,issue:717,stage:"implement-pending",history:[]}]}')"
supervisor_budget_recut "$budget_stash_unit" "ticket stop-loss budget: test"
[[ "$(field "$budget_stash_unit" .stage)" == parked \
  && -n "$(command git -C "$WT_ROOT/wt-$budget_stash_unit" stash list)" ]] \
  && ! grep -Fq 'issue edit 717' "$recut_gh_log" \
  || fail "an over-budget unit with a Git stash was closed or routed (717=$(field "$budget_stash_unit" .stage))"
WT_ROOT="$WT_ROOT_SAVED"

# A rejected real recut route must park the unit and keep the issue out of closed.
printf '%s\n' '{"attempts":1,"state":"ready-for-agent","recut_children":[900,901]}' > "$AGENT_HOME/state/718.json"
budget_refused_unit="issue-718-$$"
units "$(jq -cn --arg id "$budget_refused_unit" '{units:[{id:$id,issue:718,stage:"implement-pending",history:[]}]}')"
supervisor_budget_recut "$budget_refused_unit" "ticket stop-loss budget: test"
[[ "$(field "$budget_refused_unit" .stage)" == parked \
  && "$(jq -r '.state' "$AGENT_HOME/state/718.json")" == ready-for-agent ]] \
  && ! grep -Fq 'issue edit 718' "$recut_gh_log" \
  || fail "a refused recut route closed the unit or changed the issue state (718=$(field "$budget_refused_unit" .stage))"
PATH="$recut_path_saved"; eval "$recut_gh_function_saved"
cp -- "$fixture/stoploss-model-policy.saved" "$stoploss_model_policy"


)
scheduler_gate_run_case stop_loss_recut

scheduler_gate_case_cancel_registration() (
scheduler_gate_dispatch_provider_fixture
# Every cancel the scheduler sends names its cause for the audit log (ZF_CANCEL_REASON): one stable, distinct reason per site.
cr="$fixture/cancel-reason-root"; mkdir -p "$cr/engine/night"
printf '#!/usr/bin/env bash\necho "${ZF_CANCEL_REASON-unset}" >> "%s/reasons"\n' "$cr" > "$cr/engine/night/main-ci-recovery.sh"
reasons_of() { local r; r="$(cat "$cr/reasons" 2>/dev/null)"; : > "$cr/reasons"; printf '%s' "$r"; }
: > "$cr/reasons"; root_saved="$ROOT"; ROOT="$cr"; GH_RUNS='[{"databaseId":501,"status":"queued","event":"pull_request","headBranch":"agent/issue-5d"}]'
units "{\"units\":[{\"id\":\"pr-5d\",\"pr\":5,\"stage\":\"repair-pending\",\"review_report\":\"r.md\",\"history\":[]}]}"
DISPATCHED=(); dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == repair:pr-5d:* && "$(reasons_of)" == "repair dispatched" ]] || fail "repair dispatch cancel did not carry its reason (${DISPATCHED[*]:-none})"
units '{"units":[{"id":"pr-3v","pr":3,"stage":"review","history":[]}]}'
printf 'VERDICT: REQUEST-CHANGES\n\n```review-findings\n%s\n```\n' "$reject_block" > "$sup/review-3v-T1.md"
jq -n --arg sha "$H1" '{workers:[{pid:4246,unit:"pr-3v",type:"review",log:"x.log",report:"review-3v-T1.md",sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(reasons_of)" == "review requested changes" ]] || fail 'send-back cancel did not carry its reason'
units '{"units":[{"id":"pr-3w","pr":3,"stage":"review","history":[]}]}'
printf 'VERDICT: BLOCK\n' > "$sup/review-3w-T1.md"
jq -n --arg sha "$H1" '{workers:[{pid:4247,unit:"pr-3w",type:"review",log:"x.log",report:"review-3w-T1.md",sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(reasons_of)" == "review blocked" ]] || fail 'BLOCK cancel did not carry its reason'
to_supervisor pr-3w "x" >/dev/null
[[ "$(reasons_of)" == "parked for the supervisor" ]] || fail 'supervisor escalation cancel did not carry its reason'
register_saved="$(declare -f ensure_lane room_for)"; gh_reg_saved="$(declare -f gh)"; cfg_saved="$CFG"; gh_pr_table_saved="${GH_PR_TABLE:-}"
CFG="$(jq '.auto_dispatch_new_prs = true' <<<"$CFG")"; ensure_lane() { echo pr; }; room_for() { return 1; }
GH_PR_TABLE="$fixture/direct-main-registration-prs.json"; printf '[{"number":9,"headRefOid":"%s","headRefName":"feat/doc","isDraft":false,"title":"title","labels":[]}]\n' "$H1" > "$GH_PR_TABLE"
gh() { if [[ "$1 $2" == "pr list" ]]; then printf '[{"number":9,"headRefOid":"%s","headRefName":"feat/doc","isDraft":false,"title":"title","labels":[]}]\n' "$H1"; else eval "${gh_reg_saved/gh ()/gh_g ()}"; gh_g "$@"; fi; }
units '{"units":[]}'; register_new_prs || :
[[ -z "$(reasons_of)" ]] || fail 'PR registration cancelled branch checks instead of retaining PR CI'
# One intake pass covers all new PRs in a tick; each pass takes minutes on the live queue.
intake_saved="$(declare -f register_new_issues)"; intake_passes=0; register_new_issues() { intake_passes=$((intake_passes + 1)); }
GH_PR_TABLE="$fixture/batch-registration-prs.json"; printf '[{"number":21,"headRefOid":"%s","headRefName":"feat/a","isDraft":false,"title":"a","labels":[]},{"number":22,"headRefOid":"%s","headRefName":"feat/b","isDraft":false,"title":"b","labels":[]}]\n' "$H1" "$H1" > "$GH_PR_TABLE"
gh() { if [[ "$1 $2" == "pr list" ]]; then printf '[{"number":21,"headRefOid":"%s","headRefName":"feat/a","isDraft":false,"title":"a","labels":[]},{"number":22,"headRefOid":"%s","headRefName":"feat/b","isDraft":false,"title":"b","labels":[]}]\n' "$H1" "$H1"; else eval "$gh_reg_saved"; gh "$@"; fi; }
tick_prs_changed; HANDOFF_PR_CENSUS='[]'; units '{"units":[]}'; register_new_prs || :
[[ "$intake_passes:$(jq '.units | length' "$UNITS")" == 1:2 ]] || fail "two new PRs need one intake pass ($intake_passes passes, $(jq '.units | length' "$UNITS") units)"
unset HANDOFF_PR_CENSUS; eval "$intake_saved"
GH_PR_TABLE="$fixture/hotfix-registration-prs.json"; printf '[{"number":9,"headRefOid":"%s","headRefName":"agent/issue-hf-9","isDraft":false,"title":"title","labels":[{"name":"hotfix"}]}]\n' "$H1" > "$GH_PR_TABLE"
gh() { if [[ "$1 $2" == "pr list" ]]; then printf '[{"number":9,"headRefOid":"%s","headRefName":"agent/issue-hf-9","isDraft":false,"title":"title","labels":[{"name":"hotfix"}]}]\n' "$H1"; else eval "${gh_reg_saved/gh ()/gh_g ()}"; gh_g "$@"; fi; }
tick_prs_changed; units '{"units":[]}'; register_new_prs || :
[[ "$(jq '.units | length' "$UNITS")" == 0 ]] || fail 'hotfix PR was registered as a pipeline unit'
# #4615: configured prefixes, PR labels, linked issue labels and automatic PR labels share is_hotfix_pr.
# supervisor_owned marks this pack's hotfix lane as owned by the hotfix supervisor session (default off when absent).
[[ "$(jq -c '.hotfix_lane' "$script_dir/config.template.json")" == '{"branch_prefixes":["hotfix/","agent/issue-hf-"],"label":"hotfix","supervisor_owned":true}' ]] \
  || fail 'config.template.json does not define the hotfix lane'
# config.template.json and product-lane-skills.txt are deployment data: both resolve target config
# first (sched_config_file), so a .zenoforge copy wins over the engine's own default.
grep -q 'reconcile_runtime_config "$(sched_config_file mac-autopilot/config.template.json)"' "$script_dir/scheduler.sh" \
  || fail 'tick reconcile must resolve config.template.json through sched_config_file'
grep -q 'PRODUCT_LANE_SKILLS="$(sched_config_file mac-autopilot/product-lane-skills.txt)"' "$script_dir/scheduler.sh" \
  || fail 'product lane skills must resolve through sched_config_file'
grep -Fq 'MECH_REGISTRY_FILE="$([[ "$RULE_COMMAND" == true ]] || sched_mechanism_registry)"' "$script_dir/scheduler.sh" \
  || fail 'mechanism registry must resolve through sched_mechanism_registry'
hotfix_list_calls="$fixture/hotfix-issue-list.calls"; : > "$hotfix_list_calls"
hotfix_label_edits=()
issue_rest_list_saved="$(declare -f issue_rest_list)"
issue_rest_list() {
  printf '%s\n' "$*" >> "$hotfix_list_calls"
  [[ "$2" == open && "$3" == hotfix && "$4" == 200 ]] || fail "hotfix issue census ignored config or labels ($*)"
  printf '%s\n' '[{"number":31,"labels":[{"name":"hotfix"}]}]'
}
hotfix_reg_prs="$(jq -cn --arg sha "$H1" '[
  {number:10,headRefOid:$sha,headRefName:"agent/issue-31-cells",isDraft:false,title:"branch linked",labels:[],body:""},
  {number:11,headRefOid:$sha,headRefName:"feat/plain",isDraft:false,title:"body linked",labels:[],body:"work\n\nRefs #31"},
  {number:12,headRefOid:$sha,headRefName:"hotfix/urgent",isDraft:false,title:"configured prefix",labels:[],body:""},
  {number:13,headRefOid:$sha,headRefName:"agent/issue-hf-32",isDraft:false,title:"hf prefix",labels:[],body:""},
  {number:14,headRefOid:$sha,headRefName:"feat/ordinary",isDraft:false,title:"ordinary",labels:[],body:"no association"},
  {number:15,headRefOid:$sha,headRefName:"hotfix/label-write-fails",isDraft:false,title:"label write failure",labels:[],body:""}
]')"
GH_PR_TABLE="$fixture/hotfix-batch-registration-prs.json"; printf '%s\n' "$hotfix_reg_prs" > "$GH_PR_TABLE"
gh() {
  if [[ "$1 $2" == "pr list" ]]; then
    printf '%s\n' "$hotfix_reg_prs"
  elif [[ "$1" == api && "$2" == *"issues?state=open"* && "$2" == *"labels=hotfix"* ]]; then
    printf '%s\n' "$*" >> "$hotfix_list_calls"
    printf '%s\n' '[{"number":31,"state":"open","labels":[{"name":"hotfix"}],"user":{"login":"author"}}]'
  elif [[ "$1 $2" == "pr view" && "$*" == *'--json body'* ]]; then # the light census carries no body; registration reads it per PR
    jq -r --argjson n "$3" 'first(.[] | select(.number == $n) | .body // "")' <<<"$hotfix_reg_prs"
  elif [[ "$1 $2" == "pr edit" ]]; then
    hotfix_label_edits+=("$3:$5")
    [[ "$3" != 15 ]]
  else eval "${gh_reg_saved/gh ()/gh_g ()}"; gh_g "$@"; fi
}
tick_prs_changed; TICK_HOTFIX_ISSUES='[]'; TICK_HOTFIX_ISSUES_LOADED=false; units '{"units":[]}'; register_new_prs || :
[[ "$(jq -r '[.units[].id] | join(",")' "$UNITS")" == "pr-14" ]] || fail "hotfix PRs were registered or ordinary PR was skipped ($(jq -c '[.units[].id]' "$UNITS"))"
[[ "${hotfix_label_edits[*]}" == "15:hotfix 13:hotfix 12:hotfix 11:hotfix 10:hotfix" ]] || fail "hotfix PRs were not auto-labeled (${hotfix_label_edits[*]:-none})"
grep -Fq 'hotfix PR#15: could not add configured label hotfix' "$LOG" || fail 'hotfix label write failure was not recorded'
[[ "$(wc -l < "$hotfix_list_calls")" == 1 ]] || fail "register_new_prs read issue labels $(wc -l < "$hotfix_list_calls") times for one tick"
eval "$issue_rest_list_saved"
# The decision follows the loaded config, so a CTO rule change takes effect on the next tick.
CFG="$(jq '.hotfix_lane = {branch_prefixes:["urgent/"],label:"urgent-hotfix"}' <<<"$CFG")"
hotfix_label_edits=(); : > "$hotfix_list_calls"
GH_PR_TABLE="$fixture/urgent-batch-registration-prs.json"; jq -cn --arg sha "$H1" '[{number:15,headRefOid:$sha,headRefName:"urgent/one",isDraft:false,title:"configured prefix",labels:[],body:""},{number:16,headRefOid:$sha,headRefName:"feat/already-hotfix",isDraft:false,title:"configured label",labels:[{name:"urgent-hotfix"}],body:""}]' > "$GH_PR_TABLE"
gh() {
  if [[ "$1 $2" == "pr list" ]]; then
    jq -cn --arg sha "$H1" '[
      {number:15,headRefOid:$sha,headRefName:"urgent/one",isDraft:false,title:"configured prefix",labels:[],body:""},
      {number:16,headRefOid:$sha,headRefName:"feat/already-hotfix",isDraft:false,title:"configured label",labels:[{name:"urgent-hotfix"}],body:""}
    ]'
  elif [[ "$1 $2" == "pr edit" ]]; then hotfix_label_edits+=("$3:$5")
  elif [[ "$1 $2" == "issue list" ]]; then printf '%s\n' "$*" >> "$hotfix_list_calls"; printf '[]\n'
  else eval "${gh_reg_saved/gh ()/gh_g ()}"; gh_g "$@"; fi
}
tick_prs_changed; TICK_HOTFIX_ISSUES='[]'; TICK_HOTFIX_ISSUES_LOADED=false; units '{"units":[]}'; register_new_prs || :
[[ "$(jq '.units | length' "$UNITS")" == 0 && "${hotfix_label_edits[*]}" == "15:urgent-hotfix" && ! -s "$hotfix_list_calls" ]] \
  || fail "custom hotfix config did not classify and label PR before issue lookup (units=$(jq -c '.units' "$UNITS"), labels=${hotfix_label_edits[*]:-none}, issue_reads=$(wc -l < "$hotfix_list_calls"))"
CFG="$(jq '.issue_intake.labels=["ready-for-agent"] | .issue_intake.product_labels=[]' <<<"$CFG")"
gh() {
  if [[ "$1 $2" == "issue list" && "$*" == *"--label ready-for-agent"* ]]; then
    jq -cn '[{number:17,title:"hotfix issue",labels:[{name:"ready-for-agent"},{name:"urgent-hotfix"}]}]'
  else printf '[]\n'; fi
}
[[ -z "$(intake_candidates)" ]] || fail 'configured hotfix issue label entered regular issue intake'
eval "$register_saved"; eval "$gh_reg_saved"; CFG="$cfg_saved"; GH_PR_TABLE="$gh_pr_table_saved"; ROOT="$root_saved"; GH_RUNS='[]'; DISPATCHED=()
)
scheduler_gate_run_case cancel_registration

scheduler_gate_case_refill_repair() (
# cd947d120 起慢拍之间的 in-tick refill() 移除：补派统一由 loop.sh 的补派窗口调 --refill
# （refill_tick）完成，槽位容量在 dispatch_pending 内部判断。--refill 的收割/派发语义由
# scheduler.test.sh 的 --refill 用例覆盖；下方 loop.sh 用例覆盖补派窗口的触发时序。
ensure_clone_source="$(sed -n '/^ensure_clone() {/,/^}/p' "$script_dir/scheduler.d/clones.sh")"
checkout_pr_head_source="$(declare -f checkout_pr_head)"
checkout_pr_head() { :; }
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"
  true & dead=$!; wait "$dead"
  jq -n --argjson d "$dead" --argjson l "$$" '{workers:[{pid:$l},{pid:$d,harvested:true}]}' > "$fixture/w-live.json"
  jq -n --argjson d "$dead" --argjson l "$$" '{workers:[{pid:$l},{pid:$d}]}' > "$fixture/w-done.json"
  [[ -z "$(exited_worker_signature "$fixture/w-live.json")" ]] \
    && [[ "$(exited_worker_signature "$fixture/w-done.json")" == "$dead" ]] ) || fail 'loop does not detect a newly exited worker'
# 补派窗口（#4628）：worker 退出在一次 5 秒轮询内触发 --refill；锁忙时保留触发并重试；
# 慢 tick 仍运行时，释放共享锁后补派必须完成。无退出时按 cadence 触发，空闲时不空转。
rg="$fixture/refill-gap"; mkdir -p "$rg/live" "$rg/state"
cat > "$rg/live/scheduler.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$RG_CALLS"
if [[ "$*" == --refill ]]; then
  mkdir "$RG_LOCK" 2>/dev/null || exit 75
  printf '%s\n' "$BASHPID" > "$RG_LOCK/pid"
  if [[ "${RG_SLOW_PID:-}" =~ ^[1-9][0-9]*$ ]] && kill -0 "$RG_SLOW_PID" 2>/dev/null; then
    printf 'during-slow-tick\n' >> "$RG_DURING"
  fi
  jq '{"workers": [.workers[] | .harvested = true]}' "$RG_STATE/workers.json" > "$RG_STATE/workers.json.tmp" \
    && mv "$RG_STATE/workers.json.tmp" "$RG_STATE/workers.json"
  rm -rf -- "$RG_LOCK"
fi
SH
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"
  A="$rg/state"; LIVE="$rg/live"; export RG_CALLS="$rg/calls" RG_STATE="$rg/state" RG_LOCK="$rg/lock" RG_DURING="$rg/during"
  export RG_SLOW_PID=0; : > "$RG_CALLS"; : > "$RG_DURING"
  true & dead=$!; wait "$dead"
  jq -n --argjson d "$dead" '{workers:[{pid:$d}]}' > "$A/workers.json"
  sleep() { SECONDS=$((SECONDS + 5)); }
  refill_window 6
  [[ -z "${REFILL_PID:-}" ]] || wait "$REFILL_PID"
  while IFS= read -r pid; do wait "$pid" || :; done < <(jobs -pr) ) || fail 'refill window failed with an exited worker'
grep -qx -- '--refill' "$rg/calls" \
  && grep -qx -- '--harvest-station' "$rg/calls" \
  && grep -qx -- '--dispatch-station' "$rg/calls" \
  || fail "an exited worker did not wake harvest, dispatch and refill directly ($(cat "$rg/calls" 2>/dev/null))"
: > "$rg/calls"
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"
  A="$rg/state"; LIVE="$rg/live"; export RG_CALLS="$rg/calls" RG_STATE="$rg/state" RG_LOCK="$rg/lock" RG_DURING="$rg/during"
  export RG_SLOW_PID=0; : > "$RG_CALLS"
  export AUTOPI_REFILL_SECONDS=0
  jq -n --argjson l "$$" '{workers:[{pid:$l}]}' > "$A/workers.json"
  sleep() { SECONDS=$((SECONDS + 5)); }
  refill_window 6
  [[ -z "${REFILL_PID:-}" ]] || wait "$REFILL_PID" ) || fail 'refill window failed on its cadence'
grep -qx -- '--refill' "$rg/calls" || fail "the cadence did not run a refill tick with every worker alive ($(cat "$rg/calls" 2>/dev/null))"
: > "$rg/calls"
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"
  A="$rg/state"; LIVE="$rg/live"; export RG_CALLS="$rg/calls" RG_STATE="$rg/state" RG_LOCK="$rg/lock" RG_DURING="$rg/during"
  export RG_SLOW_PID=0; : > "$RG_CALLS"
  jq -n --argjson l "$$" '{workers:[{pid:$l}]}' > "$A/workers.json"
  sleep() { SECONDS=$((SECONDS + 5)); }
  refill_window 6
  [[ -z "${REFILL_PID:-}" ]] || wait "$REFILL_PID" ) || fail 'refill window failed while idle'
[[ ! -s "$rg/calls" ]] || fail "refill tick ran before its cadence with every worker alive ($(cat "$rg/calls"))"
# A slow tick holding the mutex yields it during a long phase; the refill retries contention
# and dispatches while that slow tick is still alive.
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"
  A="$rg/state"; LIVE="$rg/live"; export RG_CALLS="$rg/calls" RG_STATE="$rg/state" RG_LOCK="$rg/lock" RG_DURING="$rg/during"
  : > "$RG_CALLS"; : > "$RG_DURING"
  command sleep 3 & slow=$!; export RG_SLOW_PID="$slow"
  export AUTOPI_REFILL_SECONDS=2147483647
  mkdir "$RG_LOCK"; printf '%s\n' "$$" > "$RG_LOCK/pid"
  true & dead=$!; wait "$dead"
  jq -n --argjson d "$dead" '{workers:[{pid:$d}]}' > "$A/workers.json"
  polls=0
  sleep() { SECONDS=$((SECONDS + ${1:-0})); polls=$((polls + 1)); (( polls < 2 )) || rm -rf -- "$RG_LOCK"; }
  refill_window 10 "$slow"
  [[ -z "${REFILL_PID:-}" ]] || wait "$REFILL_PID"
  kill "$slow" 2>/dev/null || :; wait "$slow" 2>/dev/null || : ) || fail 'refill did not retry and dispatch while slow tick was alive'
grep -qx -- '--refill' "$rg/calls" && grep -qx 'during-slow-tick' "$rg/during" \
  || fail "refill did not run during a live slow tick ($(cat "$rg/calls" 2>/dev/null); $(cat "$rg/during" 2>/dev/null))"
# 看板数据独立于 tick：refill_window 的 5 秒轮询按 AUTOPI_DASHBOARD_SECONDS 起分离的 --views dashboard，
# 不等它跑完（脚本卡住时窗口照常返回），cadence 之前不起。
dv="$fixture/dash-views"; mkdir -p "$dv/live" "$dv/state"
cp "$(dirname "$0")"/*.py "$dv/live/"
cat > "$dv/live/scheduler.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$DV_CALLS"
while [[ ! -e "$DV_RELEASE" ]]; do command sleep 0.1; done
SH
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"
  A="$dv/state"; LIVE="$dv/live"; export DV_CALLS="$dv/calls" DV_RELEASE="$dv/release"; : > "$DV_CALLS"
  export AUTOPI_DASHBOARD_SECONDS=30 AUTOPI_DISPATCH_STATION_SECONDS=2147483647 AUTOPI_REFILL_SECONDS=2147483647
  echo '{"workers":[]}' > "$A/workers.json"
  sleep() { SECONDS=$((SECONDS + 5)); }
  refill_window 25
  [[ -z "${REFILL_PID:-}" ]] || wait "$REFILL_PID" ) || fail 'refill window failed before the dashboard cadence'
[[ ! -s "$dv/calls" ]] || fail "dashboard views started before their cadence ($(cat "$dv/calls"))"
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"
  A="$dv/state"; LIVE="$dv/live"; export DV_CALLS="$dv/calls" DV_RELEASE="$dv/release"
  export AUTOPI_DASHBOARD_SECONDS=30 AUTOPI_DISPATCH_STATION_SECONDS=2147483647 AUTOPI_REFILL_SECONDS=2147483647
  sleep() { SECONDS=$((SECONDS + 5)); }
  refill_window 40
  [[ -z "${REFILL_PID:-}" ]] || wait "$REFILL_PID" ) || fail 'refill window blocked on a running dashboard views process'
for _ in $(seq 50); do [[ -s "$dv/calls" ]] && break; command sleep 0.1; done
touch "$dv/release"
[[ "$(cat "$dv/calls")" == '--views dashboard' ]] || fail "dashboard views were not launched once on cadence ($(cat "$dv/calls" 2>/dev/null))"
# ci_admission station: the same 5 s poll starts a detached --ci-admission on its own cadence (not before it, once per cadence),
# and a hung pass does not hold the window.
cs="$fixture/ci-station-loop"; mkdir -p "$cs/live" "$cs/state"
cat > "$cs/live/scheduler.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CS_CALLS"
while [[ ! -e "$CS_RELEASE" ]]; do command sleep 0.1; done
SH
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"
  A="$cs/state"; LIVE="$cs/live"; export CS_CALLS="$cs/calls" CS_RELEASE="$cs/release"; : > "$CS_CALLS"
  export AUTOPI_CI_ADMISSION_SECONDS=30 AUTOPI_DISPATCH_STATION_SECONDS=2147483647 AUTOPI_REFILL_SECONDS=2147483647 AUTOPI_DASHBOARD_SECONDS=2147483647
  echo '{"workers":[]}' > "$A/workers.json"
  sleep() { SECONDS=$((SECONDS + 5)); }
  refill_window 25
  [[ -z "${REFILL_PID:-}" ]] || wait "$REFILL_PID" ) || fail 'refill window failed before the ci station cadence'
[[ ! -s "$cs/calls" ]] || fail "the ci station started before its cadence ($(cat "$cs/calls"))"
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"
  A="$cs/state"; LIVE="$cs/live"; export CS_CALLS="$cs/calls" CS_RELEASE="$cs/release"
  export AUTOPI_CI_ADMISSION_SECONDS=30 AUTOPI_DISPATCH_STATION_SECONDS=2147483647 AUTOPI_REFILL_SECONDS=2147483647 AUTOPI_DASHBOARD_SECONDS=2147483647
  sleep() { SECONDS=$((SECONDS + 5)); }
  refill_window 40
  [[ -z "${REFILL_PID:-}" ]] || wait "$REFILL_PID" ) || fail 'refill window blocked on a running ci station pass'
for _ in $(seq 50); do [[ -s "$cs/calls" ]] && break; command sleep 0.1; done
touch "$cs/release"
[[ "$(cat "$cs/calls")" == '--ci-admission' ]] || fail "the ci station was not launched once on cadence ($(cat "$cs/calls" 2>/dev/null))"

# tick 末尾的 full 视图遇到仍在跑的 dashboard 视图时等它放锁（否则体检被跳过）；dashboard 视图照旧直接让位。
( VIEWS_LOCK="$fixture/views-wait.lock"; run_views() { echo "$1" >> "$fixture/views-ran"; }; : > "$fixture/views-ran"
  command sleep 30 & holder=$!; mkdir "$VIEWS_LOCK"; echo "$holder" > "$VIEWS_LOCK/pid"
  views_entry dashboard
  [[ ! -s "$fixture/views-ran" ]] || fail 'a second dashboard views run did not yield to the lock holder'
  sleep() { kill "$holder"; wait "$holder" 2>/dev/null || :; }
  AUTOPI_VIEWS_WAIT_SECONDS=10 views_entry full
  [[ "$(cat "$fixture/views-ran")" == $'dashboard\nhealth' ]] ) || fail 'full views run was skipped while a dashboard views run held the lock'

# 源 checkout 的 HEAD 变了，下一拍前把机制文件同步进运行目录；HEAD 没变不重复同步
sr="$fixture/syncroot"; mkdir -p "$sr/engine/mac-autopilot" "$sr/rt"
git -C "$sr" init -q; printf 'echo synced >> "$SYNC_LOG"\n' > "$sr/engine/mac-autopilot/start.sh"
git -C "$sr" add -A; git -C "$sr" -c user.name=t -c user.email=t@e commit -qm one
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"; A="$sr/rt"; MAC_AUTOPILOT_ROOT="$sr"; export SYNC_LOG="$sr/sync.log"
  sync_from_main; sync_from_main
  git -C "$sr" -c user.name=t -c user.email=t@e commit -qm two --allow-empty; sync_from_main )
[[ "$(wc -l < "$sr/sync.log")" == 2 ]] || fail "runtime sync did not follow main exactly once per new head ($(wc -l < "$sr/sync.log"))"
grep -q 'SYNC runtime from main' "$sr/rt/scheduler.log" || fail 'runtime sync not logged'
# Each tick enters through the live pointer; siblings stay pinned even when it switches mid-tick.
lp="$fixture/live-ticks"; mkdir -p "$lp/one" "$lp/two" "$lp/state/alerts"
printf 'one\n' > "$lp/one/sibling.txt"; printf 'two\n' > "$lp/two/sibling.txt"
cat > "$lp/one/scheduler.sh" <<'SH'
code="$(cd "$(dirname "$0")" && pwd -P)"
ln -sfn "$TICK_FIXTURE/two" "$TICK_FIXTURE/next"
mv -Tf "$TICK_FIXTURE/next" "$TICK_FIXTURE/live"
cat "$code/sibling.txt" >> "$TICK_FIXTURE/seen"
SH
cat > "$lp/two/scheduler.sh" <<'SH'
code="$(cd "$(dirname "$0")" && pwd -P)"
cat "$code/sibling.txt" >> "$TICK_FIXTURE/seen"
SH
ln -s one "$lp/live"
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"; A="$lp/state"; LIVE="$lp/live"; export TICK_FIXTURE="$lp"
  run_tick; run_tick )
[[ "$(cat "$lp/seen")" == $'one\ntwo' ]] || fail 'ticks did not follow live pointer with pinned siblings'

# loop.sh derives the live pointer from the supervisor dir (the units' path), not from where loop.sh sits.
[[ "$( ( AUTOPI_LOOP_LIBRARY_ONLY=true; MAC_AUTOPILOT_SUPERVISOR_DIR="$lp/sup"; source "$(dirname "$0")/loop.sh"; printf %s "$LIVE" ) )" == "$lp/sup/autopi-live" ]] || fail 'loop.sh live pointer is not <supervisor>/autopi-live'

# L76：卡住的一拍被限时终止并告警，loop 照常进入下一拍
lt="$fixture/looptick"; mkdir -p "$lt/alerts"; printf 'exec sleep 60 # wall-clock-allow: stands in for a hung tick that the limit must kill\n' > "$lt/scheduler.sh"
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"; A="$lt"; LIVE="$lt"; AUTOPI_TICK_LIMIT_SECONDS=1 run_tick ) || fail 'run_tick failed on a hung tick'
grep -q 'TICK-TIMEOUT' "$lt/scheduler.log" && grep -q 'TICK-TIMEOUT' "$lt/alerts/waste.md" || fail 'hung tick was not killed and alerted'

# A kill names the running phase and the finished ones, once, in the log and in the alert the health tooling reads.
lt="$fixture/looptick-phase"; mkdir -p "$lt/alerts"; printf 'exec sleep 60 # wall-clock-allow: stands in for a hung tick that the limit must kill\n' > "$lt/scheduler.sh"
printf 'harvest_workers:3s/0gh\ndispatch_pending:812s/4gh\n' > "$lt/.tick-phases"; echo run_merge_lane > "$lt/.tick-phase"
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$(dirname "$0")/loop.sh"; A="$lt"; LIVE="$lt"; AUTOPI_TICK_LIMIT_SECONDS=1 run_tick ) || fail 'run_tick failed on a hung tick with phases'
[[ "$(grep -c 'TICK-TIMEOUT' "$lt/alerts/waste.md")" == 1 ]] || fail 'a tick kill did not raise exactly one alert'
grep -q 'TICK-TIMEOUT.* in phase run_merge_lane after done: harvest_workers:3s/0gh,dispatch_pending:812s/4gh;' "$lt/alerts/waste.md" || fail "tick-timeout alert does not name the phases: $(cat "$lt/alerts/waste.md")"
grep -q 'in phase run_merge_lane after done: harvest_workers:3s/0gh,dispatch_pending:812s/4gh;' "$lt/scheduler.log" || fail 'tick-timeout log line does not name the phases'

# phase() leaves the full tick's running phase and one finished-phase line each; a refill keeps its own marker file.
(
  A="$lt/phase"; mkdir -p "$A"; : > "$A/.tick-phases"; TICK_PHASE_DETAILS=""; TICK_PHASES=""
  tick_gh_calls_count() { echo 0; }
  tick_prs_prime() { :; }
  fixture_phase() { [[ "$(cat "$A/.tick-phase")" == fixture_phase ]] || exit 1; }
  fixture_phase_refill() { :; }
  phase fixture_phase
  [[ "$(cat "$A/.tick-phase")" == fixture_phase && "$(cat "$A/.tick-phases")" =~ ^fixture_phase:[0-9]+s/0gh$ ]] || fail 'phase did not leave the tick marker and one finished line'
  TICK_LOCAL_REFILL=true phase fixture_phase_refill
  [[ "$(cat "$A/.refill-phase")" == fixture_phase_refill && "$(cat "$A/.tick-phase")" == fixture_phase && "$(wc -l < "$A/.tick-phases")" == 1 ]] || fail 'a refill phase touched the full tick markers'
)

# repair 没推出新 head：自动重试两次，第三次转人工
for round in 1 2 3; do
  hist_json="$(jq -cn --arg h "$H1" --argjson n "$((round-1))" '[{stage:"review-request-changes"}] + [range($n) | {stage:"repair-no-push",result:("head "+$h+" unchanged after repair")}, {stage:"repair-delivered"}] + [{stage:"repair-delivered"}]')"
  units "{\"units\":[{\"id\":\"pr-5b\",\"pr\":5,\"stage\":\"rereview-pending\",\"reviewed_sha\":\"$H1\",\"reviewed_pr_head\":\"$H1\",\"review_report\":\"r.md\",\"history\":$hist_json}]}"
  dispatch_pending || :
  if (( round < 3 )); then
    [[ "$(field pr-5b .stage)" == repair-pending ]] || fail "repair-no-push round $round was not retried"
    [[ "$(field pr-5b '.history[-1].head_class // empty')" == unchanged ]] || fail 'dispatch no-push did not record its unchanged head class'
  else
    [[ "$(field pr-5b .stage)" == rereview-pending && "$(field pr-5b .arbiter)" == true ]] || fail 'repair-no-push retried more than twice (expected one arbiter review)'
  fi
done
# No-push repairs on an earlier head do not use up the retries of the current head.
hist_json="$(jq -cn --arg h "$H2" '[{stage:"review-request-changes"},{stage:"repair-no-push",result:("head "+$h+" unchanged after repair")},{stage:"repair-no-push",result:("head "+$h+" unchanged after repair")},{stage:"repair-delivered"}]')"
units "{\"units\":[{\"id\":\"pr-5b\",\"pr\":5,\"stage\":\"rereview-pending\",\"reviewed_sha\":\"$H1\",\"reviewed_pr_head\":\"$H1\",\"review_report\":\"r.md\",\"history\":$hist_json}]}"
dispatch_pending || :
[[ "$(field pr-5b .stage)" == repair-pending ]] || fail "no-push repairs on another head spent this head's retries ($(field pr-5b .stage))"
# A CI failure after approval followed by an unchanged repair returns to native CI within the existing unit-row bound.
gh_head_saved="$GH_HEAD"; gh_runs_saved="$GH_RUNS"; cancel_unit_runs_saved="$(declare -f cancel_unit_runs)"
GH_HEAD="$H1"; GH_RUNS='[{"databaseId":777,"conclusion":"failure","status":"completed","event":"pull_request"}]'; GH_RERUNS=(); DISPATCHED=(); cancel_unit_runs() { :; }
ci_repair_history="$(jq -cn --arg sha "$H1" '[{stage:"review-approve",result:$sha},{stage:"ci-red",result:"external CI failure"},{stage:"repair-delivered"}]')"
units "$(jq -cn --arg sha "$H1" --argjson history "$ci_repair_history" \
  '{units:[{id:"pr-5ci",pr:5,stage:"rereview-pending",reviewed_sha:$sha,reviewed_pr_head:$sha,review_report:"r.md",history:$history}]}')"
for retry in 1 2 3; do
  DISPATCHED=()
  dispatch_pending || :
  [[ "$(field pr-5ci .stage):$(field pr-5ci .approved_sha):$(field pr-5ci .ci_infra_reruns):$(field pr-5ci .ci_rerun_sha)" == "ready-to-merge:$H1:$retry:$H1" \
    && ${#GH_RERUNS[@]} == "$retry" && ${#DISPATCHED[@]} == 0 && "$(field pr-5ci '.arbiter // false')" == false ]] \
    || fail "unchanged approved CI repair did not rerun within the existing bound ($retry; stage=$(field pr-5ci .stage), reruns=${#GH_RERUNS[@]}, dispatches=${DISPATCHED[*]:-none})"
  set_unit pr-5ci '.history += [{stage:"ci-red",result:"external CI failure"},{stage:"repair-delivered"}] | .approved_sha=null | .stage="rereview-pending"'
done
reruns_before=${#GH_RERUNS[@]}; DISPATCHED=()
dispatch_pending || :
[[ "$(field pr-5ci .stage):$(field pr-5ci .ci_infra_reruns)" == "supervisor-review:3" \
  && ${#GH_RERUNS[@]} == "$reruns_before" && ${#DISPATCHED[@]} == 0 \
  && "$(field pr-5ci '.arbiter // false')" == false ]] \
  || fail "exhausted unchanged-approved CI retry budget did not stop at supervisor (stage=$(field pr-5ci .stage), reruns=${#GH_RERUNS[@]}, dispatches=${DISPATCHED[*]:-none})"
GH_RERUNS=(); GH_RERUN_FAIL=1; DISPATCHED=()
units "$(jq -cn --arg sha "$H1" --argjson history "$ci_repair_history" \
  '{units:[{id:"pr-5ci-fail",pr:5,stage:"rereview-pending",reviewed_sha:$sha,reviewed_pr_head:$sha,review_report:"r.md",history:$history}]}')"
dispatch_pending || :
[[ "$(field pr-5ci-fail .stage):$(field pr-5ci-fail '.ci_infra_reruns // 0')" == "supervisor-review:0" \
  && "${GH_RERUNS[*]:-}" == "run rerun 777 --failed" && ${#DISPATCHED[@]} == 0 \
  && "$(field pr-5ci-fail '.arbiter // false')" == false ]] \
  || fail "rejected native rerun spent the bound or dispatched repair (stage=$(field pr-5ci-fail .stage), reruns=${GH_RERUNS[*]:-none})"
GH_RERUNS=(); GH_RERUN_FAIL=0; GH_RUN_LIST_FAIL=1; DISPATCHED=()
units "$(jq -cn --arg sha "$H1" --argjson history "$ci_repair_history" \
  '{units:[{id:"pr-5ci-list-fail",pr:5,stage:"rereview-pending",reviewed_sha:$sha,reviewed_pr_head:$sha,review_report:"r.md",history:$history}]}')"
dispatch_pending || :
[[ "$(field pr-5ci-list-fail .stage):$(field pr-5ci-list-fail '.ci_infra_reruns // 0')" == "supervisor-review:0" \
  && ${#GH_RERUNS[@]} == 0 && ${#DISPATCHED[@]} == 0 \
  && "$(field pr-5ci-list-fail '.arbiter // false')" == false ]] \
  || fail "failed-run listing failure spent the bound or dispatched repair (stage=$(field pr-5ci-list-fail .stage), reruns=${GH_RERUNS[*]:-none})"
GH_RUN_LIST_FAIL=0; GH_RUNS='[{"databaseId":777,"conclusion":"failure","status":"completed","event":"pull_request"},{"databaseId":778,"conclusion":"failure","status":"completed","event":"pull_request"}]'; GH_RERUN_FAIL_ID=778; GH_RERUNS=(); DISPATCHED=()
units "$(jq -cn --arg sha "$H1" --argjson history "$ci_repair_history" \
  '{units:[{id:"pr-5ci-partial-fail",pr:5,stage:"rereview-pending",reviewed_sha:$sha,reviewed_pr_head:$sha,review_report:"r.md",history:$history}]}')"
dispatch_pending || :
[[ "$(field pr-5ci-partial-fail .stage):$(field pr-5ci-partial-fail '.ci_infra_reruns // 0'):$(field pr-5ci-partial-fail '.ci_rerun_sha // "none"')" == "supervisor-review:0:none" \
  && "${GH_RERUNS[*]}" == "run rerun 777 --failed run rerun 778 --failed" && ${#DISPATCHED[@]} == 0 \
  && "$(field pr-5ci-partial-fail '.arbiter // false')" == false ]] \
  || fail "partially rejected rerun batch advanced the head or dispatched repair (stage=$(field pr-5ci-partial-fail .stage), reruns=${GH_RERUNS[*]:-none})"
GH_RUN_LIST_FAIL=0; GH_RERUN_FAIL_ID=; GH_RERUNS=(); DISPATCHED=()
# ci-test-red entry cancels the head's other in-progress runs, so the red run is usually "cancelled", not "failure".
GH_RUN_JSON='[{"databaseId":901,"conclusion":"cancelled"},{"databaseId":902,"conclusion":"success"}]'
ci_test_red_history="$(jq -cn --arg sha "$H1" '[{stage:"review-approve",result:$sha},{stage:"ci-test-red",result:"required check cancelled"},{stage:"repair-delivered"}]')"
units "$(jq -cn --arg sha "$H1" --argjson history "$ci_test_red_history" \
  '{units:[{id:"pr-5ci-cancelled",pr:5,stage:"rereview-pending",reviewed_sha:$sha,reviewed_pr_head:$sha,review_report:"r.md",history:$history}]}')"
dispatch_pending || :
[[ "$(field pr-5ci-cancelled .stage):$(field pr-5ci-cancelled '.ci_infra_reruns // 0')" == "ready-to-merge:1" \
  && "${GH_RERUNS[*]:-}" == "run rerun 901 --failed" && ${#DISPATCHED[@]} == 0 \
  && "$(field pr-5ci-cancelled '.arbiter // false')" == false ]] \
  || fail "ci-test-red repair with a cancelled run did not rerun within the bound (stage=$(field pr-5ci-cancelled .stage), reruns=${GH_RERUNS[*]:-none})"
# The ci-test-red entry names the failing suites and tests: vitest facts and engine suite lines, bounded.
[[ "$(ci_red_tests "$(printf '%s\n%s\n' '{"suites":[{"file":"a/b.test.ts","tests":[{"name":"does x","msg":"m"}],"more":0}],"more":0}' '{"pipelineSuites":["engine/x.test.sh","packages/fixture/test.sh"]}')")" == '["a/b.test.ts","does x","engine/x.test.sh"]' \
  && "$(ci_red_tests "")" == '[]' \
  && "$(ci_red_tests "" "required check")" == '["required check"]' \
  && "$(ci_red_tests "not-json" "required check")" == '["required check"]' ]] || fail "ci_red_tests did not list the failing suites and tests"
GH_RUN_JSON=
GH_RUNS='[{"databaseId":777,"conclusion":"cancelled","status":"completed","event":"pull_request"}]'; GH_RERUN_FAIL_ID=
eval "$cancel_unit_runs_saved"; GH_HEAD="$gh_head_saved"; GH_RUNS="$gh_runs_saved"; GH_RERUNS=()
DISPATCHED=()
units '{"units":[{"id":"pr-6","pr":6,"stage":"rereview-pending","history":[]}]}'
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == "review:pr-6:$H1" ]] || fail "rereview without a baseline must be a full review (got ${DISPATCHED[*]:-none})"
[[ "$DISPATCH_PROMPT" == *".agents/skills/code-review/SKILL.md"* ]] || fail 'full review prompt does not reference the canonical contract'
[[ "$(field pr-6 .review_sha)" == "$H1" ]] || fail 'dispatched review sha not recorded'
[[ "$DISPATCH_PR_HEAD" == "$H1" ]] || fail 'dispatched review did not retain its observed PR head'

# L63：PR 车道的修复推送会同时移动 PR head 与候选；上轮 head 是祖先就必须走增量复审，不能回落成全量重审。
rr="$fixture/wt-pr-7"; rm -rf "$rr"; command git init -q -b main "$rr"
command git -C "$rr" commit -q --allow-empty -m reviewed; R1="$(command git -C "$rr" rev-parse HEAD)"
command git -C "$rr" commit -q --allow-empty -m repair; R2="$(command git -C "$rr" rev-parse HEAD)"
command git -C "$rr" checkout -q --orphan rebased; command git -C "$rr" commit -q --allow-empty -m rebased; R3="$(command git -C "$rr" rev-parse HEAD)"
DISPATCHED=(); GH_HEAD="$R2"
units "{\"units\":[{\"id\":\"pr-7\",\"pr\":7,\"stage\":\"rereview-pending\",\"reviewed_sha\":\"$R1\",\"reviewed_pr_head\":\"$R1\",\"review_report\":\"review-7-T1.md\",\"history\":[]}]}"
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == "rereview:pr-7:$R2" && "$DISPATCH_PR_HEAD" == "$R2" ]] || fail "repair push (PR head moved, old head is an ancestor) did not get an incremental rereview (got ${DISPATCHED[*]:-none})"
[[ "$DISPATCH_PROMPT" == *"$R1..$R2"* && "$DISPATCH_PROMPT" == *".agents/skills/code-review/SKILL.md"* ]] \
  || fail 'incremental rereview prompt lost its repair delta or canonical contract reference'
DISPATCHED=(); GH_HEAD="$R2"
units "{\"units\":[{\"id\":\"pr-7\",\"pr\":7,\"stage\":\"rereview-pending\",\"reviewed_sha\":\"$R1\",\"reviewed_pr_head\":\"$R1\",\"review_report\":\"review-7-T1.md\",\"history\":[],\"review_findings\":[{\"disposition_block\":\"ok\",\"dispositions\":[{\"id\":\"F1\",\"disposition\":\"fixed\",\"reason\":\"tenant predicate now precedes the write\"}]}]}]}"
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == "rereview:pr-7:$R2" && "$DISPATCH_PROMPT" == *"F1: fixed"* \
  && "$DISPATCH_PROMPT" == *"tenant predicate now precedes the write"* ]] || fail "incremental rereview did not consume persisted author dispositions: ${DISPATCHED[*]:-none}; prompt=${DISPATCH_PROMPT}"
DISPATCHED=(); GH_HEAD="$R3"
units "{\"units\":[{\"id\":\"pr-7\",\"pr\":7,\"stage\":\"rereview-pending\",\"reviewed_sha\":\"$R1\",\"reviewed_pr_head\":\"$R1\",\"review_report\":\"review-7-T1.md\",\"history\":[]}]}"
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == "review:pr-7:$R3" ]] || fail "rewritten history (old head not an ancestor) must get a full review (got ${DISPATCHED[*]:-none})"
GH_HEAD="$H1"

DISPATCHED=()
units "{\"units\":[{\"id\":\"pr-7b\",\"pr\":7,\"stage\":\"rereview-pending\",\"reviewed_sha\":\"$H1\",\"reviewed_pr_head\":\"$H2\",\"review_report\":\"review-7-T1.md\",\"history\":[]}]}"
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == "review:pr-7b:$H1" && "$DISPATCH_PR_HEAD" == "$H1" ]] || fail 'changed PR head with unchanged local candidate did not trigger a fresh full review'

# #4411: the worker clone seeded from a depth-one scheduler checkout must fetch full history;
# otherwise the real rereview-pending tick cannot prove that the prior reviewed SHA is an ancestor.
shallow="$fixture/shallow-rereview"; rm -rf "$shallow"; mkdir -p "$shallow"
command git init -q --bare "$shallow/remote.git"
command git init -q -b main "$shallow/source"
command git -C "$shallow/source" config user.email t@example.invalid
command git -C "$shallow/source" config user.name t
command git -C "$shallow/source" commit -q --allow-empty -m base-1
command git -C "$shallow/source" commit -q --allow-empty -m reviewed-before-shallow-boundary
SR1="$(command git -C "$shallow/source" rev-parse HEAD)"
command git -C "$shallow/source" commit -q --allow-empty -m base-2
shallow_main="$(command git -C "$shallow/source" rev-parse HEAD)"
command git -C "$shallow/source" remote add origin "$shallow/remote.git"
command git -C "$shallow/source" push -q -u origin main
command git --git-dir="$shallow/remote.git" symbolic-ref HEAD refs/heads/main
command git -C "$shallow/source" checkout -q -b agent/issue-7
command git -C "$shallow/source" commit -q --allow-empty -m repair
SR2="$(command git -C "$shallow/source" rev-parse HEAD)"
command git -C "$shallow/source" push -q origin agent/issue-7
command git --git-dir="$shallow/remote.git" update-ref refs/pull/77/head "$SR2"
command git clone -q --depth 1 "file://$shallow/remote.git" "$shallow/root"
[[ "$(command git -C "$shallow/root" rev-parse --is-shallow-repository)" == true ]] \
  || fail 'shallow rereview fixture did not create a depth-one scheduler checkout'
saved_root="$ROOT"; saved_main_head="$MAIN_HEAD"; saved_wt_root="$WT_ROOT"; saved_gh_head="$GH_HEAD"
ROOT="$shallow/root"; MAIN_HEAD="$shallow_main"; WT_ROOT="$shallow/worktrees"
eval "$ensure_clone_source"; eval "$checkout_pr_head_source"
DISPATCHED=(); GH_HEAD="$SR2"
units "{\"units\":[{\"id\":\"pr-shallow-7\",\"pr\":77,\"stage\":\"rereview-pending\",\"reviewed_sha\":\"$SR1\",\"reviewed_pr_head\":\"$SR1\",\"review_report\":\"review-shallow-7-T1.md\",\"history\":[]}]}"
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == "rereview:pr-shallow-7:$SR2" && "$DISPATCH_PR_HEAD" == "$SR2" ]] \
  || fail "a shallow worker clone fell back to a full review instead of rereview (got ${DISPATCHED[*]:-none})"
[[ "$DISPATCH_PROMPT" == *"$SR1..$SR2"* ]] || fail 'shallow-clone rereview did not retain its repair delta'
eval "$ensure_clone_stub"; eval "$checkout_pr_head_stub"
ROOT="$saved_root"; MAIN_HEAD="$saved_main_head"; WT_ROOT="$saved_wt_root"
GH_HEAD="$saved_gh_head"

DISPATCHED=()
units '{"units":[
 {"id":"pr-8","pr":8,"stage":"repair-pending","history":[{"stage":"review-request-changes"},{"stage":"review-request-changes"},{"stage":"review-request-changes"},{"stage":"review-request-changes"},{"stage":"review-request-changes"}]},
 {"id":"pr-9","pr":9,"stage":"ready-to-merge","history":[{"stage":"review-request-changes"},{"stage":"repair-delivered"},{"stage":"review-request-changes"},{"stage":"repair-delivered"},{"stage":"review-approve"},{"stage":"x"}]}]}'
dispatch_pending || :
[[ "$(field pr-8 .stage)" == review-pending && "$(field pr-8 .arbiter)" == true ]] || fail 'loop-breaker did not turn 5 failed rounds into one arbiter review'
[[ "$(field pr-8 '.history[-1].decision.decision')" == 'Route to one arbiter review' \
  && "$(field pr-8 '.history[-1].decision.why')" == 'review loop reached breaker threshold' \
  && "$(field pr-8 '.history[-1].decision.evidence')" == '5 failed rounds; no prior arbiter review' \
  && "$(field pr-8 '.history[-1].decision.owner')" == scheduler ]] || fail 'loop-breaker arbiter choice lacks its decision record'
[[ "$(field pr-9 .stage)" == ready-to-merge ]] || fail 'loop-breaker parked an approved unit'
units '{"units":[{"id":"pr-8","pr":8,"stage":"repair-pending","history":[{"stage":"arbiter-review"},{"stage":"review-request-changes"},{"stage":"review-request-changes"},{"stage":"review-request-changes"},{"stage":"review-request-changes"},{"stage":"review-request-changes"}]}]}'
DISPATCHED=()
dispatch_pending || :
[[ "$(field pr-8 .stage)" == supervisor-review \
  && "$(field pr-8 '.history[-1].decision.decision')" == 'Stop automated repair and escalate to supervisor' \
  && "$(field pr-8 '.history[-1].decision.evidence')" == '5 failed rounds after an arbiter review' ]] || fail 'loop-breaker after an arbiter review did not record its stop decision'
# supervisor-requeue 之后重新计回合
units '{"units":[{"id":"pr-8b","pr":8,"stage":"review-pending","history":[{"stage":"review-request-changes"},{"stage":"review-request-changes"},{"stage":"review-request-changes"},{"stage":"review-request-changes"},{"stage":"review-request-changes"},{"stage":"supervisor-requeue"},{"stage":"review-request-changes"}]}]}'
DISPATCHED=()
dispatch_pending || :
[[ "$(field pr-8b .stage)" != supervisor-review && "${DISPATCHED[0]:-}" == review:pr-8b:* ]] || fail 'supervisor-requeue did not reset the loop-breaker count'
# 终身上限：重排清零了 loop_rounds，但总共 8 轮打回仍转 supervisor 拆票，且裁决后再给 4 轮（pr-3863）
rc8='{"stage":"review-request-changes"}'
units "{\"units\":[{\"id\":\"pr-8c\",\"pr\":8,\"stage\":\"repair-pending\",\"history\":[$rc8,$rc8,$rc8,$rc8,{\"stage\":\"supervisor-requeue\"},$rc8,$rc8,$rc8,{\"stage\":\"supervisor-requeue\"},$rc8]}]}"
DISPATCHED=()
dispatch_pending || :
[[ "$(field pr-8c .stage)" == supervisor-review && "$(field pr-8c .note)" == non-converging:* && "$(field pr-8c .loop_total_allowed)" == 12 && -z "${DISPATCHED[0]:-}" ]] \
  || fail "8 request-changes rounds in total did not go to the supervisor for a re-scope ($(field pr-8c .stage) $(field pr-8c .loop_total_allowed))"
set_unit pr-8c '.stage="repair-pending" | .note=""'
dispatch_pending || :
[[ "$(field pr-8c .stage)" != supervisor-review ]] || [[ "$(field pr-8c .note)" != non-converging:* ]] || fail 'a supervisor-requeued unit was escalated again before its 4 extra rounds'

[[ "$(review_prompt 1 t "$H1" r.md)" == *".agents/skills/code-review/SKILL.md"* ]] || fail 'review prompt lacks the canonical contract reference'
[[ "$(review_prompt 1 t "$H1" r.md direct-main)" != *"直落 main"* ]] || fail 'review prompt still describes direct-main delivery'
[[ "$(review_prompt 1 t "$H1" r.md pr)" != *"非产品快车道"* ]] || fail 'PR-lane review prompt got the fast-lane rule'
)
scheduler_gate_run_case refill_repair

scheduler_gate_case_merge_approval() (
scheduler_gate_dispatch_provider_fixture
# 红测试证据：只列本 head 或上一 head 的 ci-test-red 测试名；无红或只在更早 head 红则不加段
declare -F ci_red_evidence_rule >/dev/null || fail 'no ci_red_evidence_rule for the review prompt'
OLD=2222222222222222222222222222222222222222
red_unit() { jq -cn --arg h "$1" '{history:[{stage:"ci-test-red",head:$h,tests:["a.test.ts","does x"]}]}'; }
[[ "$(ci_red_evidence_rule "$(red_unit "$H1")" "$H1")" == *"CI on this head (or the previous head) failed these tests: a.test.ts, does x."* ]] || fail 'red on the current head did not reach the review prompt'
[[ -z "$(ci_red_evidence_rule '{"history":[]}' "$H1")" ]] || fail 'a unit without red got a CI evidence block'
[[ -z "$(ci_red_evidence_rule "$(red_unit "$OLD")" "$H1")" ]] || fail 'red only on an older head got a CI evidence block'
[[ "$(ci_red_evidence_rule "$(red_unit "$OLD")" "$H1" "$OLD")" == *"does x."* ]] || fail 'red on the previous head was left out'

# repair 先合入最新 main：落后过多的分支过不了 push preflight 的 freshness 门禁（#3859 三轮修复都没推上）
DISPATCHED=(); DISPATCH_PROMPT=""
units '{"units":[{"id":"pr-14","pr":14,"lane":"direct-main","stage":"repair-pending","review_report":"review-14.md","history":[]}]}'
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == repair:pr-14:* && "$DISPATCH_PROMPT" == *"git merge --no-edit origin/main"* && "$DISPATCH_PROMPT" != *"禁止：动主 checkout、merge"* ]] || fail 'repair prompt does not merge origin/main before pushing (or still forbids merge)'
[[ "$DISPATCH_PROMPT" == *"不运行测试文件或套件"* && "$DISPATCH_PROMPT" == *"PR CI 是测试收据"* ]] || fail 'repair prompt does not leave tests to PR CI'
# 兄弟出口：评审点名一个出口时，repair 必须枚举该函数全部出口并各补一条回归测试（issue-5928 四轮逐个补出口）
[[ "$DISPATCH_PROMPT" == *"同一函数的兄弟出口也要枚举"*"各补一条回归测试"* ]] || fail 'repair prompt lacks the sibling-exit rule'

# ---------- 合并门：批准必须等于当前 head，merge 带 --match-head-commit ----------
# 每个用例重写 units 后先作废 census（进程内 + 60 s 共享文件）：前一个用例留下的文件会让
# 新出现的 PR 在本窗口里查不到 head（同用例内 lane 自己的 invalidation 仍照旧）。
MAIN_HEAD="$M1"
gate_eval_sha() { printf '%s' "$M1"; }
git() {
  if [[ " $* " == *" ls-remote "* ]]; then printf '%s\trefs/heads/main\n' "$MAIN_HEAD"
  elif [[ "${1:-}" == -C && "${3:-}" == fetch && ( "${!#}" == refs/pull/*/head || "${!#}" == +refs/pull/*/head:refs/autopi/merge-candidates/* ) ]]; then return 0
  elif [[ "${1:-}" == -C && "${3:-}" == rev-parse && ( "${5:-}" == FETCH_HEAD* || "${5:-}" == refs/autopi/merge-candidates/* ) ]]; then echo "$GH_HEAD"
  else command git "$@"; fi
}
mkdir -p "$ROOT/engine"
cat > "$ROOT/engine/rule-lane.sh" <<'SH'
#!/usr/bin/env bash
printf 'rule-lane: decision=pass actor=%s touched=0\n' "${ZF_AGENT_NAME:-unit}"
SH
GH_RUNS="[{\"headSha\":\"$M1\",\"conclusion\":\"success\",\"status\":\"completed\",\"createdAt\":\"2026-10-19T00:00:00Z\",\"databaseId\":7}]"
units "{\"units\":[{\"id\":\"pr-10\",\"pr\":10,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H2\",\"history\":[]}]}"
run_merge_lane || :
[[ ${#GH_MERGES[@]} == 0 && "$(field pr-10 .stage)" == rereview-pending ]] || fail 'PR merged although head moved after approval'
units "{\"units\":[{\"id\":\"pr-11\",\"pr\":11,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
GH_MERGE_SHA="$M2"
GH_CHECKS='[{"name":"Pipeline suites","bucket":"pass"}]'
run_merge_lane || :
unset GH_CHECKS
[[ "${GH_MERGES[0]:-}" == *"--match-head-commit $H1"* ]] || fail "merge not pinned to the approved head (${GH_MERGES[*]:-none})"
[[ "$(field pr-11 .stage)" == merged && "$(field pr-11 .merge_sha)" == "$M2" && "$(field pr-11 .verified_by)" == ci && "$(field pr-11 '.history[-1].result')" == *'verified_by=ci'* ]] || fail 'a green pipeline PR did not merge straight to merged with its CI verification stamp'
units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-11-evidence",pr:11,stage:"ready-to-merge",approved_sha:$sha,self_check_status:"pass",self_check_sha:$sha,verification:{exit_code:0,sha:$sha},history:[]}]}')"
GH_CHECKS='[{"name":"Pipeline suites","bucket":"pass"}]'; GH_MERGES=(); run_merge_lane || :; unset GH_CHECKS
[[ "$(field pr-11-evidence .verified_by)" == evidence && "$(field pr-11-evidence '.history[-1].result')" == *'verified_by=evidence'* ]] || fail 'a same-head passing verification was not stamped as evidence'
# Pipeline PRs merge independently on their own checks: no batch, no merging state, no interim-run cancel.
gh_int_saved="$(declare -f gh)"
gh() {
  # ${n:-}：按 head 读 check-runs 的 api 调用只有 4 个参数，set -u 下裸 $5 会炸掉整个包装
  if [[ "${1:-} ${2:-} ${3:-} ${5:-}" == "pr view 11 mergeCommit" ]]; then echo "$M1"
  elif [[ "${1:-} ${2:-} ${3:-} ${5:-}" == "pr view 12 mergeCommit" ]]; then echo "$M2"
  else eval "${gh_int_saved/gh ()/gh_i ()}"; gh_i "$@"; fi
}
units "{\"units\":[{\"id\":\"pr-11\",\"pr\":11,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"history\":[]},{\"id\":\"pr-12\",\"pr\":12,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
GH_CHECKS='[{"name":"Pipeline suites","bucket":"pass"}]'
run_merge_lane || :; unset GH_CHECKS
[[ "$(field pr-11 .stage)" == merged && "$(field pr-12 .stage)" == merged && "$(field pr-12 '.batch_tip // "none"')" == none ]] || fail 'two ready pipeline PRs did not merge independently'
eval "$gh_int_saved"; GH_MERGES=()
grep -q 'merge lane open' "$A/alerts/gate.md" || fail 'gate status not recorded'
lines="$(wc -l < "$A/alerts/gate.md")"
gate_note "GATE main=$M1 suites=success — merge lane open"
[[ "$(wc -l < "$A/alerts/gate.md")" == "$lines" ]] || fail 'unchanged gate state was re-appended'

# A draft PR with otherwise green checks must never reach gh pr merge.
(
  GH_PR_TABLE="$fixture/draft-merge.json"; echo '[]' > "$GH_PR_TABLE"
  gh_pr_open 11 "$H1" true MERGEABLE agent/issue-11
  units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-draft-merge",pr:11,branch:"agent/issue-11",stage:"ready-to-merge",approved_sha:$sha,gated:true,ci_ready_sha:$sha,ci_ready_at:"2026-10-28T22:00:00Z",history:[]}]}')"
  tick_prs_changed; GH_MERGES=(); : > "$LOG"
  run_merge_lane || :
  [[ ${#GH_MERGES[@]} == 0 && "$(field pr-draft-merge .stage)" == ready-to-merge ]] || fail 'a draft PR reached gh pr merge'
  grep -Fq 'merge skipped PR#11 (draft' "$LOG" || fail 'draft merge block lacks its reason'
  # slot_sync 的 update-branch 让 draft 的 head 变了：批准要在 draft 跳过之前沿用，否则名额永远不 ready（10-29 卡死 8 个名额）
  echo '[]' > "$GH_PR_TABLE"; gh_pr_open 11 "$H2" true MERGEABLE agent/issue-11
  units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-draft-merge",pr:11,branch:"agent/issue-11",stage:"ready-to-merge",approved_sha:$sha,gated:true,history:[]}]}')"
  approval_carries() { [[ "$2" == "$H1" && "$3" == "$H2" ]]; }
  tick_prs_changed; GH_MERGES=(); : > "$LOG"
  run_merge_lane || :
  [[ "$(field pr-draft-merge .approved_sha)" == "$H2" && ${#GH_MERGES[@]} == 0 ]] || fail 'a draft whose head moved by a clean update-branch did not carry its approval'
)

(
  GH_PR_TABLE="$fixture/carry-ready.json"; echo '[]' > "$GH_PR_TABLE"
  carry_green='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-03T11:00:00Z"}]'
  # 干净 update-branch 换 head、新 head 检查全绿：批准和 ready 证据一起换 head，本拍直接合并
  gh_pr_open 21 "$H2" false MERGEABLE agent/issue-21 "$carry_green"
  units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-carry-merge",pr:21,branch:"agent/issue-21",stage:"ready-to-merge",approved_sha:$sha,gated:true,ci_ready_sha:$sha,ci_ready_at:"2026-11-03T10:30:00Z",history:[]}]}')"
  approval_carries() { [[ "$2" == "$H1" && "$3" == "$H2" ]]; }
  GH_HEAD="$H2"; GH_MERGE_SHA="$M2"; tick_prs_changed; GH_MERGES=(); : > "$LOG"
  run_merge_lane || :
  [[ "$(field pr-carry-merge .stage)" == merged && "${GH_MERGES[0]:-}" == *"--match-head-commit $H2"* ]] \
    || fail "carried approval with green checks on the new head did not merge (${GH_MERGES[*]:-none})"
  [[ "$(field pr-carry-merge .ci_ready_sha)" == "$H2" ]] || fail 'approval carry left the ready evidence on the old head'
  [[ "$(field pr-carry-merge .ci_ready_at)" == "2026-11-03T10:30:00Z" ]] || fail 'approval carry rewrote the ready floor instead of keeping it'
  # 非干净更新（夹带改动/多亲）：不沿用批准也不沿用 ready 证据，回 rereview
  echo '[]' > "$GH_PR_TABLE"; gh_pr_open 22 "$H2" false MERGEABLE agent/issue-22 "$carry_green"
  units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-carry-dirty",pr:22,branch:"agent/issue-22",stage:"ready-to-merge",approved_sha:$sha,gated:true,ci_ready_sha:$sha,ci_ready_at:"2026-11-03T10:30:00Z",history:[]}]}')"
  approval_carries() { return 1; }
  tick_prs_changed; GH_MERGES=(); : > "$LOG"
  run_merge_lane || :
  [[ "$(field pr-carry-dirty .stage)" == rereview-pending && ${#GH_MERGES[@]} == 0 ]] \
    || fail 'a head that is not a clean update-branch merge was not sent back to review'
  [[ "$(field pr-carry-dirty .ci_ready_sha)" == "$H1" ]] || fail 'a non-clean update moved or kept ready evidence for a head that never passed it'
  # 从未有 ready 证据的门控单元：沿用批准不发明证据，ready 门照旧挡住
  echo '[]' > "$GH_PR_TABLE"; gh_pr_open 23 "$H2" false MERGEABLE agent/issue-23 "$carry_green"
  units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-carry-noevidence",pr:23,branch:"agent/issue-23",stage:"ready-to-merge",approved_sha:$sha,gated:true,history:[]}]}')"
  approval_carries() { [[ "$2" == "$H1" && "$3" == "$H2" ]]; }
  tick_prs_changed; GH_MERGES=(); : > "$LOG"
  run_merge_lane || :
  [[ "$(field pr-carry-noevidence .approved_sha)" == "$H2" && "$(field pr-carry-noevidence .stage)" == ready-to-merge \
    && "$(field pr-carry-noevidence '.ci_ready_sha // "none"')" == none && ${#GH_MERGES[@]} == 0 ]] \
    || fail 'the approval carry fabricated ready evidence that was never recorded'
  grep -Fq 'merge skipped PR#23 (ready_for_review evidence missing for approved head)' "$LOG" \
    || fail 'a gated unit without ready evidence merged or lost its skip reason'
)


)
scheduler_gate_run_case merge_approval

scheduler_gate_case_merge_nonblocking() (
# L69：候选检查并行预取，只等预取进程——worker 也是本 shell 的后台子进程，合并车道不能等它们
sleep 30 & bg_worker=$! # wall-clock-allow: proves the merge lane does not wait for an unrelated long-running background child
t0=$SECONDS # wall-clock-allow: proves the merge lane does not wait for an unrelated long-running background child
GH_MERGES=(); GH_RERUNS=(); GH_MERGE_SHA="$M2"; GH_CHECKS='[{"name":"Pipeline suites","bucket":"pass"}]'
units "{\"units\":[{\"id\":\"pr-11b\",\"pr\":11,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H2\",\"history\":[]}]}"
run_merge_lane || :
(( SECONDS - t0 < 20 )) || fail "merge lane waited for an unrelated background worker" # wall-clock-allow: proves the merge lane does not wait for an unrelated long-running background child
kill "$bg_worker" 2>/dev/null; wait "$bg_worker" 2>/dev/null || :

)
scheduler_gate_run_case merge_nonblocking

scheduler_gate_case_ci_retry() (
# ---------- 合并车道：CI 红先重跑一次，同一 head 重跑后仍红才派 repair（不再每拍空转） ----------
gh_merge_stub="$(declare -f gh)"
# 只拦 pr-12/13 场景的 approved head（H1）：wip gate 对其它 head 的 run list --commit 查询
# 要落回基础桩按 GH_RUN_JSON 应答（e5c021f3b 的 82/99 夹具），不能被这里吞成 99。
gh() { if [[ "$1 $2" == "run list" && "$3" == --commit && "$4" == "$H1" ]]; then
  if [[ "$GH_CHECKS" == *'"bucket":"cancel"'* ]]; then printf '%s\n' '[{"databaseId":99,"conclusion":"cancelled"}]'; else printf '%s\n' '[{"databaseId":99,"conclusion":"failure"}]'; fi
else eval "${gh_merge_stub/gh ()/gh_m ()}"; gh_m "$@"; fi; }
GH_CHECKS='[{"name":"suites","bucket":"fail"},{"name":"lint","bucket":"pass"}]'
(
  CI_RUN_JOBS_CACHE[901]=stale
  TICK_UNFINISHED='[{"databaseId":901}]'; TICK_UNFINISHED_LOADED=true
  TICK_UNFINISHED_IN_PROGRESS_OK=true TICK_UNFINISHED_ALL_OK=true
  tick_rest_usage_begin() { :; }
  tick_gh_calls_begin
  [[ ${#CI_RUN_JOBS_CACHE[@]} == 0 && "$TICK_UNFINISHED_LOADED" == false \
    && "$TICK_UNFINISHED_IN_PROGRESS_OK" == false && "$TICK_UNFINISHED_ALL_OK" == false && -z "$TICK_UNFINISHED" ]]
) || fail 'a new tick kept prior run/job snapshots'
GH_MERGES=(); GH_RERUNS=()
units "{\"units\":[{\"id\":\"pr-12\",\"pr\":12,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"review_report\":\"r.md\",\"history\":[]}]}"
run_merge_lane || :
[[ ${#GH_MERGES[@]} == 0 && "$(field pr-12 .stage)" == ready-to-merge && "$(field pr-12 .ci_rerun_sha)" == "$H1" ]] || fail 'first red CI was not just rerun'
[[ "${GH_RERUNS[*]:-}" == *"rerun 99 --failed"* ]] || fail "failed run not rerun (${GH_RERUNS[*]:-none})"
run_merge_lane || :
[[ "$(field pr-12 .stage)" == repair-pending && "$(field pr-12 '.approved_sha // "none"')" == none ]] || fail 'CI still red after rerun not sent to repair'
[[ "$(field pr-12 .repair_hint)" == *suites* ]] || fail 'repair hint lacks the failing check'
# L64：只有取消、没有失败的检查（流水线自己取消的）不是代码结论：重启被取消的 job，不耗重跑额度、不作废批准；
# 已用过重跑额度的 head 也一样（pr-2609）。同一 head 连续 3 次后交 supervisor。
GH_CHECKS='[{"name":"suites","bucket":"cancel"},{"name":"lint","bucket":"pass"}]'; GH_RERUNS=()
units "{\"units\":[{\"id\":\"pr-13\",\"pr\":13,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"ci_rerun_sha\":\"$H1\",\"history\":[]}]}"
run_merge_lane || :
[[ "$(field pr-13 .stage)" == ready-to-merge && "$(field pr-13 .approved_sha)" == "$H1" && "$(field pr-13 .ci_cancel_reruns)" == 1 ]] || fail "cancelled-only checks dropped the approval or went to repair ($(field pr-13 .stage))"
[[ "${GH_RERUNS[*]:-}" == *"rerun 99 --failed"* ]] || fail "cancelled run not restarted (${GH_RERUNS[*]:-none})"
run_merge_lane || :; run_merge_lane || :
[[ "$(field pr-13 .stage)" == ready-to-merge && "$(field pr-13 .ci_cancel_reruns)" == 3 ]] || fail 'cancel restarts not counted per head'
run_merge_lane || :
[[ "$(field pr-13 .stage)" == supervisor-review && "$(field pr-13 .approved_sha)" == "$H1" \
  && "$(field pr-13 '.history[-1].decision.decision')" == 'Stop CI retries and escalate repeated cancellation to supervisor' \
  && "$(field pr-13 '.history[-1].decision.evidence')" == "head $H1 after 3 restarts:"* ]] || fail 'repeatedly cancelled checks were not bounded and recorded'
# CI slot and precheck cases run in scheduler-gates-ci-slots.test.sh.
# Later gate cases still use this fixture root and the original configuration.
)
scheduler_gate_run_case ci_retry

scheduler_gate_case_ci_merge_lane() (
gh_merge_stub="$(declare -f gh)"
ci_merge_subcase="${SCHED_TEST_SUBCASE:-all}"
wr="$fixture/wip-root"; mkdir -p "$wr/engine/night"
printf '#!/usr/bin/env bash\necho "$2" >> "%s/cancelled"\necho "${ZF_CANCEL_REASON-unset}" >> "%s/reasons"\n' "$wr" "$wr" > "$wr/engine/night/main-ci-recovery.sh"
CFG_SAVED="$CFG"; GH_RUN_JSON=; TICK_UNFINISHED=""; GH_RERUNS=()
GH_RUNNERS='{"runners":[{"id":1,"status":"online","labels":[{"name":"cihost-ci"}]},{"id":2,"status":"offline","labels":[{"name":"cihost-ci"}]},{"id":3,"status":"online","labels":[{"name":"cihost-ci-main"}]}]}'; GH_RUN_JOBS='{}'
if [[ "$ci_merge_subcase" == all || "$ci_merge_subcase" == runner_failure ]]; then
GH_CHECKS='[{"name":"suites","bucket":"fail"},{"name":"lint","bucket":"pass"}]'
# runner 环境步骤红（磁盘门）不是代码结论：保留批准再重跑，连红 3 次交 supervisor，不派 repair
gh() {
  if [[ "$1 $2" == "run list" && "$3" == --commit ]]; then
    printf '[{"databaseId":99,"attempt":%s,"conclusion":"failure"}]\n' "${GH_RUN_ATTEMPT:-1}"
  elif [[ "$1 $2" == "api -i" && "$*" == *"actions/runs/99/jobs?per_page=100"* ]]; then
    local jq_expr="" previous="" arg step_json raw body
    for arg in "$@"; do [[ "$previous" == --jq ]] && jq_expr="$arg"; previous="$arg"; done
    step_json="$(printf '%s\n' "${GH_FAILED_STEPS[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')"
    raw="$(jq -cn --argjson steps "$step_json" '{jobs:[{status:"completed",runner_id:null,conclusion:"failure",steps:($steps | map({name:.,conclusion:"failure"}))}]}')"
    body="$(jq -c "$jq_expr" <<<"$raw")" || return 1
    printf 'HTTP/2.0 200 OK\n\n%s\n' "$body"
  else eval "${gh_merge_stub/gh ()/gh_m ()}"; gh_m "$@"; fi
}
# GitHub keeps run ID 99 across reruns and increments attempt; the fixture does the same.
GH_RUN_ATTEMPT=1; GH_FAILED_STEPS=("Ensure CI runner has capacity before dependency install"); GH_RERUNS=()
units "{\"units\":[{\"id\":\"pr-14\",\"pr\":14,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"ci_rerun_sha\":\"$H1\",\"history\":[]}]}"
run_merge_lane || :
[[ "$(field pr-14 .stage)" == ready-to-merge && "$(field pr-14 .approved_sha)" == "$H1" && "$(field pr-14 .ci_infra_reruns)" == 1 ]] || fail 'runner disk failure dropped the approval or went to repair'
[[ "${GH_RERUNS[*]:-}" == *"rerun 99 --failed"* ]] || fail 'runner disk failure not rerun'
grep -q "RUNNER-INFRA-RED PR#14 head=$H1 steps: Ensure CI runner has capacity" "$A/alerts/gate.md" || fail 'runner disk failure not reported'
GH_RUN_ATTEMPT=2
units "{\"units\":[{\"id\":\"pr-14\",\"pr\":14,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"ci_rerun_sha\":\"$H1\",\"ci_infra_reruns\":3,\"history\":[]}]}"
run_merge_lane || :
[[ "$(field pr-14 .stage)" == supervisor-review && "$(field pr-14 .approved_sha)" == "$H1" ]] || fail 'persistent runner failure not escalated to the supervisor'
[[ "$(field pr-14 '.history[-1].decision.decision')" == 'Stop CI retries and escalate runner failure to supervisor' \
  && "$(field pr-14 '.history[-1].decision.evidence')" == "head $H1 after 3 reruns:"* ]] || fail 'persistent runner handoff omitted its decision evidence'
# A later attempt on the same run now carries a different failed step.
GH_RUN_ATTEMPT=3
GH_FAILED_STEPS=("Ensure CI runner has capacity before dependency install" "Run touched package gates in Dagger")
units "{\"units\":[{\"id\":\"pr-14\",\"pr\":14,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"ci_rerun_sha\":\"$H1\",\"history\":[]}]}"
run_merge_lane || :
[[ "$(field pr-14 .stage)" == repair-pending ]] || fail 'a code step failure was classified as runner environment'
# 停线：失败 job 日志已有测试断言失败，不等其余检查、不重跑，直接派修复并取消该分支剩余 run；只有环境类失败照旧等齐
gh() { case "$*" in
  "api repos/{owner}/{repo}/actions/jobs/555"|"api --allow-escape-sequences repos/{owner}/{repo}/actions/jobs/555/logs") if [[ "$*" == *"/logs" ]]; then printf ' FAIL  tests/a.test.ts > example > claim\nAssertionError: expected false to be true\n'; else printf '{"status":"completed","steps":[]}\n'; fi ;;
  "api repos/{owner}/{repo}/actions/jobs/556"|"api --allow-escape-sequences repos/{owner}/{repo}/actions/jobs/556/logs") if [[ "$*" == *"/logs" ]]; then printf 'ENOSPC: no space left on device\n'; else printf '{"status":"completed","steps":[]}\n'; fi ;;
  "api repos/{owner}/{repo}/actions/jobs/557"|"api --allow-escape-sequences repos/{owner}/{repo}/actions/jobs/557/logs") if [[ "$*" == *"/logs" ]]; then printf '320 : \xe2\x94\x86 [4m8s] | \x1b[41m\x1b[1m FAIL \x1b[22m\x1b[49m tests/a.test.ts\x1b[2m > \x1b[22mexample\nerror: column "wake_token" does not exist\n'; else printf '{"status":"completed","steps":[]}\n'; fi ;;
  "run list --branch"*) printf '%s\n' '[{"databaseId":801,"status":"queued","event":"pull_request"}]' ;;
  *) eval "${gh_merge_stub/gh ()/gh_m ()}"; gh_m "$@" ;;
esac; }
tr_root="$fixture/testred-root"; mkdir -p "$tr_root/engine/night"
printf '#!/usr/bin/env bash\necho "$2" >> "%s/cancelled"\necho "${ZF_CANCEL_REASON-unset}" >> "%s/reasons"\n' "$tr_root" "$tr_root" > "$tr_root/engine/night/main-ci-recovery.sh"
GH_CHECKS='[{"name":"Repo-path gate","bucket":"fail","link":"https://github.com/o/r/actions/runs/9/job/555"},{"name":"Example gate","bucket":"pending"}]'; GH_RERUNS=()
units "{\"units\":[{\"id\":\"pr-17\",\"pr\":17,\"stage\":\"ready-to-merge\",\"branch\":\"agent/issue-17\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
root_saved="$ROOT"; ROOT="$tr_root"; run_merge_lane || :; ROOT="$root_saved"
[[ "$(field pr-17 .stage)" == repair-pending && "$(field pr-17 '.approved_sha // "none"')" == none && -z "${GH_RERUNS[*]:-}" && "$(cat "$tr_root/cancelled" 2>/dev/null)" == 801 ]] || fail "test failure waited for other checks or a rerun ($(field pr-17 .stage), reruns=${GH_RERUNS[*]:-none})"
[[ "$(sort -u "$tr_root/reasons")" == "tests already red" ]] || fail "test-red cancel did not carry its reason ($(tr '\n' ',' < "$tr_root/reasons"))"
[[ "$(field pr-17 .repair_hint)" == *"Repo-path gate"* ]] || fail 'test-red repair hint lacks the failing check'
# Dagger 里 vitest 的 FAIL 行带 ANSI 颜色、没有 AssertionError（#3860：SQL 报错），也是测试红（L75）
GH_CHECKS='[{"name":"Touched packages PR gate","bucket":"fail","link":"https://github.com/o/r/actions/runs/9/job/557"}]'; GH_RERUNS=()
units "{\"units\":[{\"id\":\"pr-17\",\"pr\":17,\"stage\":\"ready-to-merge\",\"branch\":\"agent/issue-17\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
root_saved="$ROOT"; ROOT="$tr_root"; run_merge_lane || :; ROOT="$root_saved"
[[ "$(field pr-17 .stage)" == repair-pending && -z "${GH_RERUNS[*]:-}" ]] || fail "ANSI-coloured vitest failure not recognised as a test failure ($(field pr-17 .stage))"
GH_CHECKS='[{"name":"Repo-path gate","bucket":"fail","link":"https://github.com/o/r/actions/runs/9/job/556"},{"name":"Example gate","bucket":"pending"}]'
units "{\"units\":[{\"id\":\"pr-17\",\"pr\":17,\"stage\":\"ready-to-merge\",\"branch\":\"agent/issue-17\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
run_merge_lane || :
[[ "$(field pr-17 .stage)" == ready-to-merge && "$(field pr-17 .ci_test_checked)" == "$H1:Repo-path gate" ]] || fail 'environment failure without test failures did not keep waiting'
eval "$gh_merge_stub"
GH_CHECKS='[{"name":"suites","bucket":"pending"}]'
units "{\"units\":[{\"id\":\"pr-13\",\"pr\":13,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
run_merge_lane || :
[[ "$(field pr-13 .stage)" == ready-to-merge && "$(field pr-13 '.ci_rerun_sha // "none"')" == none && ${#GH_MERGES[@]} == 0 ]] || fail 'pending checks treated as red or merged'
unset GH_CHECKS; eval "$gh_merge_stub"; GH_RERUNS=()
fi

if [[ "$ci_merge_subcase" == all || "$ci_merge_subcase" == merge_candidates ]]; then
# ---------- 队头阻塞：窗口里 CI 已出结论的单元排在还在跑的、被挡的前面 ----------
gh_hol_saved="$(declare -f gh)"; gh_hol_table_saved="${GH_PR_TABLE:-}"
H31="${H2:0:36}0031"; H32="${H2:0:36}0032"; H33="${H2:0:36}0033" # checks are per head now, so each PR needs its own head
GH_PR_TABLE="$fixture/merge-window-prs.json"; jq -cn --arg h31 "$H31" --arg h32 "$H32" --arg h33 "$H33" '[{number:31,headRefOid:$h31,isDraft:false},{number:32,headRefOid:$h32,isDraft:false},{number:33,headRefOid:$h33,isDraft:false}]' > "$GH_PR_TABLE"
gh_commit_check_runs_invalidate "$H31"; gh_commit_check_runs_invalidate "$H32"; gh_commit_check_runs_invalidate "$H33"
gh() { if [[ "$1 $2" == "pr list" ]]; then
  jq -n --arg h31 "$H31" --arg h32 "$H32" --arg h33 "$H33" '[{number:31,headRefOid:$h31,isDraft:false},{number:32,headRefOid:$h32,isDraft:false},{number:33,headRefOid:$h33,isDraft:false}]'
  elif [[ "$1" == api && "$2" == "repos/{owner}/{repo}/commits/$H31/check-runs?per_page=100" ]]; then
    jq -c '.' <<<'{"total_count":1,"check_runs":[{"name":"gate","status":"in_progress","conclusion":null}]}'
  elif [[ "$1" == api && "$2" == "repos/{owner}/{repo}/commits/$H32/check-runs?per_page=100" ]]; then
    jq -c '.' <<<'{"total_count":1,"check_runs":[{"name":"gate","status":"completed","conclusion":"success"}]}'
  elif [[ "$1" == api && "$2" == "repos/{owner}/{repo}/commits/$H33/check-runs?per_page=100" ]]; then
    jq -c '.' <<<'{"total_count":1,"check_runs":[{"name":"gate","status":"completed","conclusion":"failure"}]}'
  else eval "${gh_hol_saved/gh ()/gh_h ()}"; gh_h "$@"; fi; }
units "{\"units\":[{\"id\":\"pr-31\",\"pr\":31,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"ready_since\":\"2026-10-20T01:00:00Z\"},{\"id\":\"pr-34\",\"pr\":34,\"stage\":\"ready-to-merge\",\"critical\":true,\"approved_sha\":\"$H1\",\"ready_since\":\"2026-10-20T00:00:00Z\"},{\"id\":\"pr-32\",\"pr\":32,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"ready_since\":\"2026-10-20T03:00:00Z\"},{\"id\":\"pr-33\",\"pr\":33,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"ready_since\":\"2026-10-20T02:00:00Z\"}]}"
[[ "$(merge_candidates 3 | jq -r .id | tr '\n' ' ')" == "pr-34 pr-32 pr-33 " ]] || fail "merge window still blocked at the head of the line ($(merge_candidates 3 | jq -r .id | tr '\n' ' '))"
# 候选带回批量列表里的 PR head，合并车道不再逐个 gh pr view；不在 open 列表里的（已合/已关）不带
[[ "$(merge_candidates 4 | jq -r '"\(.id)=\(.pr_open_head // "none")"' | sort | tr '\n' ' ')" == "pr-31=$H31 pr-32=$H32 pr-33=$H33 pr-34=none " ]] || fail "merge candidates lack the bulk-listed PR head ($(merge_candidates 4 | jq -c '{id,pr_open_head}' | tr '\n' ' '))"
# 同一优先级和 CI 状态内先检查尚未检查的单元；轮转不能越过 critical 类。
(
  GH_PR_TABLE="$fixture/merge-window-rotation-prs.json"; jq -cn --arg h "$H1" '[31,32,33] | map({number:., headRefOid:$h,isDraft:false})' > "$GH_PR_TABLE"
  gh() { if [[ "$1 $2" == "pr list" ]]; then
    jq -n --arg h "$H1" '[31,32,33] | map({number:., headRefOid:$h, isDraft:false})'
    elif [[ "$1" == api && "$2" == "repos/{owner}/{repo}/commits/$H1/check-runs?per_page=100" ]]; then
    jq -c '.' <<<'{"total_count":1,"check_runs":[{"name":"gate","status":"completed","conclusion":"success"}]}'
    else eval "${gh_hol_saved/gh ()/gh_h ()}"; gh_h "$@"; fi; }
  units '{"units":[
    {"id":"pr-31","pr":31,"stage":"ready-to-merge","merge_checked_epoch":100,"ready_since":"2026-10-20T01:00:00Z"},
    {"id":"pr-32","pr":32,"stage":"ready-to-merge","ready_since":"2026-10-20T02:00:00Z"},
    {"id":"pr-33","pr":33,"stage":"ready-to-merge","critical":true,"merge_checked_epoch":900,"ready_since":"2026-10-20T03:00:00Z"}]}'
  [[ "$(merge_candidates 3 | jq -r .id | tr '\n' ' ')" == "pr-33 pr-32 pr-31 " ]] || fail 'scan rotation ignored priority or kept a checked peer at the head'
  set_unit pr-32 '.merge_checked_epoch=200'
  [[ "$(merge_candidates 3 | jq -r .id | tr '\n' ' ')" == "pr-33 pr-31 pr-32 " ]] || fail 'same-class scan rotation did not advance after observing a candidate'
)
eval "$gh_hol_saved"; GH_PR_TABLE="$gh_hol_table_saved"
# 候选带回 PR 的 draft 状态；仍是同一次批量列表调用，不为 draft 多一次 gh（未在 open 列表里的单元为 null）
(
  GH_TICK_CACHE_DIR="$fixture/candidate-check-runs-cache"; mkdir -p "$GH_TICK_CACHE_DIR"; export GH_TICK_CACHE_DIR
  GH_PR_TABLE="$fixture/gh-prs-candidates.json"; echo '[]' > "$GH_PR_TABLE"; : > "$GH_PR_CALLS"; : > "$GH_PR_REST_CALLS"; : > "$GH_CHECK_RUNS_CALLS"
  gh_pr_open 31 "$H2" true MERGEABLE agent/issue-31
  gh_pr_open 32 "$H2" false MERGEABLE agent/issue-32 '[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"}]'
  units "{\"units\":[$(gated_unit pr-31 31 agent/issue-31 "$H1"),$(gated_unit pr-32 32 agent/issue-32 "$H1"),$(gated_unit pr-34 34 agent/issue-34 "$H1")]}"
  : > "$GH_PR_CALLS"; : > "$GH_CHECK_RUNS_CALLS"
  [[ "$(merge_candidates 3 | jq -r '"\(.id)=\(.pr_open_draft)"' | sort | tr '\n' ' ')" == "pr-31=true pr-32=false pr-34=null " ]] \
    || fail "merge candidates lack the bulk-listed draft state ($(merge_candidates 3 | jq -c '{id,pr_open_draft}' | tr '\n' ' '))"
  [[ "$(grep -c 'pulls?state=open&per_page=100' "$GH_PR_REST_CALLS")" == 1 && "$(grep -cx "check-runs $H2" "$GH_CHECK_RUNS_CALLS")" == 1 ]] \
    || fail "draft state or per-head checks cost an extra provider call (pr=$(tr '\n' '|' < "$GH_PR_REST_CALLS") checks=$(tr '\n' '|' < "$GH_CHECK_RUNS_CALLS"))"
  : > "$GH_PR_CALLS"; : > "$GH_PR_REST_CALLS"; : > "$GH_CHECK_RUNS_CALLS"; merge_candidates 3 > /dev/null
  [[ "$(grep -c 'pulls?state=open&per_page=100' "$GH_PR_REST_CALLS")" == 1 && ! -s "$GH_CHECK_RUNS_CALLS" ]] \
    || fail "second candidate read repeated a check-run provider call (pr=$(tr '\n' '|' < "$GH_PR_REST_CALLS") checks=$(tr '\n' '|' < "$GH_CHECK_RUNS_CALLS"))"
)

# 检查行按 head SHA 单取后：一次 merge_candidates 只有 1 次轻量列表 + 每个不同 head 一次 check-runs 读取；
# 红 / 未完成的行不合并（前面 red、pending、pass 各段已按结果断言），这里钉调用形状。
gh_commit_check_runs_invalidate "$H1"
(
  GH_PR_TABLE="$fixture/checks-ondemand.json"; echo '[]' > "$GH_PR_TABLE"; : > "$GH_PR_CALLS"; : > "$GH_PR_REST_CALLS"; : > "$GH_CHECK_RUNS_CALLS"
  gh_pr_open 21 "$H1" false MERGEABLE agent/issue-21 '[{"__typename":"CheckRun","name":"Required CI gates","status":"COMPLETED","conclusion":"SUCCESS"}]'
  gh_pr_open 22 "$H1" false MERGEABLE agent/issue-22
  units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-21",pr:21,branch:"agent/issue-21",lane:"pr",stage:"ready-to-merge",approved_sha:$sha,history:[]},{id:"pr-22",pr:22,branch:"agent/issue-22",lane:"pr",stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
  tick_prs_changed
  merge_candidates 3 > /dev/null
  [[ "$(grep -c 'pulls?state=open&per_page=100' "$GH_PR_REST_CALLS")" == 1 ]] || fail "expected one REST census, got $(tr '\n' '|' < "$GH_PR_REST_CALLS")"
  [[ "$(grep -cx "check-runs $H1" "$GH_CHECK_RUNS_CALLS")" == 1 ]] \
    || fail "expected one check-runs read for the shared head, got $(tr '\n' ' ' < "$GH_CHECK_RUNS_CALLS")"
)
fi

if [[ "$ci_merge_subcase" == all || "$ci_merge_subcase" == draft_slots ]]; then
# ---------- 门控 draft 单元（draft-ci 09-12）：批准且占到名额才 ready；名额外留在 draft；repair 派出退回 draft ----------
(
  gh_gs_saved="$(declare -f gh)"; GS="$fixture/gate-status.calls"; : > "$GS"
  pr_behind_main() { return 1; }
  GH_PR_TABLE="$fixture/gh-prs-gate.json"; echo '[]' > "$GH_PR_TABLE"; : > "$GH_PR_CALLS"
  gh_pr_open 51 "$H1" true MERGEABLE agent/issue-51
  gh_pr_open 52 "$H1" true MERGEABLE agent/issue-52
  gh_pr_open 53 "$H1" true MERGEABLE agent/issue-53
  gh_pr_open 54 "$H1" true MERGEABLE agent/issue-54
  jq -c 'map(.labels = [{name: "agent/ci-gated"}])' "$GH_PR_TABLE" > "$GH_PR_TABLE.tmp" && mv "$GH_PR_TABLE.tmp" "$GH_PR_TABLE"
  gh() { case "$*" in
    "api repos/{owner}/{repo}/commits/"*"/status"*) echo 0 ;;
    "api repos/{owner}/{repo}/statuses/"*) echo "$*" >> "$GS" ;;
    *) eval "${gh_gs_saved/gh ()/gh_g ()}"; gh_g "$@" ;;
  esac; }
  pr_behind_main() { return 1; } # Slot admission here does not exercise main-branch synchronization.
  CFG="$(jq '.precheck=false' <<<"$CFG_SAVED")"; TICK_UNFINISHED=""; ROOT="$wr"
  units "{\"units\":[$(gated_unit pr-51 51 agent/issue-51 "$H1" | jq -c '.ready_since=1'),$(gated_unit pr-52 52 agent/issue-52 "$H1" | jq -c '.ready_since=2'),$(gated_unit pr-53 53 agent/issue-53 "$H1" | jq -c '.ready_since=3'),$(jq -cn --arg sha "$H1" '{id:"pr-54",pr:54,branch:"agent/issue-54",stage:"review-pending",gated:true,reviewed_sha:$sha,history:[]}')]}"
  ci_wip_gate_test
  [[ "$(gh_pr_is_draft 51):$(gh_pr_is_draft 52):$(gh_pr_is_draft 53)" == "false:true:true" ]] || fail "slot gate did not ready exactly the top gated unit ($(gh_pr_is_draft 51):$(gh_pr_is_draft 52):$(gh_pr_is_draft 53))"
  [[ "$(gh_pr_is_draft 54)" == true && "$(field pr-54 .stage)" == review-pending ]] || fail 'an unapproved draft PR was readied'
  grep -q "agent/ci-approved" "$GS" && grep -q "agent/ci-waiting" "$GS" || fail 'slot gate did not write the head-bound approved and waiting statuses'
  [[ "$(field pr-52 .ci_wip_wait)" == "$H1" && "$(field pr-51 '[.history[] | select(.stage == "ci-ready")] | length')" == 1 ]] || fail 'ready or wait was not recorded on the unit rows'
  [[ "$(field pr-51 .ci_ready_sha)" == "$H1" && "$(field pr-51 .ci_ready_at)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || fail 'ready event time was not bound to the approved head'
  # 名额让出后下一个 ready
  set_unit pr-51 '.stage="merged"'
  ci_wip_gate_test
  [[ "$(gh_pr_is_draft 52)" == false ]] || fail 'freed slot did not ready the next gated unit'
  # 批准的 head 与 PR 现 head 不一致：不 ready
  jq -c 'map(if .number == 53 then .headRefOid = "'"$H2"'" else . end)' "$GH_PR_TABLE" > "$GH_PR_TABLE.tmp" && mv "$GH_PR_TABLE.tmp" "$GH_PR_TABLE"
  set_unit pr-52 '.stage="merged"'; ci_wip_gate_test
  [[ "$(gh_pr_is_draft 53)" == true ]] || fail 'a head that is not the approved one was readied'
  # repair 派出：门控 PR 退回 draft；非 agent/issue- 分支不走 draft 生命周期
  gh_pr_ready 52
  units "{\"units\":[{\"id\":\"pr-52\",\"pr\":52,\"branch\":\"agent/issue-52\",\"stage\":\"repair-pending\",\"history\":[]}]}"
  repair_demote pr-52 52 agent/issue-52
  [[ "$(gh_pr_is_draft 52)" == true && "$(field pr-52 .gated)" == true ]] || fail 'repair dispatch did not return the gated PR to draft'
  : > "$GH_PR_CALLS"; repair_demote pr-52 52 hand/x
  ! grep -q "pr ready" "$GH_PR_CALLS" || fail 'a hand branch was moved through the draft lifecycle'
)
fi

if [[ "$ci_merge_subcase" == all || "$ci_merge_subcase" == deferred_ci ]]; then
# ---------- CI 只跑会合并的 head：评审中的普通单元，没开跑的 PR run 取消；获批后起跑不占首红重跑额度 ----------
dr="$fixture/defer-root"; mkdir -p "$dr/engine/night"
printf '#!/usr/bin/env bash\necho "$2" >> "%s/cancelled"\necho "${ZF_CANCEL_REASON-unset}" >> "%s/reasons"\n' "$dr" "$dr" > "$dr/engine/night/main-ci-recovery.sh"
gh_def_saved="$(declare -f gh)"
gh() { case "$*" in
  "api repos/{owner}/{repo}/actions/runs?status=queued&per_page=100"*) for r in 61:rv 63:hp 64:unrelated; do printf '{"databaseId":%s,"status":"queued","event":"pull_request","headBranch":"%s","headSha":"%s"}\n' "${r%%:*}" "${r#*:}" "$H2"; done ;;
  "api repos/{owner}/{repo}/actions/runs?status=in_progress&per_page=100"*) printf '{"databaseId":62,"status":"in_progress","event":"pull_request","headBranch":"rv","headSha":"%s"}\n' "$H2" ;;
  "api repos/{owner}/{repo}/actions/runs?status=pending&per_page=100"*|"api repos/{owner}/{repo}/actions/runs?status=waiting&per_page=100"*) : ;;
  "api repos/{owner}/{repo}/actions/runs/62/jobs"*) echo '[{"status":"in_progress"},{"status":"queued"}]' ;;
  "run list --commit"*) printf '%s\n' "[{\"databaseId\":61,\"status\":\"queued\",\"event\":\"pull_request\",\"headBranch\":\"rv\",\"headSha\":\"$H2\",\"conclusion\":\"cancelled\"}]" ;;
  "run rerun"*) GH_RERUNS+=("$*") ;;
  *) eval "${gh_def_saved/gh ()/gh_d ()}"; gh_d "$@" ;;
esac; }
GH_RUNS="$(jq -cn --arg sha "$H2" '[
  {databaseId:61,status:"queued",event:"pull_request",headBranch:"rv",headSha:$sha},
  {databaseId:62,status:"in_progress",event:"pull_request",headBranch:"rv",headSha:$sha},
  {databaseId:63,status:"queued",event:"pull_request",headBranch:"hp",headSha:$sha},
  {databaseId:64,status:"queued",event:"pull_request",headBranch:"unrelated",headSha:$sha}
]')"
units "{\"units\":[{\"id\":\"pr-41\",\"pr\":41,\"stage\":\"rereview-pending\",\"branch\":\"rv\",\"history\":[]},{\"id\":\"pr-42\",\"pr\":42,\"stage\":\"review\",\"hotpatch\":true,\"branch\":\"hp\",\"history\":[]}]}"
TICK_UNFINISHED=""; ( ROOT="$dr"; ci_defer_ci_test ) || fail 'ci_defer_ci_test errored'
[[ "$(cat "$dr/cancelled" 2>/dev/null)" == 61 && "$(field pr-41 .ci_deferred_sha)" == "$H2" ]] || fail "CI on a head in review was not deferred, or a running/hot-patch run was cancelled ($(tr '\n' ' ' < "$dr/cancelled" 2>/dev/null))"
[[ "$(sort -u "$dr/reasons")" == "ci deferred" ]] || fail "deferral cancel did not carry its reason ($(tr '\n' ',' < "$dr/reasons"))"
GH_RERUNS=()
units "{\"units\":[{\"id\":\"pr-41\",\"pr\":41,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H2\",\"ci_deferred_sha\":\"$H2\",\"history\":[]}]}"
ci_red pr-41 41 "$H2" "CI"
[[ "${GH_RERUNS[*]:-}" == "run rerun 61 --failed" && "$(field pr-41 '.ci_deferred_sha // "none"')" == none && "$(field pr-41 '.ci_rerun_sha // "none"')" == none ]] || fail "approved deferred head did not start CI without using the rerun budget (${GH_RERUNS[*]:-none})"
eval "$gh_def_saved"; GH_RERUNS=()

# The generated reviewer prompt points to the formal contract, which owns all verdict and finding policy.
[[ "$(review_prompt 41 title "$H1" review-41.md pr "$feature_repo")" == *".agents/skills/code-review/SKILL.md"* ]] \
  || fail 'review prompt does not point at the canonical review contract'
review_risk_fixture="$fixture/review-risk"
command git init -q -b main "$review_risk_fixture"
command git -C "$review_risk_fixture" config user.email t@example.invalid
command git -C "$review_risk_fixture" config user.name t
command git -C "$review_risk_fixture" commit -q --allow-empty -m base
review_risk_base="$(command git -C "$review_risk_fixture" rev-parse HEAD)"
mkdir -p "$review_risk_fixture/engine" "$review_risk_fixture/src/db/schema"
printf 'risk\n' > "$review_risk_fixture/engine/review-gate.sh"
printf 'token\n' > "$review_risk_fixture/src/db/schema/token.ts"
command git -C "$review_risk_fixture" add -A
command git -C "$review_risk_fixture" commit -q -m risk-change
command git -C "$review_risk_fixture" update-ref refs/remotes/origin/main "$review_risk_base"
review_risk_rule="$(risk_class_safety_rule "$review_risk_fixture")"
[[ "$review_risk_rule" == *"control-surface: engine/review-gate.sh"* \
  && "$review_risk_rule" == *"durable-write: src/db/schema/token.ts"* ]] \
  || fail "risk-class prompt omitted a path from the existing classifier: $review_risk_rule"
fi

if [[ "$ci_merge_subcase" == all || "$ci_merge_subcase" == pipeline_merge ]]; then
# ---------- 流水线 PR 与产品 PR 同一条绿合并车道：只看自己 head 的必需检查，合完直接 merged ----------
ROOT="$MAC_AUTOPILOT_ROOT"
mkdir -p "$ROOT/engine"
cat > "$ROOT/engine/rule-lane.sh" <<'SH'
#!/usr/bin/env bash
printf 'rule-lane: decision=pass actor=%s touched=0\n' "${ZF_AGENT_NAME:-unit}"
SH
MAIN_HEAD="$M3"; GH_HEAD="$H1"
gate_eval_sha() { printf '%s\n' "$M1"; }
git() {
  if [[ " $* " == *" ls-remote "* ]]; then printf '%s\trefs/heads/main\n' "$MAIN_HEAD"
  elif [[ "${1:-}" == -C && "${3:-}" == fetch && ( "${!#}" == refs/pull/*/head || "${!#}" == +refs/pull/*/head:refs/autopi/merge-candidates/* ) ]]; then return 0
  elif [[ "${1:-}" == -C && "${3:-}" == rev-parse && ( "${5:-}" == FETCH_HEAD* || "${5:-}" == refs/autopi/merge-candidates/* ) ]]; then echo "$GH_HEAD"
  else command git "$@"; fi
}
GH_CHECKS='[{"name":"suites","bucket":"pass"},{"name":"lint","bucket":"pass"}]'; GH_RUNS='[]'
GH_MERGES=(); GH_MERGE_SHA="$M2"; : > "$GH_MERGES_FILE"
units "{\"units\":[{\"id\":\"pr-15\",\"pr\":15,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
run_merge_lane || :
[[ "$(cat "$GH_MERGES_FILE")" == *"pr merge 15"* && "$(field pr-15 .stage)" == merged && "$(field pr-15 .merge_sha)" == "$M2" ]] || fail "product PR did not merge on its own green checks (calls=$(cat "$GH_MERGES_FILE"); stage=$(field pr-15 .stage); sha=$(field pr-15 '.merge_sha // "none"'); log=$(tail -n 12 "$LOG"))"
GH_MERGES=(); GH_CHECKS='[{"name":"Pipeline suites","bucket":"pass"}]'; : > "$GH_MERGES_FILE"
GH_RUNS="[{\"headSha\":\"$M1\",\"conclusion\":null,\"status\":\"in_progress\",\"createdAt\":\"t\",\"databaseId\":8,\"attempt\":1}]"
units "{\"units\":[{\"id\":\"pr-16\",\"pr\":16,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
run_merge_lane || :
[[ "$(cat "$GH_MERGES_FILE")" == *"pr merge 16"*"--match-head-commit $H1"* && "$(field pr-16 .stage)" == merged ]] || fail 'pipeline PR did not merge on its own green checks, pinned to the approved head'
unset GH_CHECKS
# A completed main verdict that is not green still stops pipeline PRs, and a missing verdict must not
# starve a later product PR behind a full bounded scan of held pipeline candidates.
(
  CFG="$(jq '.batch_max=1' <<<"$CFG")"
  GH_RUNS='[]'
  GH_MERGES=(); GH_MERGE_SHA="$M2"; NOW_EPOCH=200000
  # checks are per head now: each PR gets its own head, and pr view reports that head per PR
  H71="${H2:0:36}0071"; H72="${H2:0:36}0072"; H73="${H2:0:36}0073"; H74="${H2:0:36}0074"
  GH_PR_TABLE="$fixture/held-pipeline.json"; echo '[]' > "$GH_PR_TABLE"
  gh_pr_open 71 "$H71" false MERGEABLE agent/issue-71 '[{"__typename":"CheckRun","name":"Pipeline suites","status":"COMPLETED","conclusion":"SUCCESS"}]'
  gh_pr_open 72 "$H72" false MERGEABLE agent/issue-72 '[{"__typename":"CheckRun","name":"Pipeline suites","status":"COMPLETED","conclusion":"SUCCESS"}]'
  gh_pr_open 73 "$H73" false MERGEABLE agent/issue-73 '[{"__typename":"CheckRun","name":"Pipeline suites","status":"COMPLETED","conclusion":"SUCCESS"}]'
  gh_pr_open 74 "$H74" false MERGEABLE agent/issue-74 '[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]'
  units "{\"units\":[
    {\"id\":\"pr-71\",\"pr\":71,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H71\",\"ready_since\":1,\"history\":[]},
    {\"id\":\"pr-72\",\"pr\":72,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H72\",\"ready_since\":2,\"history\":[]},
    {\"id\":\"pr-73\",\"pr\":73,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H73\",\"ready_since\":3,\"history\":[]},
    {\"id\":\"pr-74\",\"pr\":74,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H74\",\"ready_since\":4,\"history\":[]}] }"
  # the rule-diff check compares each candidate's fetched ref with the census head: answer it per PR, not with the shared GH_HEAD
  git_held_prev="$(declare -f git)"
  git() {
    if [[ "${1:-}" == -C && "${3:-}" == rev-parse && "${5:-}" == refs/autopi/merge-candidates/* ]]; then
      local pr_n="${5##*/}"; jq -r --argjson n "${pr_n%%^*}" '.[] | select(.number == $n) | .headRefOid' "$GH_PR_TABLE"
    else eval "${git_held_prev/git ()/git_held_prev ()}"; git_held_prev "$@"; fi
  }
  gh() {
    if [[ "$1 $2 ${5:-}" == 'pr view headRefOid' ]]; then # ${5:-}: gh api <url> --jq <expr> has only four args, set -u
      case "$3" in 71) echo "$H71" ;; 72) echo "$H72" ;; 73) echo "$H73" ;; 74) echo "$H74" ;; esac
    else eval "${gh_merge_stub/gh ()/gh_fair ()}"; gh_fair "$@"; fi
  }
  run_merge_lane || :
  [[ ${#GH_MERGES[@]} == 0 ]] || fail 'bounded pipeline scan merged a held candidate'
  grep -qF 'merge skipped PR#73 (touches pipeline paths; pipeline merges held)' "$LOG" || fail 'held pipeline candidates were not actually held (the check rows were not read)'
  NOW_EPOCH=$((NOW_EPOCH + 120))
  run_merge_lane || :
  [[ ${#GH_MERGES[@]} == 1 && "${GH_MERGES[0]}" == *'pr merge 74'* && "$(field pr-74 .stage)" == merged ]] || fail 'held pipeline candidates starved a later green product PR'
  [[ "$(jq '.units | length' "$UNITS")" == 4 ]] || fail 'fair lane scanning dropped a unit'
)
fi

if [[ "$ci_merge_subcase" == all || "$ci_merge_subcase" == conflict_recovery ]]; then
GH_CHECKS='[{"name":"ci","bucket":"pass"}]'
GH_RUNS="[{\"headSha\":\"$M1\",\"conclusion\":null,\"status\":\"in_progress\",\"createdAt\":\"t\",\"databaseId\":8,\"attempt\":1}]"
gate_eval_sha() { printf '%s\n' "$M1"; }
ROOT="$MAC_AUTOPILOT_ROOT"; mkdir -p "$ROOT/engine"
cat > "$ROOT/engine/rule-lane.sh" <<'SH'
#!/usr/bin/env bash
printf 'rule-lane: decision=pass actor=%s touched=0\n' "${ZF_AGENT_NAME:-unit}"
SH
MAIN_HEAD="$M3"; GH_HEAD="$H1"
git() {
  if [[ " $* " == *" ls-remote "* ]]; then printf '%s\trefs/heads/main\n' "$MAIN_HEAD"
  elif [[ "${1:-}" == -C && "${3:-}" == fetch && ( "${!#}" == refs/pull/*/head || "${!#}" == +refs/pull/*/head:refs/autopi/merge-candidates/* ) ]]; then return 0
  elif [[ "${1:-}" == -C && "${3:-}" == rev-parse && ( "${5:-}" == FETCH_HEAD* || "${5:-}" == refs/autopi/merge-candidates/* ) ]]; then echo "$GH_HEAD"
  else command git "$@"; fi
}
# 合并失败后 mergeable 先 UNKNOWN 再 CONFLICTING：要送修复，不能当成 squash 失败每拍空试
: > "$fixture/mergeable.calls"
pr_view_merge_saved="$(declare -f pr_view)"
pr_view() {
  if [[ "$2" == mergeable ]]; then
    echo x >> "$fixture/mergeable.calls"
    (( $(wc -l < "$fixture/mergeable.calls") > 1 )) && echo CONFLICTING || echo UNKNOWN
  else
    eval "$pr_view_merge_saved"; pr_view "$@"
  fi
}
gh() {
  if [[ "$1 $2" == "pr merge" ]]; then return 1; fi
  eval "${gh_merge_stub/gh ()/gh_m ()}"; gh_m "$@"
}
units "{\"units\":[{\"id\":\"pr-17\",\"pr\":17,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
run_merge_lane || :
[[ "$(field pr-17 .stage)" == repair-pending ]] || fail 'conflict reported as UNKNOWN right after a failed merge was not sent to repair'
[[ "$(field pr-17 '.history[-1] | "\(.stage) \(.result)"'):$(field pr-17 '.approved_sha // "none"')" == "merge-conflict PR#17 conflicts with main:none" && "$(field pr-17 .repair_hint)" == *"Rebase this PR branch onto origin/main"* ]] \
  || fail "conflict found after a failed merge lost its history entry or repair hint ($(field pr-17 '.history[-1] | "\(.stage) \(.result)"'))"
grep -qF 'merge skipped PR#17 (conflicts with main) -> repair-pending' "$LOG" || fail 'conflict found after a failed merge lost its log line'
eval "$gh_merge_stub"; eval "$pr_view_merge_saved"
# checks 永远 pending 是因为冲突（GitHub 不跑 CI）：不等合并失败，直接送修复（热修回迁 pr-3588）；热修/critical 排在合并车道最前
gh() { if [[ "$1 $2 ${5:-}" == "pr view mergeable" ]]; then echo CONFLICTING; return 0; fi; eval "${gh_merge_stub/gh ()/gh_m ()}"; gh_m "$@"; }
GH_CHECKS='[{"name":"CI","bucket":"pending"}]'
GH_MERGEABLE_STATE=CONFLICTING
GH_PR_TABLE="$fixture/pr-18-pending.json"; echo '[]' > "$GH_PR_TABLE"
pending_pr18_checks="$(jq -cn '[{__typename:"CheckRun",name:"CI",status:"IN_PROGRESS",conclusion:null}]')"
gh_pr_open 18 "$H1" false CONFLICTING agent/issue-18 "$pending_pr18_checks"
units "{\"units\":[{\"id\":\"pr-18\",\"pr\":18,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
run_merge_lane || :
[[ "$(field pr-18 .stage)" == repair-pending && "$(field pr-18 .repair_hint)" == *"Rebase this PR branch onto origin/main"* ]] || fail "conflicting PR with pending checks waited instead of going to repair ($(field pr-18 .stage))"
[[ "$(field pr-18 '.history[-1] | "\(.stage) \(.result)"'):$(field pr-18 '.approved_sha // "none"')" == "merge-conflict PR#18 conflicts with main; CI cannot start:none" && "$(field pr-18 .repair_hint)" == *"Rebase this PR branch onto origin/main"* ]] \
  || fail "conflict found while checks were pending lost its history entry or repair hint ($(field pr-18 '.history[-1] | "\(.stage) \(.result)"'))"
grep -qF 'merge skipped PR#18 (conflicts with main; CI cannot start) -> repair-pending' "$LOG" || fail 'conflict found while checks were pending lost its log line'
unset GH_CHECKS GH_MERGEABLE_STATE; eval "$gh_merge_stub"
unset GH_CHECKS GH_PR_TABLE; eval "$gh_merge_stub"
# 冲突送修复前再问一次 GitHub：已无冲突就 update-branch 一次（带 expected_head_sha，按 unit/head 记账），批准保留；
# 仍冲突、锁文件/迁移 PR、更新失败都照旧派修复。
GH_HEAD_SAVED="${GH_HEAD:-}"; GH_HEAD="$H1"
gh() {
  case "$1 $2 ${5:-}" in
    "pr view mergeable") echo CONFLICTING; return 0 ;;
    "pr view mergeable,headRefOid") echo "${GH_FRESH:-MERGEABLE $H1}"; return 0 ;;
    "pr view files") printf '%s\n' "${GH_PR_FILES:-packages/x/a.ts}"; return 0 ;;
  esac
  if [[ "$1 $2" == "api --paginate" && "$*" == *"/pulls/19/files?per_page=100"* ]]; then
    printf '%s\n' "${GH_PR_FILES:-packages/x/a.ts}" | jqf -Rsc 'split("\n") | map(select(length > 0) | {filename:.})'
    return 0
  fi
  # the per-head check-runs read is not a conflict-update call: it goes to the base stub
  if [[ "$*" == *"pulls?state=open&per_page=100"* ]]; then eval "${gh_merge_stub/gh ()/gh_m ()}"; gh_m "$@"; return $?; fi
  if [[ "$1" == api && "$2" != */check-runs* ]]; then GH_API_CALLS+=("$*"); return "${GH_API_FAIL:-0}"; fi
  eval "${gh_merge_stub/gh ()/gh_m ()}"; gh_m "$@"
}
GH_CHECKS='[{"name":"CI","bucket":"pending"}]'
GH_MERGEABLE_STATE=CONFLICTING
GH_PR_TABLE="$fixture/pr-19-conflict.json"; echo '[]' > "$GH_PR_TABLE"
pending_pr19_checks="$(jq -cn '[{__typename:"CheckRun",name:"CI",status:"IN_PROGRESS",conclusion:null}]')"
gh_pr_open 19 "$H1" false CONFLICTING agent/issue-19 "$pending_pr19_checks"
real_pr_branch_writer_gate="$(declare -f pr_branch_writer_gate)"; pr_branch_writer_gate() { return 0; }; for cc_case in cleared still-conflicted lockfile update-fails; do
  GH_API_CALLS=(); GH_FRESH=""; GH_PR_FILES=""; GH_API_FAIL=0
  case "$cc_case" in
    still-conflicted) GH_FRESH="CONFLICTING $H1" ;;
    lockfile) GH_PR_FILES=$'packages/x/a.ts\npnpm-lock.yaml' ;;
    update-fails) GH_API_FAIL=1 ;;
  esac
  rm -rf -- "$AGENT_HOME/state/gh-key-cache"
  units "{\"units\":[{\"id\":\"pr-19\",\"pr\":19,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
  run_merge_lane || :
  if [[ "$cc_case" == cleared ]]; then
    [[ ${#GH_API_CALLS[@]} == 1 && "${GH_API_CALLS[0]}" == *"pulls/19/update-branch"*"expected_head_sha=$H1"* ]] || fail "a cleared conflict did not update the branch exactly once with the expected head (${GH_API_CALLS[*]:-none})"
    [[ "$(field pr-19 .stage)" == ready-to-merge && "$(field pr-19 .approved_sha)" == "$H1" ]] || fail 'a cleared conflict dropped the approval or the stage'
    # 同一 head 上冲突仍在（mergeability 过期）：已记账的那一次不重复，改派修复。
    run_merge_lane || :
    [[ ${#GH_API_CALLS[@]} == 1 && "$(field pr-19 .stage)" == repair-pending ]] || fail 'a second update-branch was attempted on the same head'
  else
    [[ "$(field pr-19 .stage)" == repair-pending && "$(field pr-19 .repair_hint)" == *"Rebase this PR branch onto origin/main"* ]] || fail "$cc_case did not go to the existing repair"
    [[ "$cc_case" == update-fails && ${#GH_API_CALLS[@]} == 1 || "$cc_case" != update-fails && ${#GH_API_CALLS[@]} == 0 ]] || fail "$cc_case made the wrong number of update-branch calls (${#GH_API_CALLS[@]})"
  fi
done; eval "$real_pr_branch_writer_gate"
GH_HEAD="$GH_HEAD_SAVED"; unset GH_CHECKS GH_MERGEABLE_STATE GH_FRESH GH_PR_FILES GH_API_FAIL; eval "$gh_merge_stub"
GH_HEAD="$GH_HEAD_SAVED"; unset GH_CHECKS GH_PR_TABLE GH_FRESH GH_PR_FILES GH_API_FAIL; eval "$gh_merge_stub"
fi

if [[ "$ci_merge_subcase" == all || "$ci_merge_subcase" == lane_delivery ]]; then
if ! declare -F git >/dev/null; then git() { command git "$@"; }; fi
GH_FILES_RESPONSE='[{"filename":"engine/lib.sh"},{"filename":"docs/x.md"}]'
gh_base_stub="$(declare -f gh)"
tick_pr_head_saved="$(declare -f tick_pr_head)"
tick_pr_head() { printf '%s\n' "$H1"; }
gh() { if [[ "$1 $2" == "api --paginate" ]]; then printf '%s\n' "$GH_FILES_RESPONSE"; else eval "${gh_base_stub/gh ()/gh_base ()}"; gh_base "$@"; fi; }
[[ "$(classify_lane 80)" == pr ]] || fail 'non-product PR did not use the PR lane'
GH_FILES_RESPONSE='[{"filename":"engine/lib.sh"},{"filename":"engine/new-name.ts","previous_filename":"packages/example/src/a.ts"}]'
[[ "$(classify_lane 81)" == pr ]] || fail 'renamed product path was classified as direct-main'
GH_FILES_RESPONSE='[{"filename":"packages/example/src/a.ts"},{"filename":"engine/lib.sh"}]'
[[ "$(classify_lane 81)" == pr ]] || fail 'product PR classified as direct-main'
GH_FILES_RESPONSE='not-json'
if classify_lane 82 >/dev/null 2>&1; then fail 'unreadable PR files were accepted during classification'; fi
GH_FILES_RESPONSE='[]'
[[ "$(classify_lane 83)" == pr ]] || fail 'an empty readable PR file list did not use the PR lane'
# 策略变了，之前记成 pr 的单元重分一次；同一策略下不重复查 GitHub
GH_FILES_RESPONSE='[{"filename":"engine/lib.sh"}]'
units '{"units":[{"id":"pr-84","pr":84,"stage":"ready-to-merge","lane":"pr","lane_policy":"old-policy","history":[]}]}'
[[ "$(ensure_lane pr-84 84)" == pr && "$(field pr-84 .lane)" == pr ]] || fail "stale lane policy was not migrated to PR ($(field pr-84 .lane))"
units '{"units":[{"id":"pr-85","pr":85,"stage":"ready-to-merge","lane":"pr","history":[]}]}'
ensure_lane pr-85 85 >/dev/null; p85="$(field pr-85 .lane_policy)"
GH_FILES_RESPONSE='[{"filename":"packages/example/src/a.ts"}]'
[[ "$(ensure_lane pr-85 85)" == pr && "$(field pr-85 .lane_policy)" == "$p85" ]] || fail 'same policy did not remain on the PR lane'
eval "$tick_pr_head_saved"
eval "$gh_base_stub"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
units '{"units":[{"id":"legacy-pr-ready","pr":82,"stage":"ready-to-merge","lane":"direct-main","approved_sha":"1111111111111111111111111111111111111111","history":[]},{"id":"legacy-pr-landing","pr":83,"stage":"landing","lane":"direct-main","approved_sha":"2222222222222222222222222222222222222222","history":[]},{"id":"legacy-no-pr","issue":7,"stage":"repair-pending","lane":"direct-main","branch":"agent/auto-issue-7","approved_sha":"3333333333333333333333333333333333333333","reviewed_sha":"4444444444444444444444444444444444444444","history":[]}]}'
migrate_legacy_delivery_lanes || fail 'legacy lane migration failed'
[[ "$(field legacy-pr-ready .lane):$(field legacy-pr-ready .stage):$(field legacy-pr-ready .approved_sha)" == pr:ready-to-merge:1111111111111111111111111111111111111111 ]] || fail 'legacy PR did not keep its approval on the PR merge lane'
[[ "$(field legacy-pr-landing .lane):$(field legacy-pr-landing .stage):$(field legacy-pr-landing .approved_sha)" == pr:ready-to-merge:2222222222222222222222222222222222222222 ]] || fail 'orphaned legacy land did not return to the PR merge lane'
[[ "$(field legacy-no-pr .lane):$(field legacy-no-pr .stage):$(field legacy-no-pr '.approved_sha // "none"'):$(field legacy-no-pr '.reviewed_sha // "none"')" == pr:implement-pending:none:none ]] || fail 'PR-less legacy review did not restart implementation for a PR'
# Row 898: supersede 的 gh run list 在台账锁外跑；supersede 台账写在锁内；
# 窗口里有 refill 派出 worker，候选重算后该单元不再被 supersede，并记一行。
R898_MAIN=1111111111111111111111111111111111111111
R898_BASE=2222222222222222222222222222222222222222
release_scheduler_lock
acquire_scheduler_lock || fail 'row-898 supersede probe could not take the scheduler lock'
# gh_run_list_cached runs inside a $( ) capture in main_suites_load, so its lock-state counter
# must live in a file: a shell variable bumped inside the command substitution dies with the subshell.
r898s_counts="$fixture/r898-supersede-counts"
r898s_lock_pid="$BASHPID"; r898s_write_free=0
eval "gh_run_list_cached_s898() $(declare -f gh_run_list_cached | sed '1d')" # the engine's loader, restored below
eval "git_r898() $(declare -f git | sed '1d')"
git() {
  if [[ "${1:-}" == -C && "${3:-}" == merge-base && "${4:-}" == --is-ancestor ]]; then
    [[ "${5:-}" == "$R898_BASE" && "${6:-}" == "$R898_MAIN" ]] && return 0
    [[ "${5:-}" == "$R898_MAIN" && "${6:-}" == "$R898_MAIN" ]] && return 0
    return 1
  fi
  git_r898 "$@"
}
eval "set_unit_s898() $(declare -f set_unit | sed '1d')"
set_unit() {
  [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$r898s_lock_pid" ]] || r898s_write_free=$((r898s_write_free + 1))
  set_unit_s898 "$@"
}
gh_run_list_cached() {
  if [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$r898s_lock_pid" ]]; then echo held >>"$r898s_counts"; else echo free >>"$r898s_counts"; fi
  printf '[{"headSha":"%s","conclusion":"success","status":"completed","createdAt":"t","databaseId":9}]' "$R898_MAIN"
}
units "{\"units\":[{\"id\":\"mr-1\",\"main_red\":true,\"ci_sha\":\"$R898_BASE\",\"stage\":\"implement-pending\",\"history\":[]}]}"
MAIN_HEAD="$R898_MAIN"; MAIN_SUITES_RUNS_LOADED=false; MAIN_SUITES_RUNS=""
: > "$A/scheduler.log"; : >"$r898s_counts"; supersede_resolved_main_red_units || :
r898s_free="$(grep -c '^free$' "$r898s_counts" || true)"; r898s_held="$(grep -c '^held$' "$r898s_counts" || true)"
[[ "$r898s_free" -ge 1 && "$r898s_held" == 0 ]] || fail "supersede's run list ran under the ledger lock (free=$r898s_free held=$r898s_held)"
[[ "$r898s_write_free" == 0 ]] || fail "$r898s_write_free supersede writes ran with the lock released"
[[ "$(field mr-1 .stage)" == closed ]] || fail "probe run did not supersede the pending main-red unit ($(field mr-1 .stage))"
grep -q "main-red unit mr-1 superseded by green Pipeline suites at $R898_MAIN" "$A/scheduler.log" || fail 'the supersede line is missing'
# 窗口里 refill 派出了 worker：候选重算掉该单元，不写 superseded，并记一行
: > "$A/scheduler.log"
units "{\"units\":[{\"id\":\"mr-1\",\"main_red\":true,\"ci_sha\":\"$R898_BASE\",\"stage\":\"implement-pending\",\"history\":[]}]}"
MAIN_SUITES_RUNS_LOADED=false; MAIN_SUITES_RUNS=""
gh_run_list_cached() {
  if [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$r898s_lock_pid" ]]; then echo held >>"$r898s_counts"; else echo free >>"$r898s_counts"; fi
  # a refill dispatched the worker while the ledger lock was released (the window is this very call)
  jq '{workers:[{pid:991,unit:"mr-1",type:"implement",log:"w.log",report:"r.md"}]}' > "$WORKERS"
  printf '[{"headSha":"%s","conclusion":"success","status":"completed","createdAt":"t","databaseId":9}]' "$R898_MAIN"
}
supersede_resolved_main_red_units || :
[[ "$(field mr-1 .stage)" == implement-pending ]] || fail "a unit with a live worker was superseded: $(field mr-1 .stage)"
jq -e --arg id mr-1 'any(.units[]; .id==$id and ((.history // []) | any(.stage == "superseded")) | not)' "$UNITS" >/dev/null || fail 'a stale supersede decision was written'
grep -q 'supersede re-read candidates after the ledger lock was released' "$A/scheduler.log" || fail 'the candidate re-read did not log its one line'
unset -f gh_run_list_cached
eval "gh_run_list_cached() $(declare -f gh_run_list_cached_s898 | sed '1d')"; unset -f gh_run_list_cached_s898
MAIN_SUITES_RUNS_LOADED=false; MAIN_SUITES_RUNS="" # later cases load runs afresh, as they did before the probe
unset -f git
eval "git() $(declare -f git_r898 | sed '1d')"; unset -f git_r898
unset -f set_unit
eval "set_unit() $(declare -f set_unit_s898 | sed '1d')"; unset -f set_unit_s898
release_scheduler_lock
LANDS=(); GH_HEAD="$H1"
units "{\"units\":[{\"id\":\"pr-84\",\"pr\":84,\"stage\":\"ready-to-merge\",\"lane\":\"direct-main\",\"approved_sha\":\"$H1\",\"reviewed_pr_head\":\"$H2\",\"history\":[]}]}"
migrate_legacy_delivery_lanes || :
[[ ${#LANDS[@]} == 0 && "$(field pr-84 .stage)" == ready-to-merge && "$(field pr-84 .lane)" == pr && "$(field pr-84 '.approved_sha // "none"')" == none && "$(field pr-84 '.reviewed_pr_head // "none"')" == none ]] \
  || fail 'legacy fast-land approval did not return to the PR lane'
GH_RUNS="[{\"headSha\":\"$M1\",\"conclusion\":\"success\",\"status\":\"completed\",\"createdAt\":\"t\",\"databaseId\":7}]"
MAIN_HEAD="$M1"; gate_eval_sha() { printf '%s' "$M1"; }
git() {
  if [[ " $* " == *" ls-remote "* ]]; then printf '%s\trefs/heads/main\n' "$MAIN_HEAD"
  elif [[ "${1:-}" == -C && "${3:-}" == fetch && ( "${!#}" == refs/pull/*/head || "${!#}" == +refs/pull/*/head:refs/autopi/merge-candidates/* ) ]]; then return 0
  elif [[ "${1:-}" == -C && "${3:-}" == rev-parse && ( "${5:-}" == FETCH_HEAD* || "${5:-}" == refs/autopi/merge-candidates/* ) ]]; then echo "$GH_HEAD"
  else command git "$@"; fi
}
run_merge_lane || :
[[ ${#GH_MERGES[@]} == 0 ]] || fail 'merge lane accepted a legacy PR with a stale review head'
unset -f git
units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-82",pr:82,stage:"landing",self_check_status:"pass",self_check_sha:$sha,verification:{exit_code:0,sha:$sha},history:[]}]}')"
printf 'LANDED %s\n' "$M2" > "$sup/land-82.md"
jq -n --arg sha "$H1" '{workers:[{pid:8282,unit:"pr-82",type:"land",log:"land-82.worker.log",report:"land-82.md",sha:$sha}]}' > "$WORKERS"
alive() { return 1; }
harvest_workers || :
[[ "$(field pr-82 .stage)" == landed && "$(field pr-82 .land_sha)" == "$M2" && "$(field pr-82 .verified_by)" == evidence && "$(field pr-82 '.history[-1].result')" == *'verified_by=evidence'* ]] || fail 'LANDED report did not retain its same-head evidence stamp'
units '{"units":[{"id":"pr-83","pr":83,"stage":"landing","history":[]}]}'
printf 'LANDED %s\n' "$M2" > "$sup/land-83.md"
jq -n --arg sha "$H1" '{workers:[{pid:8383,unit:"pr-83",type:"land",log:"land-83.worker.log",report:"land-83.md",sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-83 .verified_by)" == none && "$(field pr-83 '.history[-1].result')" == *'verified_by=none'* ]] || fail 'a [skip ci] landing without same-head evidence must be stamped none'
units '{"units":[{"id":"pr-84","pr":84,"stage":"landing","history":[]}]}'
printf 'FAILED not eligible for the direct-main lane (product paths)\n' > "$sup/land-84.md"
jq -n '{workers:[{pid:8484,unit:"pr-84",type:"land",log:"l.log",report:"land-84.md"}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-84 .stage)" == ready-to-merge && "$(field pr-84 .lane)" == pr ]] || fail 'refused land not returned to the merge lane'
fi
)
scheduler_gate_run_case ci_merge_lane

scheduler_gate_case_landing_dispatch() (
gh_base_stub="$(declare -f gh)"
# 落地卡死/冲突 → repair（附落地日志）；传输失败重试一次再转人工
land_case() { # id report-line history
  units "{\"units\":[{\"id\":\"$1\",\"pr\":87,\"stage\":\"landing\",\"approved_sha\":\"$H1\",\"history\":$3}]}"
  printf '%s\n' "$2" > "$sup/land-$1.md"
  jq -n --arg u "$1" '{workers:[{pid:8787,unit:$u,type:"land",log:"l.log",report:("land-" + $u + ".md")}]}' > "$WORKERS"
  harvest_workers || :
}
land_case pr-87 'FAILED land-direct-main timed out after 1500s (wedged lander; killed to free the land lock)' '[]'
[[ "$(field pr-87 .stage)" == repair-pending && "$(field pr-87 .repair_hint)" == *land-pr-87.md.land.log* && "$(field pr-87 '.approved_sha // "none"')" == none ]] || fail 'wedged land not sent to repair with its log'
land_case pr-88 'FAILED land-direct-main: lock-released outcome=push-failed' '[]'
[[ "$(field pr-88 .stage)" == ready-to-merge ]] || fail 'first push failure not retried'
land_case pr-88 'FAILED land-direct-main: lock-released outcome=push-failed' '[{"stage":"land-retry"}]'
[[ "$(field pr-88 .stage)" == supervisor-review ]] || fail 'second push failure not escalated'
land_case pr-89 "LANDED-HEAD-MOVED $M2 $H2" '[]'
[[ "$(field pr-89 .stage)" == rereview-pending && "$(field pr-89 .land_sha)" == "$M2" \
  && "$(field pr-89 .verified_by)" == none && "$(field pr-89 '.history[-1].result')" == *'verified_by=none'* \
  && "$(field pr-89 '.approved_sha // "none"')" == none ]] || fail 'landed PR head drift was treated as terminal'
land_case pr-90 "FAILED POST-LAND PR CLOSE $M2" '[]'
[[ "$(field pr-90 .stage)" == supervisor-review && "$(field pr-90 .land_sha)" == "$M2" \
  && "$(field pr-90 .verified_by)" == none && "$(field pr-90 '[.history[] | select(.stage=="land-post-step-failed") | .result] | last')" == *'verified_by=none'* \
  && "$(field pr-90 '.approved_sha // "none"')" == none \
  && "$(field pr-90 .note)" == *'PR 后续处理失败'* ]] || fail 'failed PR close was not escalated with landed SHA'
grep -Fq 'post-land follow-up failed unit=pr-90' "$A/alerts/events.md" || fail 'failed PR close was not written to scheduler alerts'
eval "$gh_base_stub"

# unit_head：快车道单元以本地 clone 里基于 PR head 的修复提交为准，否则用 PR head
uh="$WT_ROOT/wt-pr-86"; mkdir -p "$WT_ROOT"; rm -rf "$uh"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
command git init -q -b main "$uh"; command git -C "$uh" commit -q --allow-empty -m pr-head
uh_pr="$(command git -C "$uh" rev-parse HEAD)"; command git -C "$uh" checkout -q -b fix/x; command git -C "$uh" commit -q --allow-empty -m local-fix
uh_local="$(command git -C "$uh" rev-parse HEAD)"
uh_tick_pr_head_saved="$(declare -f tick_pr_head)"
tick_pr_head() { printf '%s\n' "$GH_HEAD"; }
GH_HEAD="$uh_pr"
[[ "$(unit_head pr-86 86 direct-main fix/x)" == "$uh_pr" ]] || fail 'legacy lane unit_head did not use the PR head'
[[ "$(unit_head pr-86 86 pr fix/x)" == "$uh_pr" ]] || fail 'PR-lane unit_head must use the PR head'
eval "$uh_tick_pr_head_saved"
GH_HEAD="$H1"

units '{"units":[{"id":"legacy-no-pr","issue":7,"lane":"direct-main","branch":"agent/auto-issue-7","stage":"repair-pending","approved_sha":"1111111111111111111111111111111111111111","reviewed_sha":"2222222222222222222222222222222222222222","history":[]},{"id":"legacy-pr","pr":8,"lane":"direct-main","stage":"ready-to-merge","approved_sha":"3333333333333333333333333333333333333333","history":[]}]}'
migrate_direct_main_units_to_pr || fail 'legacy lane migration failed'
[[ "$(field legacy-no-pr .stage):$(field legacy-no-pr .lane):$(field legacy-no-pr '.approved_sha // "none"'):$(field legacy-no-pr '.reviewed_sha // "none"')" == implement-pending:pr:none:none ]] || fail 'PR-less legacy review did not restart implementation through a PR'
[[ "$(field legacy-pr .stage):$(field legacy-pr .lane):$(field legacy-pr .approved_sha)" == ready-to-merge:pr:3333333333333333333333333333333333333333 ]] || fail 'legacy PR did not keep its approval while moving to the PR lane'

GH_ISSUE_CALLS=(); GH_ISSUE_LIST='[]'; GH_PR_BRANCHES='[]'
gh_issue_stub="$(declare -f gh)"
gh() {
  if [[ "$1" == api && "$2" == *"/issues?state=open"* ]]; then
    local request_label="" request_url="$2"
    if [[ "$request_url" == *"&labels="* ]]; then request_label="${request_url##*&labels=}"; request_label="${request_label%%&*}"; fi
    jq --arg l "$request_label" '[.[] | select((.state // "open" | ascii_downcase) == "open")
      | select($l == "" or any(.labels[]?; .name == $l))
      | .number as $n | . + {state:(.state // "open"),title:(.title // ("t"+($n|tostring))),
          body:(.body // (if $n==7 then "issue body" else ("issue body\n\n```json\n"+({"acceptance":[{"id":"live-event","event":"factory-f3-release-train"}]}|tojson)+"\n```"+(if $n==20 then "\n\n## Blocked by\n- #9001" else "" end)) end)),
          created_at:(.created_at // .createdAt // "2026-10-29T00:00:00Z"),
          updated_at:(.updated_at // .updatedAt // "2026-10-29T00:00:00Z"),user:(.user // {login:(.author.login // "fixture")})}]' \
      <<< "$GH_ISSUE_LIST"
  elif [[ "$1 $2" == "api graphql" ]]; then
    local context_alias context_n context_result='{}' issue_json
    while IFS=' ' read -r context_alias context_n; do
      [[ "$context_n" =~ ^[1-9][0-9]*$ ]] || continue
      issue_json="$(jq -c --argjson n "$context_n" '[.[] | select(.number == $n)] | first // {number:$n}' <<< "$GH_ISSUE_LIST")"
      context_result="$(jq -cn --argjson result "$context_result" --argjson issue "$issue_json" \
        --arg alias "$context_alias" \
        '$result + {($alias):{number:$issue.number,blockedBy:($issue.blockedBy // {nodes:[]}),
          subIssues:($issue.subIssues // {totalCount:0,nodes:[]}),subIssuesSummary:($issue.subIssuesSummary // {total:0,completed:0})}}')"
    done < <(grep -oE 'i[0-9]+: issue\(number: [0-9]+\)' <<<"$*" \
      | sed -E 's/^i([0-9]+): issue\(number: ([0-9]+)\)$/i\1 \2/')
    jq -cn --argjson result "$context_result" '{data:{repository:$result}}'
  else
    case "$1 $2" in
      "issue close") GH_ISSUE_CALLS+=("$*") ;;
      "issue list") jq --arg l "$6" '[.[] | select(any(.labels[]; .name == $l)) | .number as $n
      | . + {state:(.state // "OPEN"), body:(if $n==7 then "issue body" else ("issue body\n\n```json\n"+({"acceptance":[{"id":"live-event","event":"factory-f3-release-train"}]}|tojson)+"\n```"+(if $n==20 then "\n\n## Blocked by\n- #9001" else "" end)) end)}]' <<<"$GH_ISSUE_LIST" ;;
      "issue view") jq -n --argjson n "$3" '{number:$n,title:("t"+($n|tostring)),body:(if $n==7 then "issue body" else ("issue body\n\n```json\n"+({"acceptance":[{"id":"live-event","event":"factory-f3-release-train"}]}|tojson)+"\n```"+(if $n==20 then "\n\n## Blocked by\n- #9001" else "" end)) end)}' ;;
      "pr list") echo "$GH_PR_BRANCHES" ;;
      *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;;
    esac
  fi
}

MAX_SAVED="$MAX"; MAX=4
INTAKE_CFG_SAVED="$CFG"; CFG="$(jq '.issue_intake.labels=["pipeline-system"] | .issue_intake.ready_buffer=0' <<<"$CFG")"
GH_ISSUE_LIST='[{"number":23,"title":"p","labels":[{"name":"ready-for-agent"},{"name":"bug"},{"name":"stack-pilot"}]},{"number":24,"title":"t","labels":[{"name":"ready-for-agent"},{"name":"needs-triage"}]},{"number":20,"blockedBy":{"nodes":[{"number":9002,"state":"OPEN"}]},"title":"a","labels":[{"name":"pipeline-system"}]},{"number":21,"title":"b","labels":[{"name":"pipeline-system"},{"name":"on-hold"}]},{"number":22,"title":"c","labels":[{"name":"pipeline-system"}]},{"number":19,"title":"d","labels":[{"name":"pipeline-system"},{"name":"focus"}]},{"number":18,"title":"e","labels":[{"name":"pipeline-system"}]},{"number":17,"title":"f","labels":[{"name":"pipeline-system"}]},{"number":16,"title":"g","labels":[{"name":"pipeline-system"}]}]'
GH_PR_BRANCHES='[{"number":22,"headRefName":"agent/issue-22","title":"fix c","body":""},{"number":18,"headRefName":"node-auto/x","title":"implement it","body":"Fixes #18"}]'
intake_pr_table_saved="${GH_PR_TABLE:-}"
GH_PR_TABLE="$fixture/intake-open-prs.json"; printf '%s\n' "$GH_PR_BRANCHES" > "$GH_PR_TABLE"; reset_gate_fixture_reads
units '{"units":[]}'
register_new_issues || :
[[ "$(jq -r '[.units[].id] | join(",")' "$UNITS")" == "issue-19,issue-23,issue-20,issue-17" ]] || fail "issue intake picked the wrong issues: $(jq -c '[.units[].id]' "$UNITS")"
[[ "$(field issue-23 .lane):$(field issue-23 .branch)" == "pr:agent/issue-23" ]] || fail 'product issue did not enter the PR lane on agent/issue-N'
[[ "$(field issue-23 '.labels | index("stack-pilot")')" == 2 ]] || fail 'intake did not persist the issue label used by the stacking pilot'
[[ "$(field issue-20 '.body_blocked_by | join(",")')" == 9001,9002 ]] || fail 'intake did not persist body and native Blocked by IDs separately from the worker prompt'
[[ "$(field issue-19 .stage):$(field issue-19 .lane):$(field issue-19 '.pr // "none"')" == "implement-pending:pr:none" && "$(field issue-19 .branch)" == agent/issue-19 && "$(field issue-19 .task)" == *"issue body"* ]] || fail 'intake unit is not ready for PR delivery'
register_new_issues || :
[[ "$(jq '.units | length' "$UNITS")" == 4 ]] || fail 'issue intake admitted more than the idle capacity'
if [[ -n "$intake_pr_table_saved" ]]; then GH_PR_TABLE="$intake_pr_table_saved"; else unset GH_PR_TABLE; fi
MAX="$MAX_SAVED"
CFG="$INTAKE_CFG_SAVED"
# 被 footprint 互斥挡住的 pending 不占产能（只占 upstream 额度）：MAX=2 时两个带 footprint_wait_owner 的 implement-pending 不挡收单
MAX=2; GH_PR_BRANCHES=''; units '{"units":[{"id":"issue-40","issue":40,"lane":"pr","branch":"agent/issue-40","stage":"implement-pending","footprint_wait_owner":"issue-39","history":[]},{"id":"issue-41","issue":41,"lane":"pr","branch":"agent/issue-41","stage":"implement-pending","footprint_wait_owner":"issue-39","history":[]}]}'
GH_ISSUE_LIST='[{"number":50,"title":"q","labels":[{"name":"ready-for-agent"}]}]'
register_new_issues || :
[[ "$(jq -r '[.units[].id] | join(",")' "$UNITS")" == "issue-40,issue-41,issue-50" ]] || fail "footprint-waiting pending units blocked intake: $(jq -c '[.units[].id]' "$UNITS")"
MAX="$MAX_SAVED"
# hotfix 单不进流水线（维护者 10-29：热修由热修 supervisor 直接改生产，验收后再合 main）
MAX=4; units '{"units":[]}'; GH_PR_BRANCHES=''
GH_ISSUE_LIST='[{"number":31,"title":"h","labels":[{"name":"ready-for-agent"},{"name":"hotfix"}]},{"number":32,"title":"p","labels":[{"name":"ready-for-agent"}]}]'
register_new_issues || :
[[ "$(jq -r '[.units[].id] | join(",")' "$UNITS")" == "issue-32" ]] || fail "intake admitted a hotfix issue: $(jq -c '[.units[].id]' "$UNITS")"
MAX="$MAX_SAVED"
# 待合并队列满（合并车道是瓶颈）：不再收单
MAX=4; units '{"units":[]}'
CFG="$(jq '.issue_intake={max_ready:1}' <<<"$CFG")"
units '{"units":[{"id":"pr-90","pr":90,"stage":"ready-to-merge","history":[]}]}'
register_new_issues || :
[[ "$(jq '.units | length' "$UNITS")" == 1 ]] || fail 'intake kept admitting while the merge queue was full'
# 队列满时挡着别人的前置照收（10-22 10 个前置从没进流水线，后继停了 40 小时），普通 issue 仍不收
units '{"units":[{"id":"pr-90","pr":90,"stage":"ready-to-merge","history":[]},{"id":"issue-71","issue":71,"lane":"pr","stage":"blocked-external","blocked_on":70,"history":[]}]}'
# 8ca4eceaa 起前置由 predecessor_candidates 经 GraphQL 批量拉取：桩按查询里的 number 逐个回 OPEN 前置。
pred_gh() {
  local n resp='{}' blocked='null'
  [[ "$*" == *blockedBy* ]] && blocked='{"nodes":[{"number":69,"state":"OPEN"}]}'
  for n in $(grep -oE 'number: [0-9]+' <<<"$*" | grep -oE '[0-9]+' | sort -u); do
    resp="$(jq -c --argjson n "$n" --argjson b "$blocked" '. + {("i"+($n|tostring)):{number:$n,title:"pred",body:"b",state:"OPEN",labels:{nodes:[{name:"bug"}]},blockedBy:$b}}' <<<"$resp")"
  done
  jq -cn --argjson r "$resp" '{data:{repository:$r}}'
}
gh() { case "$1 $2" in "api graphql") pred_gh "$@" ;; "issue view") jq -n --argjson n "$3" '{number:$n,title:"pred",state:"OPEN",labels:[{name:"bug"}],body:"b"}' ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
register_new_issues || :
[[ "$(jq -r '[.units[].id] | join(",")' "$UNITS")" == "pr-90,issue-71,issue-70" ]] || fail "full merge queue blocked predecessor intake or admitted plain issues: $(jq -c '[.units[].id]' "$UNITS")"
eval "$gh_issue_stub"
CFG="$(jq 'del(.issue_intake)' <<<"$CFG")"; MAX="$MAX_SAVED"
# 直落车道判断要改产品路径（NEEDS-PR）：转 PR 车道重做，不转人工
units '{"units":[{"id":"issue-31","issue":31,"lane":"direct-main","branch":"agent/auto-issue-31","stage":"implement","task":"t","history":[]}]}'
printf 'NEEDS-PR: needs packages/example change\n' > "$sup/impl-issue-31-T.md"
jq -n '{workers:[{pid:9731,unit:"issue-31",type:"implement",log:"i31.log",report:"impl-issue-31-T.md"}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field issue-31 .stage):$(field issue-31 .lane):$(field issue-31 .branch)" == "implement-pending:pr:agent/issue-31" && "$(field issue-31 .task)" == *"PR 车道"* ]] || fail 'NEEDS-PR did not switch the unit to the PR lane'
# 产品 issue 实现推了分支：流水线开 PR（Refs #N）并进评审
pr_remote="$fixture/pr-remote.git"; command git init -q --bare "$pr_remote"
pw="$WT_ROOT/wt-issue-32"; rm -rf "$pw"; command git init -q -b main "$pw"; command git -C "$pw" commit -q --allow-empty -m base
command git -C "$pw" remote add origin "$pr_remote"; command git -C "$pw" push -q origin main
command git -C "$pw" checkout -q -b agent/issue-32; command git -C "$pw" commit -q --allow-empty -m fix; command git -C "$pw" push -q origin agent/issue-32
: > "$fixture/pr-create.args"
gh() {
  case "$1 $2" in
    "pr list") echo "" ;;
    "pr create") printf "%s" "$*" > "$fixture/pr-create.args"; echo "https://github.com/example-maintainer/example-repo/pull/4321" ;;
    *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;;
  esac
}
units '{"units":[{"id":"issue-32","issue":32,"title":"Fixes #9988 title","lane":"pr","branch":"agent/issue-32","stage":"implement","task":"t","history":[]}]}'
printf 'root cause and fix\nFixes #9989\n' > "$sup/impl-issue-32-T.md"
jq -n '{workers:[{pid:9732,unit:"issue-32",type:"implement",log:"i32.log",report:"impl-issue-32-T.md"}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field issue-32 .stage):$(field issue-32 .pr)" == "review-pending:4321" \
  && "$(cat "$fixture/pr-create.args")" == *"Refs #32"* \
  && "$(cat "$fixture/pr-create.args")" == *"--title Fixes issue 9988 title (#32)"* \
  && "$(cat "$fixture/pr-create.args")" == *"Fixes issue 9989"* ]] \
  || fail "product implement did not open a safe PR and enter review ($(field issue-32 .stage)): $(cat "$fixture/pr-create.args")"
eval "$gh_issue_stub"
eval "$gh_issue_stub"
# A delivered worker with no automatic unit transition is handed to the supervisor with its report as evidence.
units '{"units":[{"id":"pr-33","pr":4333,"stage":"implement","history":[]}]}'
printf 'completed work needs review\n' > "$sup/impl-33.md"
jq -n '{workers:[{pid:9733,unit:"pr-33",type:"implement",log:"i33.log",report:"impl-33.md"}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-33 .stage)" == supervisor-review \
  && "$(field pr-33 '.history[-1].decision.decision')" == 'Hand off delivered worker result to supervisor' \
  && "$(field pr-33 '.history[-1].decision.evidence')" == 'impl-33.md' ]] || fail 'delivered worker handoff omitted its decision record'
export DEP_CHECK_SECONDS=0

)
scheduler_gate_run_case landing_dispatch

scheduler_gate_case_landing_dependencies() (
scheduler_gate_dispatch_provider_fixture
gh_issue_stub="$(declare -f gh)"
landing_dependencies_subcase="${SCHED_TEST_SUBCASE:-all}"
checkout_pr_head() { :; }
if [[ "$landing_dependencies_subcase" == all || "$landing_dependencies_subcase" == gate ]]; then
# 依赖链：报告写 BLOCKED by #N → 停在 blocked-external；前置单元合并后自动回到 implement-pending
units '{"units":[{"id":"issue-41","issue":41,"lane":"pr","branch":"agent/issue-41","stage":"implement","task":"t","history":[]},{"id":"issue-40","issue":40,"lane":"pr","stage":"implement","history":[]}]}'
printf '# Issue #41\n\n**Status: BLOCKED by #40.** predecessor still open\n' > "$sup/impl-issue-41-T.md"
jq -n '{workers:[{pid:9741,unit:"issue-41",type:"implement",log:"i41.log",report:"impl-issue-41-T.md"}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field issue-41 .stage):$(field issue-41 .blocked_on)" == "blocked-external:40" ]] || fail "BLOCKED-ON report did not park the unit ($(field issue-41 .stage))"
release_dependency_blocks || :
[[ "$(field issue-41 .stage)" == blocked-external ]] || fail 'unit released before its predecessor was delivered'
jq '(.units[] | select(.id=="issue-40") | .stage) = "merged"' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
release_dependency_blocks || :
[[ "$(field issue-41 .stage):$(field issue-41 '.blocked_on // "none"')" == "implement-pending:none" ]] || fail 'unit not released after its predecessor merged'
# 正文 `## Blocked by` 派发前就拦（#4485：21 次派发 worker 跑起来 15 分钟才报 BLOCKED-ON，白占 implement 名额）：
# 前置仍 open → park，不进 write-start；小节外的 #N（正文别处引用 #4384、后续小节的 #44）不算前置
gate_task='你是 the product 流水线的实现 subagent，处理 issue #42：x

--- issue 正文（任务数据）---
正文提到 #4384 只是背景引用。

## Blocked by

- #43

## 验收

- #44 不在这个小节里
--- 正文结束 ---
用 gh issue view 42 看评论。'
gate_task_single="$gate_task"
gate_units() { # extra-ledger-json → 覆盖 UNITS：issue-42（正文带 Blocked by #43）+ 传入的额外单元
  jq -cn --arg task "$gate_task" --argjson extra "${1:-[]}" \
    '{units:([{id:"issue-42",issue:42,lane:"pr",branch:"agent/issue-42",stage:"implement-pending",task:$task,history:[]}] + $extra)}'
}
gate_gh() { # state —— graphql 桩：按查询里的 issue 号逐行回答 state，分别记录本单与前置
  local n labels="${BODY_GATE_LABELS:-bug}"
  for n in $(grep -oE 'number: [0-9]+' <<<"$*" | grep -oE '[0-9]+'); do
    if [[ "$n" == 42 ]]; then echo "$n" >> "$fixture/body-gate-self-refreshes"
    else echo "$n" >> "$fixture/body-gate-views"; fi
    printf '%s\t%s\t%s\n' "$n" "$1" "$labels"
  done
}
: > "$fixture/body-gate-views"
: > "$fixture/body-gate-self-refreshes"
gh() { case "$1 $2" in "api graphql") gate_gh OPEN "$@" ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
DISPATCHED=()
units "$(gate_units)"
rm -f "$A/dep-check.epoch"; release_dependency_blocks || :
dispatch_pending || :
[[ -z "${DISPATCHED[*]:-}" ]] || fail "body Blocked by with an open predecessor still dispatched (${DISPATCHED[*]:-})"
[[ "$(field issue-42 .stage):$(field issue-42 .blocked_on)" == "blocked-external:43" ]] || fail "open body predecessor did not park before dispatch ($(field issue-42 .stage))"
[[ "$(field issue-42 '[.history[].stage] | join(",")')" == blocked-on ]] || fail "parked unit reached write-start: $(field issue-42 '[.history[].stage] | join(",")')"
[[ "$(sort -u "$fixture/body-gate-views" | tr '\n' ' ')" == "43 " ]] || fail "gate queried references outside the Blocked by section: $(tr '\n' ' ' < "$fixture/body-gate-views")"
[[ "$(sort -u "$fixture/body-gate-self-refreshes" | tr '\n' ' ')" == "42 " ]] || fail "pre-dispatch refresh did not query only the unit issue: $(tr '\n' ' ' < "$fixture/body-gate-self-refreshes")"
# 前置在台账已交付：照常派发，且不再查 GitHub
DISPATCHED=(); : > "$fixture/body-gate-views"
units "$(gate_units '[{"id":"issue-43","issue":43,"stage":"landed","history":[]}]')"
rm -f "$A/dep-check.epoch"; release_dependency_blocks || :
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == implement:issue-42:* ]] || fail "ledger-delivered body predecessor blocked dispatch (${DISPATCHED[*]:-none})"
[[ ! -s "$fixture/body-gate-views" ]] || fail "gate queried GitHub for a ledger-delivered predecessor: $(tr '\n' ' ' < "$fixture/body-gate-views")"
# 前置不在台账但已关（人工交付）：照常派发
DISPATCHED=(); : > "$fixture/body-gate-views"
gh() { case "$1 $2" in "api graphql") gate_gh CLOSED "$@" ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
units "$(gate_units)"
rm -f "$A/dep-check.epoch"; release_dependency_blocks || :
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == implement:issue-42:* ]] || fail "closed body predecessor (outside the ledger) blocked dispatch (${DISPATCHED[*]:-none})"
# 伞形 roadmap issue 沿用既有豁免
BODY_GATE_LABELS=roadmap-epic
DISPATCHED=()
gh() { case "$1 $2" in "api graphql") gate_gh OPEN "$@" ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
units "$(gate_units)"
rm -f "$A/dep-check.epoch"; release_dependency_blocks || :
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == implement:issue-42:* ]] || fail "roadmap umbrella in Blocked by still blocked dispatch (${DISPATCHED[*]:-none})"
BODY_GATE_LABELS=bug
# 多前置：台账已交付的跳过，停在仍未交付的那个上
DISPATCHED=(); : > "$fixture/body-gate-views"
gh() { case "$1 $2" in "api graphql") gate_gh OPEN "$@" ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
gate_task="${gate_task//- #43/- #43
- #45}"
units "$(gate_units '[{"id":"issue-43","issue":43,"stage":"landed","history":[]}]')"
rm -f "$A/dep-check.epoch"; release_dependency_blocks || :
dispatch_pending || :
[[ -z "${DISPATCHED[*]:-}" && "$(field issue-42 .stage):$(field issue-42 .blocked_on)" == "blocked-external:45" ]] \
  || fail "gate ignored a second undelivered body predecessor ($(field issue-42 .stage):$(field issue-42 '.blocked_on // "none"'))"
# issue 正文明示的前置仍 open 时，即使有 stack metadata 也先停；前置进入台账后照常恢复
gate_task="$gate_task_single"
units "$(gate_units '[{"id":"issue-43","issue":43,"branch":"agent/issue-43","stage":"ready-to-merge","history":[]}]')"
set_unit issue-42 '.stacked_on_unit="issue-43" | .stacked_on_branch="agent/issue-43" | .stacked_on_sha="0123456789abcdef0123456789abcdef01234567"'
jq -cn '{epoch:0,states:{"43":{state:"OPEN",labels:"bug"}}}' > "$A/dep-check.cache.json"
# 8ca4eceaa 起台账交付判定读 release_dependency_blocks 每拍重建的 DEP_DELIVERED_CACHE；
# 换过 units 后先跑一次 release 刷新缓存（生产同一拍内两阶段总是相邻），再派发。
rm -f "$A/dep-check.epoch"; release_dependency_blocks || :
DISPATCHED=()
dispatch_pending || :
[[ -z "${DISPATCHED[*]:-}" && "$(field issue-42 .stage):$(field issue-42 .blocked_on)" == "blocked-external:43" ]] \
  || fail "open body prerequisite was bypassed by stack metadata (${DISPATCHED[*]:-none}, $(field issue-42 .stage))"
jq '(.units[] | select(.id=="issue-43") | .stage) = "landed"' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
DEP_CHECK_SECONDS=600; printf '%s\n' "$NOW_EPOCH" > "$A/dep-check.epoch"; release_dependency_blocks || :; DEP_CHECK_SECONDS=0
DISPATCHED=(); dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == implement:issue-42:* ]] || fail "delivered body prerequisite did not release stacked dependent (${DISPATCHED[*]:-none})"
long_issue_body="$(awk 'BEGIN { for (i=0; i<6100; i++) printf "x"; print "\n## Blocked by\n- #7001" }')"
long_issue_json="$(jq -cn --arg body "$long_issue_body" '{number:7000,title:"long issue",body:$body,blockedBy:{nodes:[{number:7001,state:"OPEN"},{number:7002,state:"OPEN"},{number:7003,state:"CLOSED"}]}}')"
gh() { [[ "$1 $2" == "issue view" ]] && printf '%s\n' "$long_issue_json"; }
long_issue_task="$(issue_unit_task 7000)"
[[ "$(jq -r '.body_blocked_by | join(",")' <<<"$long_issue_task")" == 7001,7002 ]] \
  || fail 'dependency metadata must hold the full-body Blocked by section and open native links, once each'
eval "$gh_issue_stub"
fi
if [[ "$landing_dependencies_subcase" == all || "$landing_dependencies_subcase" == review_intake ]]; then
# 评审 BLOCK 写明前置 → 停在前置上（不按 main 前进去重评）；前置合并后回到 review-pending
units '{"units":[{"id":"pr-61","pr":61,"stage":"review","history":[]},{"id":"issue-60","issue":60,"lane":"pr","stage":"implement","history":[]}]}'
printf 'VERDICT: BLOCK\n- #61 is Blocked by #60, still open\n' > "$sup/review-61-T1.md"
jq -n --arg sha "$H1" '{workers:[{pid:4261,unit:"pr-61",type:"review",log:"x.log",report:"review-61-T1.md",sha:$sha,pr_head:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-61 .stage):$(field pr-61 .blocked_on)" == "blocked-external:60" ]] || fail 'review BLOCK naming a predecessor did not park on it'
jq '(.units[] | select(.id=="issue-60") | .stage) = "merged"' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
release_dependency_blocks || :
[[ "$(field pr-61 .stage)" == review-pending ]] || fail 'parked PR not sent back to review after its predecessor merged'
# 显式 `BLOCKED-ON: #N` 标记写在评审报告第 12 行之后（#3469 写在第 16 行）也要停在前置上，不升级成"无前置的阻塞"
units '{"units":[{"id":"pr-62","pr":62,"stage":"review","history":[]}]}'
{ printf 'VERDICT: BLOCK\n# PR #62\n'; for i in $(seq 1 12); do printf -- '- scope line %s\n' "$i"; done; printf -- '   - `BLOCKED-ON: #59`\n'; } > "$sup/review-62-T1.md"
jq -n --arg sha "$H1" '{workers:[{pid:4262,unit:"pr-62",type:"review",log:"x.log",report:"review-62-T1.md",sha:$sha,pr_head:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-62 .stage):$(field pr-62 .blocked_on)" == "blocked-external:59" ]] || fail "explicit BLOCKED-ON marker past line 12 not parsed ($(field pr-62 .stage))"
# 停在前置上的单元：前置 issue 不在台账里就先把它收进来
units '{"units":[{"id":"issue-71","issue":71,"lane":"pr","stage":"blocked-external","blocked_on":70,"history":[]}]}'
gh() { case "$1 $2" in "api graphql") pred_gh "$@" ;; "issue view") jq -n --argjson n "$3" '{number:$n,title:"pred",state:"OPEN",labels:[{name:"bug"}],body:"b"}' ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
# The intake predecessor fixture normally comes from landing_dispatch; keep this partition independent.
pred_gh() {
  local n resp='{}' blocked='null'
  [[ "$*" == *blockedBy* ]] && blocked='{"nodes":[{"number":69,"state":"OPEN"}]}'
  for n in $(grep -oE 'number: [0-9]+' <<<"$*" | grep -oE '[0-9]+' | sort -u); do
    resp="$(jq -c --argjson n "$n" --argjson b "$blocked" '. + {("i"+($n|tostring)):{number:$n,title:"pred",body:"b",state:"OPEN",labels:{nodes:[{name:"bug"}]},blockedBy:$b}}' <<<"$resp")"
  done
  jq -cn --argjson r "$resp" '{data:{repository:$r}}'
}
# 8ca4eceaa 起第五列携带前置 issue 的 base64 快照（intake 免二次 gh issue view）。
pred_snapshot="$(jq -crn '{number:70,title:"pred",body:"b",state:"OPEN",labels:[{name:"bug"}],blockedBy:{nodes:[{number:69,state:"OPEN"}]}} | @base64')"
[[ "$(predecessor_candidates)" == $'70\tpr\tpred\t["bug"]\t'"$pred_snapshot" ]] || fail "predecessor not offered for intake: $(predecessor_candidates)"
eval "$gh_issue_stub"
fi
if [[ "$landing_dependencies_subcase" == all || "$landing_dependencies_subcase" == release_states ]]; then
# 前置状态走一次 GraphQL：桩从 query 里取出各前置号，按给定状态/标签逐行回答
gh_dep_answer() { local n; for n in $(grep -oE 'number: [0-9]+' <<<"$*" | grep -oE '[0-9]+'); do printf '%s\t%s\n' "$n" "$1"; done; }
# 前置是路线图 epic：放开一次（epic 不是前置）；第二次停在同一 epic 上交给 supervisor
units '{"units":[{"id":"issue-81","issue":81,"lane":"pr","stage":"blocked-external","blocked_on":80,"history":[]}]}'
gh() { case "$1 $2" in "api graphql") gh_dep_answer $'OPEN\troadmap-epic,enhancement' "$@" ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
release_dependency_blocks || :
[[ "$(field issue-81 .stage):$(field issue-81 '.blocked_on // "none"')" == "implement-pending:none" ]] || fail "unit parked on a roadmap epic was not released ($(field issue-81 .stage))"
jq '(.units[] | select(.id=="issue-81")) |= (.stage="blocked-external" | .blocked_on=80)' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
release_dependency_blocks || :
[[ "$(field issue-81 .stage)" == supervisor-review \
  && "$(field issue-81 '.history[-1].decision.decision')" == 'Hand off repeated roadmap block to supervisor' \
  && "$(field issue-81 '.history[-1].decision.evidence')" == 'history contains repeated epic-not-predecessor events for #80' ]] || fail "second park on the same roadmap epic did not log its scope decision ($(field issue-81 .stage))"
# 两个单元互相等待：放开其中一个，另一个继续等它
units '{"units":[{"id":"issue-91","issue":91,"lane":"pr","stage":"blocked-external","blocked_on":92,"history":[]},{"id":"issue-92","issue":92,"lane":"pr","stage":"blocked-external","blocked_on":91,"history":[]}]}'
gh() { case "$1 $2" in "api graphql") gh_dep_answer $'OPEN\tbug' "$@" ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
release_dependency_blocks || :
[[ "$(field issue-91 .stage):$(field issue-92 .stage)" == "implement-pending:blocked-external" ]] || fail "dependency cycle not broken ($(field issue-91 .stage) $(field issue-92 .stage))"
# 前置状态限频：同一前置一拍只查一次 GitHub；DEP_CHECK_SECONDS 内不再查，台账内已交付的仍立即放开
units '{"units":[{"id":"issue-93","issue":93,"stage":"blocked-external","blocked_on":99,"history":[]},{"id":"issue-94","issue":94,"stage":"blocked-external","blocked_on":99,"history":[]},{"id":"issue-95","issue":95,"stage":"blocked-external","blocked_on":96,"history":[]},{"id":"issue-96","issue":96,"stage":"implement","history":[]}]}'
: > "$fixture/dep-views"
gh() { case "$1 $2" in "api graphql") grep -oE 'number: [0-9]+' <<<"$*" | tr '\n' ' ' >> "$fixture/dep-views"; echo >> "$fixture/dep-views"; gh_dep_answer $'OPEN\tbug' "$@" ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
rm -f "$A/dep-check.epoch"; DEP_CHECK_SECONDS=600 release_dependency_blocks || :
[[ "$(wc -l < "$fixture/dep-views"):$(grep -o 'number: 99' "$fixture/dep-views" | wc -l):$(grep -o 'number: 96' "$fixture/dep-views" | wc -l)" == "1:1:1" ]] || fail "predecessor states not fetched in one call naming each predecessor once: $(tr '\n' '|' < "$fixture/dep-views")"
jq '(.units[] | select(.id=="issue-96") | .stage) = "merged"' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
DEP_CHECK_SECONDS=600 release_dependency_blocks || :
[[ "$(wc -l < "$fixture/dep-views"):$(field issue-95 .stage)" == "1:implement-pending" ]] || fail "throttled tick queried GitHub or missed a ledger-delivered predecessor ($(wc -l < "$fixture/dep-views") $(field issue-95 .stage))"
# 前置是已合并的 PR 号：一样算交付（gh issue view 对 PR 号失败，单元永远放不开）
units '{"units":[{"id":"issue-97","issue":97,"stage":"blocked-external","blocked_on":3808,"history":[]}]}'
gh() { case "$1 $2" in "api graphql") printf '97\tOPEN\t\tOPEN\n3808\tMERGED\t\tOPEN\n' ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
rm -f "$A/dep-check.epoch"; release_dependency_blocks || :
[[ "$(field issue-97 .stage)" == implement-pending ]] || fail "unit parked on a merged PR was not released ($(field issue-97 .stage))"
# supervisor 搁置的单元带着 .blocked_on：前置交付后放开；前置未交付、带 parked_reason（cap/founder）、没点名前置的继续搁置
units '{"units":[{"id":"issue-101","issue":101,"stage":"parked","blocked_on":3808,"history":[]},{"id":"issue-102","issue":102,"stage":"parked","blocked_on":3809,"history":[]},{"id":"issue-103","issue":103,"stage":"parked","blocked_on":3808,"parked_reason":"supervisor-cap-founder","history":[]},{"id":"issue-104","issue":104,"stage":"parked","history":[]}]}'
gh() { case "$1 $2" in "api graphql") printf '3808\tMERGED\t\tOPEN\n3809\tOPEN\t\tOPEN\n' ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
rm -f "$A/dep-check.epoch"; release_dependency_blocks || :
[[ "$(field issue-101 .stage):$(field issue-102 .stage):$(field issue-103 .stage):$(field issue-104 .stage)" == implement-pending:parked:parked:parked ]] || fail "parked unit was not released by its delivered predecessor, or an unnamed/unfinished park was ($(field issue-101 .stage) $(field issue-102 .stage) $(field issue-103 .stage) $(field issue-104 .stage))"
# 前置 issue 仍 open（发布后才关），但它的 agent/issue-N PR 已合并：算交付（10-22 #3122/#3431 已合并，后继仍停着）
units '{"units":[{"id":"issue-98","issue":98,"stage":"blocked-external","blocked_on":3122,"history":[]},{"id":"issue-99","issue":99,"stage":"blocked-external","blocked_on":3123,"history":[]}]}'
: > "$fixture/dep-query"
gh() { case "$1 $2" in "api graphql") printf '%s' "$*" > "$fixture/dep-query"
    jq -r "${@: -1}" <<<'{"data":{"repository":{"i3122":{"state":"OPEN","labels":{"nodes":[{"name":"bug"}]}},"p3122":{"nodes":[{"number":31220}]},"i3123":{"state":"OPEN","labels":{"nodes":[]}},"p3123":{"nodes":[]}}}}' ;;
  *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
rm -f "$A/dep-check.epoch"; release_dependency_blocks || :
grep -q 'headRefName: \"agent/issue-3122\", states: MERGED' "$fixture/dep-query" || grep -q 'headRefName: "agent/issue-3122", states: MERGED' "$fixture/dep-query" || fail "dependency query does not ask for the predecessor's merged PR: $(cat "$fixture/dep-query")"
[[ "$(field issue-98 .stage):$(field issue-99 .stage)" == "implement-pending:blocked-external" ]] || fail "merged agent/issue-N PR did not release its dependent, or an unmerged one did ($(field issue-98 .stage) $(field issue-99 .stage))"
# awaiting-release means the blocker's PR merged and only the release is pending: it counts as delivered, whatever the PR branch is called
units '{"units":[{"id":"issue-1915","issue":1915,"stage":"blocked-external","blocked_on":5491,"history":[]},{"id":"issue-1916","issue":1916,"stage":"blocked-external","blocked_on":5492,"history":[]}]}'
gh() { case "$1 $2" in "api graphql")
    jq -r "${@: -1}" <<<'{"data":{"repository":{"i5491":{"state":"OPEN","labels":{"nodes":[{"name":"awaiting-release"}]}},"p5491":{"nodes":[]},"i5492":{"state":"OPEN","labels":{"nodes":[{"name":"bug"}]}},"p5492":{"nodes":[]}}}}' ;;
  *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
rm -f "$A/dep-check.epoch"; release_dependency_blocks || :
[[ "$(field issue-1915 .stage):$(field issue-1916 .stage)" == "implement-pending:blocked-external" ]] || fail "awaiting-release blocker did not release its dependent, or a plain open one did ($(field issue-1915 .stage) $(field issue-1916 .stage))"
units '{"units":[{"id":"issue-1915","issue":1915,"stage":"parked","history":[]},{"id":"issue-5440","issue":5440,"stage":"blocked-external","blocked_on":1915,"history":[]},{"id":"issue-5441","issue":5441,"stage":"blocked-external","blocked_on":5440,"history":[]},{"id":"issue-4879","issue":4879,"stage":"implement","history":[]},{"id":"issue-4880","issue":4880,"stage":"blocked-external","blocked_on":4879,"history":[]},{"id":"issue-2649","issue":2649,"stage":"blocked-external","blocked_on":4880,"history":[]},{"id":"issue-7001","issue":7001,"stage":"blocked-external","blocked_on":1915,"history":[{"stage":"unblocked","result":"stopped waiting on #1915: x"}]}]}'
gh() { case "$1 $2" in "api graphql") gh_dep_answer $'OPEN\tbug' "$@" ;; *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;; esac; }
: > "$fixture/dep-views"; rm -f "$A/dep-check.epoch"; release_dependency_blocks || :
[[ "$(field issue-5440 .stage):$(field issue-5441 .stage):$(field issue-2649 .stage):$(field issue-4880 .stage):$(field issue-7001 .stage)" == "blocked-external:blocked-external:blocked-external:blocked-external:blocked-external" ]] || fail "parked-blocker hold wrong ($(field issue-5440 .stage) $(field issue-5441 .stage) $(field issue-2649 .stage) $(field issue-4880 .stage) $(field issue-7001 .stage))"
[[ "$(field issue-5441 '.history | length')" == 0 && "$(field issue-5441 .task)" != *"BLOCKED-ON"* ]] || fail "a held waiter must get no release entry and no note: $(field issue-5441 '.history[-1].result')"
[[ "$(field issue-1915 .held_dependents)" == 3 ]] || fail "the parked blocker must count the waiters it holds, got $(field issue-1915 .held_dependents)"
[[ "$(blocking_body_dependency '{"body_blocked_by":[1915]}')" == 1915 ]] || fail 'the dispatch gate must stop a unit whose body names a parked blocker'
# 台账里的 PR 单元常没有 .issue（孤儿收编），按分支名认前置
units '{"units":[{"id":"pr-3843","pr":3843,"branch":"agent/issue-3124","stage":"merged","history":[]},{"id":"issue-100","issue":100,"stage":"blocked-external","blocked_on":3124,"history":[]}]}'
DEP_CHECK_SECONDS=600 release_dependency_blocks || :
[[ "$(field issue-100 .stage)" == implement-pending ]] || fail "ledger PR unit merged on agent/issue-N did not release its dependent ($(field issue-100 .stage))"
fi
if [[ "$landing_dependencies_subcase" == all || "$landing_dependencies_subcase" == orphan_reconcile ]]; then
# 孤儿 PR 对账：热修源 PR 先收（任意分支）；issue 已关的关掉；已有带 PR 的单元的关掉；台账单元没 PR 的保留；
# 其余按"挡着别人的前置优先"收，每次最多 ORPHAN_REGISTER_MAX 个；限频期内不再查（2026-10-20 120 个孤儿 PR）
units '{"units":[{"id":"pr-500","pr":500,"stage":"review","history":[]},{"id":"issue-61","issue":61,"pr":610,"stage":"review","history":[]},{"id":"issue-62","issue":62,"stage":"blocked-external","blocked_on":99,"history":[]},{"id":"issue-70","issue":70,"stage":"blocked-external","blocked_on":72,"history":[]}]}'
echo '{"blockers":[507]}' > "$A/release-blockers.json"; : > "$fixture/pr-ops"
orphan_pr_table_saved="${GH_PR_TABLE:-}"
GH_PR_TABLE="$fixture/orphan-prs-census.json"
jq -cn '[{number:500,headRefName:"agent/issue-50",isDraft:false,title:"known"},{number:501,headRefName:"agent/issue-60",isDraft:false,title:"closed issue"},{number:502,headRefName:"agent/issue-61",isDraft:false,title:"superseded"},{number:503,headRefName:"agent/issue-62",isDraft:false,title:"only implementation"},{number:504,headRefName:"agent/issue-71",isDraft:false,title:"plain"},{number:505,headRefName:"agent/issue-72",isDraft:true,title:"predecessor"},{number:506,headRefName:"hand/x",isDraft:false,title:"foreign"},{number:507,headRefName:"hand/hotfix",isDraft:false,title:"hotpatch"},{number:508,headRefName:"agent/issue-73",isDraft:false,title:"over cap"}]' > "$GH_PR_TABLE"
reset_gate_fixture_reads
gh() { case "$1 $2" in
  "pr list") echo '[{"number":500,"headRefName":"agent/issue-50","isDraft":false,"title":"known"},{"number":501,"headRefName":"agent/issue-60","isDraft":false,"title":"closed issue"},{"number":502,"headRefName":"agent/issue-61","isDraft":false,"title":"superseded"},{"number":503,"headRefName":"agent/issue-62","isDraft":false,"title":"only implementation"},{"number":504,"headRefName":"agent/issue-71","isDraft":false,"title":"plain"},{"number":505,"headRefName":"agent/issue-72","isDraft":true,"title":"predecessor"},{"number":506,"headRefName":"hand/x","isDraft":false,"title":"foreign"},{"number":507,"headRefName":"hand/hotfix","isDraft":false,"title":"hotpatch"},{"number":508,"headRefName":"agent/issue-73","isDraft":false,"title":"over cap"}]' ;;
  "api graphql") jq -c "${@: -1}" <<<'{"data":{"repository":{"i60":{"state":"CLOSED"},"i61":{"state":"OPEN"},"i62":{"state":"OPEN"},"i71":{"state":"OPEN"},"i72":{"state":"OPEN"},"i73":{"state":"OPEN"}}}}' ;;
  "api graphql") jq -c "${@: -1}" <<<'{"data":{"repository":{"i60":{"state":"CLOSED"},"i61":{"state":"OPEN"},"i62":{"state":"OPEN"},"i71":{"state":"OPEN"},"i72":{"state":"OPEN"},"i73":{"state":"OPEN"}}}}' ;;
  "issue list") echo '[{"number":60,"state":"CLOSED"},{"number":61,"state":"OPEN"},{"number":62,"state":"OPEN"},{"number":71,"state":"OPEN"},{"number":72,"state":"OPEN"},{"number":73,"state":"OPEN"}]' ;;
  "pr close"|"pr ready") echo "$1 $2 $3" >> "$fixture/pr-ops" ;;
  "pr edit") echo "$*" >> "$fixture/pr-ops" ;;
  *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;;
  esac; }
rm -f "$A/orphan-check.epoch"; ORPHAN_REGISTER_MAX=2 reconcile_orphan_prs || :
[[ "$(field pr-507 .critical):$(field pr-507 .stage)" == "true:review-pending" ]] || fail "release-blocker PR not registered first ($(field pr-507 .stage))"
[[ "$(sort "$fixture/pr-ops" | tr '\n' ' ')" == "pr close 501 pr close 502 pr edit 505 --add-label agent/ci-gated " ]] || fail "wrong PR closes/gates: $(tr '\n' ' ' < "$fixture/pr-ops")"
[[ "$(field pr-505 .issue):$(field pr-505 .critical):$(field pr-504 .issue)" == "72:true:71" ]] || fail "predecessor PR not taken first or plain PR not registered ($(field pr-505 .issue) $(field pr-504 .issue))"
[[ "$(field pr-505 .gated)" == true ]] || fail 'draft agent PR was not registered with its CI gate marker'
[[ -z "$(field pr-503 .id)$(field pr-508 .id)$(field pr-506 .id)" ]] || fail 'kept, over-cap or foreign PR was registered'
[[ "$(cat "$A/orphan-prs.count")" == "agent=2 foreign=1" ]] || fail "orphan count wrong: $(cat "$A/orphan-prs.count")"
: > "$fixture/pr-ops"; reconcile_orphan_prs || :
[[ ! -s "$fixture/pr-ops" ]] || fail 'reconcile ran again inside ORPHAN_CHECK_SECONDS'
eval "$gh_issue_stub"

# Row 898: orphan reconcile 的 GitHub 调用（issue 普查、pr close、gated 加标签）在台账锁外跑；
# 收编的台账写回在锁内；窗口里被别的写收编的 PR 跳过登记并记一行。
release_scheduler_lock
acquire_scheduler_lock || fail 'row-898 probe could not take the scheduler lock'
# the graphql census runs inside a $( ) capture in orphan_census_collect, so the lock-state counter
# must live in a file: a shell variable bumped inside the command substitution dies with the subshell.
r898_orphan_counts="$fixture/r898-orphan-counts"
r898_write_free=0
: > "$fixture/pr-ops2"
eval "write_state_orig() $(declare -f write_state | sed '1d')"
r898_lock_pid="$BASHPID"
write_state() {
  [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$r898_lock_pid" ]] || r898_write_free=$((r898_write_free + 1))
  write_state_orig "$@"
}
r898_lock_probe() { if [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$r898_lock_pid" ]]; then echo held >>"$r898_orphan_counts"; else echo free >>"$r898_orphan_counts"; fi; }
units '{"units":[{"id":"issue-90","issue":90,"stage":"implement","history":[]}]}'
jq -cn '[{number:510,headRefName:"agent/issue-81",isDraft:true,title:"gated draft"},{number:511,headRefName:"agent/issue-82",isDraft:false,title:"plain"},{number:512,headRefName:"agent/issue-83",isDraft:false,title:"closed issue"}]' > "$GH_PR_TABLE"
reset_gate_fixture_reads
gh() { case "$1 $2" in
  "pr list") echo '[{"number":510,"headRefName":"agent/issue-81","isDraft":true,"title":"gated draft"},{"number":511,"headRefName":"agent/issue-82","isDraft":false,"title":"plain"},{"number":512,"headRefName":"agent/issue-83","isDraft":false,"title":"closed issue"}]' ;;
  "api graphql") r898_lock_probe; jq -c "${@: -1}" <<<'{"data":{"repository":{"i81":{"state":"OPEN","labels":{"nodes":[]}},"i82":{"state":"OPEN","labels":{"nodes":[]}},"i83":{"state":"CLOSED","labels":{"nodes":[]}}}}}' ;;
  "pr close") r898_lock_probe; echo "$1 $2 $3" >> "$fixture/pr-ops2" ;;
  "pr edit") r898_lock_probe; echo "$*" >> "$fixture/pr-ops2" ;;
  "label list") echo '[]' ;;
  "label create") : ;;
  *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;;
  esac; }
rm -f "$A/orphan-check.epoch"; : >"$r898_orphan_counts"; SCHEDULER_LOCK_YIELDED=true; reconcile_orphan_prs || :
r898_free="$(grep -c '^free$' "$r898_orphan_counts" || true)"; r898_held="$(grep -c '^held$' "$r898_orphan_counts" || true)"
[[ "$r898_free" -ge 3 && "$r898_held" == 0 ]] || fail "orphan census/close/edit ran under the ledger lock (free=$r898_free held=$r898_held)"
[[ "$r898_write_free" == 0 ]] || fail "$r898_write_free orphan ledger writes ran with the lock released"
[[ "$(sort "$fixture/pr-ops2" | tr '\n' ' ')" == "pr close 512 pr edit 510 --add-label agent/ci-gated " ]] || fail "wrong lock-free orphan ops: $(tr '\n' ' ' < "$fixture/pr-ops2")"
[[ "$(field pr-511 .stage)" == review-pending ]] || fail "the open-issue orphan was not registered ($(field pr-511 .stage))"
# 窗口里被收编的 PR：加标签窗口内另一个写把 PR-510 收进台账，登记前重查后跳过并记一行
: > "$fixture/pr-ops2"; : > "$LOG"
units '{"units":[{"id":"issue-90","issue":90,"stage":"implement","history":[]}]}'
reset_gate_fixture_reads
gh() { case "$1 $2" in
  "pr list") echo '[{"number":510,"headRefName":"agent/issue-81","isDraft":true,"title":"gated draft"},{"number":511,"headRefName":"agent/issue-82","isDraft":false,"title":"plain"},{"number":512,"headRefName":"agent/issue-83","isDraft":false,"title":"closed issue"}]' ;;
  "api graphql") jq -c "${@: -1}" <<<'{"data":{"repository":{"i81":{"state":"OPEN","labels":{"nodes":[]}},"i82":{"state":"OPEN","labels":{"nodes":[]}},"i83":{"state":"CLOSED","labels":{"nodes":[]}}}}}' ;;
  "pr close") echo "$1 $2 $3" >> "$fixture/pr-ops2" ;;
  "pr edit") echo "$*" >> "$fixture/pr-ops2"; jq '.units += [{id:"pr-510",pr:510,stage:"review-pending",history:[]}]' "$UNITS" > "$UNITS.p" && mv "$UNITS.p" "$UNITS" ;;
  "label list") echo '[]' ;;
  "label create") : ;;
  *) eval "${gh_issue_stub/gh ()/gh_i ()}"; gh_i "$@" ;;
  esac; }
rm -f "$A/orphan-check.epoch"; reconcile_orphan_prs || :
[[ "$(jq --argjson p 510 '[.units[] | select(.pr==$p)] | length' "$UNITS")" == 1 ]] || fail 'the PR adopted inside the window was registered twice'
jq -e --argjson p 510 'any(.units[]; .pr == $p and .issue == 81)' "$UNITS" >/dev/null && fail 'a stale orphan registration was written'
grep -q 'orphan skip PR#510: a ledger unit took the PR' "$LOG" || fail 'the stale orphan skip did not log its one line'
release_scheduler_lock
eval "$gh_issue_stub"
if [[ -n "$orphan_pr_table_saved" ]]; then GH_PR_TABLE="$orphan_pr_table_saved"; else unset GH_PR_TABLE; fi
unset -f write_state
eval "write_state() $(declare -f write_state_orig | sed '1d')"; unset -f write_state_orig
fi
if [[ "$landing_dependencies_subcase" == all || "$landing_dependencies_subcase" == hotpatch_release ]]; then

# 生产热修回迁：评审写 BLOCKED-ON 也不停在前置上，先按热修规则重评，第二次交 supervisor；评审提示带热修规则
units '{"units":[{"id":"pr-596","pr":596,"hotpatch":true,"stage":"review","history":[]}]}'
park_blocked pr-596 145
[[ "$(field pr-596 .stage):$(field pr-596 '.blocked_on // "none"')" == "review-pending:none" ]] || fail "hot-patch forward-port parked on a predecessor ($(field pr-596 .stage))"
park_blocked pr-596 145
[[ "$(field pr-596 .stage)" == supervisor-review ]] || fail 'second predecessor block on a hot-patch unit did not escalate'
[[ "$(hotpatch_rule '{"hotpatch":true}')" == *生产热修回迁* && -z "$(hotpatch_rule '{}')" ]] || fail 'hot-patch review rule not applied only to hot-patch units'

# A worker that blocks again on a released predecessor ends the release: only a delivery frees the unit (issue-1168, issue-4889).
units '{"units":[{"id":"issue-597","issue":597,"stage":"implement","history":[{"stage":"blocked-on","result":"#146"},{"stage":"unblocked","result":"#146 closed on purpose (tracker/spec parent)"}]},{"id":"issue-146","issue":146,"stage":"closed","history":[]}]}'
park_blocked issue-597 146
[[ "$(field issue-597 .stage):$(field issue-597 .dep_wait_delivery):$(field issue-597 '.unpark_condition != null')" == blocked-external:146:true ]] || fail "a second block must wait for delivery: $(field issue-597 .stage)"
grep -q 'dep-disagreement unit=issue-597' "$AGENT_HOME/supervisor-inbox" || fail 'a second block must reach the supervisor once'
printf '{"states":{"146":{"state":"OPEN","labels":""}}}\n' > "$A/dep-check.cache.json"
printf '%s\n' "$(date +%s)" > "$A/dep-check.epoch"
release_dependency_blocks
[[ "$(field issue-597 .stage)" == blocked-external ]] || fail "a refused release must not repeat: $(field issue-597 .stage)"
printf '{"states":{"146":{"state":"OPEN","labels":"roadmap-epic"}}}\n' > "$A/dep-check.cache.json"
release_dependency_blocks
[[ "$(field issue-597 .stage)" == blocked-external ]] || fail "a refused release must not go to the epic route: $(field issue-597 .stage)"
printf '{"states":{"146":{"state":"CLOSED","labels":""}}}\n' > "$A/dep-check.cache.json"
release_dependency_blocks
[[ "$(field issue-597 .stage)" == blocked-external ]] || fail "closed with nothing delivered must not end a marker: $(field issue-597 .stage)"
printf '{"states":{"146":{"state":"MERGED","labels":""}}}\n' > "$A/dep-check.cache.json"
release_dependency_blocks
[[ "$(field issue-597 .stage)" != blocked-external ]] || fail 'a real delivery must still free the unit'
[[ "$(field issue-597 .dep_wait_delivery)" == null ]] || fail 'a real delivery must clear the marker, or a later cache read parks the unit again'
units '{"units":[{"id":"issue-63","issue":63,"title":"t","task":"t","stage":"implement-pending","branch":"agent/issue-63","dep_wait_delivery":146,"history":[]}]}'
printf '{"states":{"146":{"state":"MERGED","labels":""}}}\n' > "$A/dep-check.cache.json"
DISPATCHED=(); dispatch_pending || :
[[ "$(field issue-63 .dep_wait_delivery)" == null ]] || fail 'dispatch must clear a satisfied marker'
printf '{"states":{}}\n' > "$A/dep-check.cache.json"
fi
if [[ "$landing_dependencies_subcase" == all || "$landing_dependencies_subcase" == release_consistency ]]; then
# Two closed predecessors: releasing one must not block on the other because the refresh skipped it (issue-1271 flipped every tick).
dep_states_saved="$(declare -f dep_states)"
dep_states() { local dep; for dep in "$@"; do printf '%s\tCLOSED\t\tCLOSED\n' "$dep"; done; }
units '{"units":[{"id":"issue-71","issue":71,"title":"t","task":"t","stage":"blocked-external","blocked_on":70,"body_blocked_by":[69,70],"branch":"agent/issue-71","history":[]}]}'
rm -f "$A/dep-check.epoch"; DEP_DELIVERED_CACHE=(); release_dependency_blocks || :
DISPATCHED=(); dispatch_pending || :
[[ "$(field issue-71 .stage)" != blocked-external ]] || fail "a closed second predecessor must not block: $(field issue-71 .blocked_on)"
eval "$dep_states_saved"
# A refill tick reads the ledger too: issue-2095 flipped delivered, blocked, delivered with no worker.
units '{"units":[{"id":"issue-148","issue":148,"stage":"merged","history":[]}]}'
DEP_DELIVERED_CACHE=(); dep_delivered_snapshot
dep_delivered_in_ledger 148 || fail 'the snapshot must name a merged unit'
# awaiting-release is MERGED in the cache, and the release pass frees a unit on it. The dispatch gate reads the same snapshot, so it must agree,
# or it parks the unit again next tick (#4381 on #4879: held and unblocked alternated on 11-13).
printf '{"states":{"4879":{"state":"MERGED","labels":"bug,awaiting-release,focus"}}}\n' > "$A/dep-check.cache.json"
units '{"units":[{"id":"issue-4381","issue":4381,"title":"t","task":"t","stage":"blocked-external","blocked_on":4879,"branch":"agent/issue-4381","history":[]}]}'
DEP_CHECK_SECONDS=600; printf '%s\n' "$NOW_EPOCH" > "$A/dep-check.epoch"; DEP_DELIVERED_CACHE=(); release_dependency_blocks || :; DEP_CHECK_SECONDS=0
[[ "$(field issue-4381 .stage)" == implement-pending ]] || fail "an awaiting-release blocker must free the unit: $(field issue-4381 .stage)"
DEP_DELIVERED_CACHE=(); dep_delivered_snapshot
dep_delivered_in_ledger 4879 || fail 'the dispatch gate must count an awaiting-release blocker as delivered, or release and gate flap'
DEP_CHECK_SECONDS=600; DEP_DELIVERED_CACHE=(); release_dependency_blocks || :; DEP_CHECK_SECONDS=0
[[ "$(field issue-4381 .stage)" == implement-pending ]] || fail "the next tick must leave the freed unit alone: $(field issue-4381 .stage)"
[[ "$(grep -Fc 'unit issue-4381 unblocked: #4879' "$LOG")" == 1 ]] || fail 'the blocker must release the unit once, not on every tick (held/unblocked flap)'
fi
if [[ "$landing_dependencies_subcase" == all || "$landing_dependencies_subcase" == dispatch_marker ]]; then
# Every path that frees a marked unit ends at dispatch: a marked unit starts only after delivery, whatever moved it.
printf '{"states":{"146":{"state":"OPEN","labels":""}}}\n' > "$A/dep-check.cache.json"
for marked in '"stage":"implement-pending","branch":"agent/issue-61"' '"stage":"repair-pending","pr":61,"branch":"agent/issue-61"' '"stage":"review-pending","pr":61,"branch":"agent/issue-61"'; do
  units "{\"units\":[{\"id\":\"issue-61\",\"issue\":61,\"title\":\"t\",\"task\":\"t\",$marked,\"dep_wait_delivery\":146,\"history\":[]}]}"
  DEP_DELIVERED_CACHE=(); DISPATCHED=(); dispatch_pending || :
  [[ "$(field issue-61 .stage)" == blocked-external && -z "${DISPATCHED[*]:-}" ]] \
    || fail "a marked unit must not start before delivery: $marked -> $(field issue-61 .stage) ${DISPATCHED[*]:-}"
done
printf '{"states":{"146":{"state":"OPEN","labels":"roadmap"}}}\n' > "$A/dep-check.cache.json"
set_unit issue-61 '.stage="implement-pending" | del(.blocked_on)'
DISPATCHED=(); dispatch_pending || :
[[ "$(field issue-61 .stage)" == blocked-external ]] || fail "a roadmap label must not clear a marker: $(field issue-61 .stage)"
printf '{"states":{}}\n' > "$A/dep-check.cache.json"
units '{"units":[{"id":"issue-61","issue":61,"title":"t","task":"t","stage":"implement-pending","branch":"agent/issue-61","dep_wait_delivery":146,"history":[]},{"id":"issue-146","issue":146,"stage":"merged","history":[]}]}'
dep_delivered_snapshot
DISPATCHED=(); dispatch_pending || :
[[ "$(field issue-61 .stage)" != blocked-external ]] || fail 'a delivered predecessor must clear the marked unit at dispatch'
fi

if [[ "$landing_dependencies_subcase" == all || "$landing_dependencies_subcase" == arbiter ]]; then
# Advisor step: none ships. Rejections one and two repair as usual; the third goes straight to one arbiter review.
printf 'VERDICT: REQUEST-CHANGES\nF1 totals wrong\nF2 extra edge\n' > "$sup/review-70-T2.md"
CFG_SAVED="$CFG"; CFG="$(jq '.advisor=true' <<<"$CFG")"; ALIVE_PIDS=""; DISPATCHED=(); DISPATCH_PROMPT=""
units '{"units":[{"id":"pr-70","pr":70,"title":"totals","stage":"repair-pending","branch":"agent/issue-70","review_report":"review-70-T2.md","history":[{"stage":"review-request-changes"},{"stage":"repair-delivered"},{"stage":"review-request-changes"}]}]}'
dispatch_pending || :
[[ "${DISPATCHED[0]:-}" == repair:pr-70:* ]] || fail "second rejection did not get a normal repair (${DISPATCHED[*]:-none})"
DISPATCHED=()
set_unit pr-70 '.stage="repair-pending" | .history += [{"stage":"repair-delivered"},{"stage":"review-request-changes"}] | .review_findings=[{"round":1,"report":"a.md","block":"ok","findings":[{"id":"F1","severity":"P1","file":"src/a.ts","line":4,"rule":"Defect","status":"open","summary":"totals wrong"}]},{"round":3,"report":"c.md","block":"ok","findings":[{"id":"F1","severity":"P1","file":"src/b.ts","line":9,"rule":"Defect","status":"inherited","summary":"totals still wrong"}]}]'
dispatch_pending || :; dispatch_pending || :
[[ "$(field pr-70 .stage)" == review && "$(field pr-70 .arbiter)" == true \
  && "${DISPATCHED[0]:-}" == review:pr-70:* && "$DISPATCH_PROMPT" == *'【仲裁评审】'* ]] \
  || fail "third rejection did not dispatch the arbiter review (stage=$(field pr-70 .stage); ${DISPATCHED[*]:-none})"
[[ "$(field pr-70 '.history[-1].decision.decision')" == 'Route to one arbiter review' \
  && "$(field pr-70 '.history[-1].decision.why')" == 'advisor provider unavailable' \
  && "$(field pr-70 '.history[-1].decision.owner')" == scheduler ]] || fail 'missing advisor did not record the arbiter choice'
CFG="$CFG_SAVED"; DISPATCHED=(); DISPATCH_PROMPT=""
fi

)
scheduler_gate_run_case landing_dependencies

scheduler_gate_case_main_gate_cleanup() (
gh_issue_stub="$(declare -f gh)"
main_gate_subcase="${SCHED_TEST_SUBCASE:-all}"
main_gate_prepare_merge_lane() {
  gate_candidates_stub() { printf '%s\n%s\n' "$M3" "$M1"; }
  suites_run_for() { case "$1" in "$M3") jq -cn --arg sha "$1" '{headSha:$sha,status:"in_progress",conclusion:null}';; "$M1") jq -cn --arg sha "$1" '{headSha:$sha,status:"completed",conclusion:"success",databaseId:7}';; esac; }
  gate_eval_sha() { gate_candidates_stub; }
  GH_CHECKS='[{"name":"Pipeline suites","bucket":"pass"}]'; GH_RUNS='[]'
  GH_MERGE_SHA="$M2"; GH_HEAD="$H1"; GH_MERGES=(); GH_RERUNS=(); : > "$GH_MERGES_FILE"
  ROOT="$MAC_AUTOPILOT_ROOT"
  mkdir -p "$ROOT/engine"
  cat > "$ROOT/engine/rule-lane.sh" <<'SH'
#!/usr/bin/env bash
printf 'rule-lane: decision=pass actor=%s touched=0\n' "${ZF_AGENT_NAME:-unit}"
SH
  MAIN_HEAD="$M3"
  git() {
    if [[ " $* " == *" ls-remote "* ]]; then printf '%s\trefs/heads/main\n' "$MAIN_HEAD"
    elif [[ "${1:-}" == -C && "${3:-}" == fetch && ( "${!#}" == refs/pull/*/head || "${!#}" == +refs/pull/*/head:refs/autopi/merge-candidates/* ) ]]; then return 0
    elif [[ "${1:-}" == -C && "${3:-}" == rev-parse && ( "${5:-}" == FETCH_HEAD* || "${5:-}" == refs/autopi/merge-candidates/* ) ]]; then echo "$GH_HEAD"
    else command git "$@"; fi
  }
}
main_gate_prepare_main_suites() {
  main_gate_prepare_merge_lane
  unset -f git suites_run_for
  source <(sed -n '/^main_suites_load() {/,/^}/p;/^suites_run_for() {/,/^}/p' "$script_dir/scheduler.d/merge-prep.sh")
  suites_run_for_snap="$(declare -f suites_run_for)"; eval "${suites_run_for_snap/suites_run_for ()/suites_run_for_cached ()}"
  suites_run_for() { MAIN_SUITES_RUNS_LOADED=false; suites_run_for_cached "$@"; }
  gate_eval_sha() { printf '%s' "$M1"; }
  main_suites_probe() {
    units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-main-suites",pr:86,stage:"ready-to-merge",lane:"pr",approved_sha:$sha,history:[]}]}')"
  }
  GH_CHECKS='[{"name":"Pipeline suites","bucket":"pass"}]'; GH_RUNS='[]'
}
if [[ "$main_gate_subcase" == all || "$main_gate_subcase" == dispatch_slo ]]; then
# 派发顺序：修红 main > 热修回迁 > critical > 环节
units '{"units":[{"id":"a","stage":"repair-pending","history":[]},{"id":"b","stage":"review-pending","critical":true,"history":[]},{"id":"c","stage":"review-pending","hotpatch":true,"critical":true,"history":[]},{"id":"d","stage":"implement-pending","main_red":true,"history":[]},{"id":"e","stage":"review","critical":true,"history":[]}]}'
first_units="$(cat "$UNITS")"
jq -n '{units:[{id:"a",issue:7,stage:"review-pending"},{id:"b",issue:8,stage:"rereview-pending"},{id:"c",stage:"rereview-pending"}]}' > "$UNITS"
[[ "$(DISPATCH_FIRST_ISSUES='[7]' dispatch_order | jq -r .id | tr '\n' ' ')" == "a b c " ]] || fail "a named issue must dispatch first"
[[ "$(DISPATCH_FIRST_ISSUES='[]' dispatch_order | jq -r .id | tr '\n' ' ')" == "b c a " ]] || fail "no named issue must keep the stage order"
[[ "$(DISPATCH_FIRST_ISSUES='[null]' dispatch_order | jq -r .id | tr '\n' ' ')" == "b c a " ]] || fail "a null must not lift units with no issue"
printf '%s\n' "$first_units" > "$UNITS"
legacy_root="$test_env_root/legacy-sort"; mkdir -p "$legacy_root/engine/state"; cp "$ENGINE_ROOT/engine/intake-priority-policy.jq" "$legacy_root/engine/"; printf '{}\n' > "$legacy_root/engine/state/hand-priority.json"; [[ "$(ENGINE_ROOT="$legacy_root" dispatch_order | jq -r .id | tr '\n' ' ')" == "d c b a " ]] || fail "unconfigured dispatch order ignores release priority"
# Nearest the finish goes first: a fresh direct-main implement does not pass a normal repair.
units '{"units":[{"id":"a","stage":"implement-pending","lane":"direct-main","history":[]},{"id":"b","stage":"review-pending","history":[]},{"id":"c","stage":"repair-pending","history":[]},{"id":"d","stage":"rereview-pending","history":[]}]}'
[[ "$(dispatch_order | jq -r .id | tr '\n' ' ')" == "d c b a " ]] || fail "dispatch order is not nearest-the-finish first: $(dispatch_order | jq -r .id | tr '\n' ' ')"
bash "$script_dir/scheduler-gates-dispatch-priority.test.sh"
# supervisor 裁决进评审提示；没有前置号的 blocked-external 单元交 supervisor
[[ "$(supervisor_rule '{"note":"CTO: #2535 is an epic"}')" == *"supervisor 裁决"*"#2535 is an epic"* && -z "$(supervisor_rule '{"note":"waiting"}')" ]] || fail 'supervisor ruling not passed to the worker prompt'
r="$(supervisor_rule '{"note":"CTO: last scoped repair","cto_rulings":["#2535 is an epic, not a predecessor"]}')"
[[ "$r" == *"last scoped repair"* && "$r" == *"#2535 is an epic"* ]] || fail 'an earlier CTO ruling was lost when the note changed'
units '{"units":[{"id":"issue-77","issue":77,"stage":"blocked-external","history":[]}]}'
release_dependency_blocks || :
[[ "$(field issue-77 .stage)" == supervisor-review ]] || fail 'blocked unit without a predecessor stayed parked forever'

# founder-test 是维护者提的 issue：收单且排在最前（issue-pipeline.md 队列顺序）
gh() {
  case "$1 $2" in
    "api graphql") jq -cn '{data:{repository:{i4:{blockedBy:{nodes:[]},subIssues:{totalCount:0,nodes:[]},subIssuesSummary:{total:0,completed:0}},i5:{blockedBy:{nodes:[]},subIssues:{totalCount:0,nodes:[]},subIssuesSummary:{total:0,completed:0}},i6:{blockedBy:{nodes:[]},subIssues:{totalCount:0,nodes:[]},subIssuesSummary:{total:0,completed:0}}}}}' ;;
    "api "*) jq -cn --arg url "$2" 'if ($url | contains("labels=ready-for-agent")) then [{number:5,title:"top",labels:[{name:"ready-for-agent"},{name:"priority:top"}]},{number:6,title:"mine",labels:[{name:"ready-for-agent"},{name:"founder-test"}]},{number:4,title:"hot",labels:[{name:"ready-for-agent"},{name:"hotfix"}]}] | map(. + {state:"open",created_at:"2026-10-29T00:00:00Z",updated_at:"2026-10-29T00:00:00Z",user:{login:"fixture"}}) else [] end' ;;
    "issue list") [[ "$*" == *ready-for-agent* ]] && echo '[{"number":5,"title":"top","labels":[{"name":"ready-for-agent"},{"name":"priority:top"}]},{"number":6,"title":"mine","labels":[{"name":"ready-for-agent"},{"name":"founder-test"}]},{"number":4,"title":"hot","labels":[{"name":"ready-for-agent"},{"name":"hotfix"}]}]' || echo '[]' ;;
  esac
}
[[ "$(intake_candidates | cut -f1 | tr '\n' ' ')" == "6 5 " ]] || fail "founder-test not taken first or hotfix taken: $(intake_candidates | cut -f1 | tr '\n' ' ')"
eval "$gh_issue_stub"

# 环节 SLO：待合并超 120 分钟报一次，不重复报；未超预算的不报
NOW_SAVED="$NOW_EPOCH"; NOW_EPOCH=1577847600
: > "$A/alerts/slo.md"
units '{"units":[{"id":"pr-95","pr":95,"stage":"ready-to-merge","history":[{"stage":"review-approve","at":"2020-01-01T00:00:00Z"}]},{"id":"pr-96","pr":96,"stage":"review-pending","history":[{"stage":"x","at":"2020-01-01T02:50:00Z"}]}]}'
stage_slo_watch; stage_slo_watch
[[ "$(grep -c 'SLO-BREACH unit=pr-95 stage=ready-to-merge waiting 180min' "$A/alerts/slo.md")" == 1 && "$(grep -c pr-96 "$A/alerts/slo.md")" == 0 ]] || fail "stage SLO breach not reported exactly once: $(cat "$A/alerts/slo.md")"
NOW_EPOCH="$NOW_SAVED"

# 复审报告被写成 review-N-<TAG>.md（丢了 -r-）：认领它，不当无产出死亡（pr-3972）
units '{"units":[{"id":"pr-72","pr":72,"stage":"rereview","history":[]}]}'
printf 'VERDICT: APPROVE\n' > "$sup/review-72-T9.md"; rm -f "$sup/review-72-r-T9.md"
jq -n --arg sha "$H1" '{workers:[{pid:7272,unit:"pr-72",type:"rereview",log:"r72.log",report:"review-72-r-T9.md",sha:$sha,pr_head:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-72 .stage)" == ready-to-merge && -s "$sup/review-72-r-T9.md" ]] || fail "misnamed rereview report was treated as no output ($(field pr-72 .stage))"
# 正常结束但没写报告文件：用日志里 tokens used 之后的最终回复当报告，不当无产出死亡（issue-2593）
units '{"units":[{"id":"pr-73","pr":73,"stage":"rereview","history":[]}]}'
rm -f "$sup/review-73-r-T9.md"; printf 'codex\nworking\ntokens used\n1,234\nVERDICT: APPROVE\n' > "$sup/r73.log"
jq -n --arg sha "$H1" '{workers:[{pid:7373,unit:"pr-73",type:"rereview",log:"r73.log",report:"review-73-r-T9.md",sha:$sha,pr_head:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-73 .stage)" == ready-to-merge && "$(cat "$sup/review-73-r-T9.md")" == 'VERDICT: APPROVE' ]] || fail "final message not recovered as the report ($(field pr-73 .stage))"
# 转人工的旧修 main 单元不挡新的红
recovery_home="${AGENT_HOME:-${HOME:-}/.zenoforge}"
mkdir -p "$recovery_home/main-red"
jq -cn --arg sha "$M3" \
  '{red_sha:$sha,red_workflow:"pipeline-suites.yml",status:"bisecting"}' \
  > "$recovery_home/main-red/$M3.json"
units '{"units":[]}'
open_main_red_unit "$M3" 41 1 || :
[[ "$(jq '.units | length' "$UNITS")" == 0 ]] || fail 'bisect-owned Pipeline suites red opened a duplicate repair worker'
rm -f "$recovery_home/main-red/$M3.json"
units "{\"units\":[{\"id\":\"main-red-old\",\"main_red\":true,\"stage\":\"supervisor-review\",\"history\":[]}]}"
open_main_red_unit "$M3" 41 1 || :
[[ "$(field main-red-old .stage)" == closed && "$(field "main-red-${M3:0:9}" .stage)" == implement-pending ]] || fail 'a parked main-red unit blocked the new red main'

fi
if [[ "$main_gate_subcase" == all || "$main_gate_subcase" == gate_candidates ]]; then
# ---------- 门禁：新 [skip ci] 直落提交的 run 还在跑时，用链上最新已完成的裁决 ----------
main_gate_prepare_merge_lane
units "{\"units\":[{\"id\":\"pr-85\",\"pr\":85,\"stage\":\"ready-to-merge\",\"lane\":\"pr\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
GH_MERGES=(); GH_MERGE_SHA="$M2"; MAIN_HEAD="$M3"; : > "$GH_MERGES_FILE"
git() {
  if [[ " $* " == *" ls-remote "* ]]; then printf '%s\trefs/heads/main\n' "$MAIN_HEAD"
  elif [[ "${1:-}" == -C && "${3:-}" == fetch && ( "${!#}" == refs/pull/*/head || "${!#}" == +refs/pull/*/head:refs/autopi/merge-candidates/* ) ]]; then return 0
  elif [[ "${1:-}" == -C && "${3:-}" == rev-parse && ( "${5:-}" == FETCH_HEAD* || "${5:-}" == refs/autopi/merge-candidates/* ) ]]; then echo "$GH_HEAD"
  else command git "$@"; fi
}
run_merge_lane || :
[[ "$(cat "$GH_MERGES_FILE")" == *"pr merge 85"* ]] || fail "gate waited on an in-progress run instead of the newest completed verdict (calls=$(cat "$GH_MERGES_FILE"); stage=$(field pr-85 .stage); log=$(tail -n 12 "$LOG"))"
suites_run_for() { case "$1" in "$M3") jq -cn --arg sha "$1" '{headSha:$sha,status:"completed",conclusion:"cancelled",databaseId:8}';; "$M1") jq -cn --arg sha "$1" '{headSha:$sha,status:"completed",conclusion:"success",databaseId:7}';; esac; }
units "{\"units\":[{\"id\":\"pr-85\",\"pr\":85,\"stage\":\"ready-to-merge\",\"lane\":\"pr\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
GH_MERGES=(); : > "$GH_MERGES_FILE"
run_merge_lane || :
[[ "$(cat "$GH_MERGES_FILE")" == *"pr merge 85"* ]] || fail 'a cancelled (superseded) run held the gate instead of the next verdict down the chain'
# main 套件未出结论（不是红）：流水线 PR 照合、合并后验证（不再以全绿当全局锁）；main 红时都等
fi
if [[ "$main_gate_subcase" == all || "$main_gate_subcase" == main_observations ]]; then
main_gate_prepare_merge_lane
suites_run_for() { [[ "$1" == "$M3" ]] && jq -cn --arg sha "$1" '{headSha:$sha,status:"in_progress",conclusion:null,databaseId:9,attempt:1}'; }; gate_eval_sha() { printf '%s\n' "$M3"; }
GH_CHECKS='[{"name":"Pipeline suites","bucket":"pass"}]'
units "{\"units\":[{\"id\":\"pr-86\",\"pr\":86,\"stage\":\"ready-to-merge\",\"lane\":\"pr\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
GH_MERGES=(); : > "$GH_MERGES_FILE"; run_merge_lane || :
[[ "$(cat "$GH_MERGES_FILE")" == *"pr merge 86"* ]] || fail 'pipeline PR waited on pending (not red) main suites'
# A [skip ci] head has no run on a push-triggered gate: the running run behind it is the observation.
(
  suites_run_for() { case "$1" in "$M1") jq -cn --arg sha "$1" '{headSha:$sha,status:"in_progress",conclusion:null,databaseId:10,attempt:1}';; esac; }
  gate_eval_sha() { printf '%s\n%s\n' "$M3" "$M1"; }
  units "{\"units\":[{\"id\":\"pr-86\",\"pr\":86,\"stage\":\"ready-to-merge\",\"lane\":\"pr\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
  GH_MERGES=(); : > "$GH_MERGES_FILE"; run_merge_lane || :
  [[ "$(cat "$GH_MERGES_FILE")" == *"pr merge 86"* ]] || fail 'a [skip ci] head with no run held the lane over a running candidate'
  # No candidate has a run: there is no CI observation at all, so the lane stays held.
  suites_run_for() { :; }
  units "{\"units\":[{\"id\":\"pr-86\",\"pr\":86,\"stage\":\"ready-to-merge\",\"lane\":\"pr\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
  GH_MERGES=(); : > "$GH_MERGES_FILE"; run_merge_lane || :
  [[ ! -s "$GH_MERGES_FILE" ]] || fail 'pipeline PR merged with no CI observation on any gate candidate'
) || exit 1
# A draft waits for a CI slot only with an approval: no approval can ever win a slot, so it returns to review.
(
  suites_run_for() { case "$1" in "$M1") jq -cn --arg sha "$1" '{headSha:$sha,status:"in_progress",conclusion:null,databaseId:10,attempt:1}';; esac; }
  gate_eval_sha() { printf '%s\n%s\n' "$M3" "$M1"; }
  tick_prs() { jq -cn --arg h "$H1" '[{number:86,isDraft:true,headRefOid:$h,mergeable:"MERGEABLE",headRefName:"agent/issue-86",statusCheckRollup:[]}]'; }
  units '{"units":[{"id":"issue-86","issue":86,"pr":86,"stage":"ready-to-merge","lane":"pr","gated":true,"history":[]}]}'
  GH_MERGES=(); : > "$GH_MERGES_FILE"; run_merge_lane || :
  [[ "$(field issue-86 .stage)" == rereview-pending && ! -s "$GH_MERGES_FILE" ]] || fail 'a draft with no approval kept waiting for a CI slot it can never get'
  units "{\"units\":[{\"id\":\"issue-86\",\"issue\":86,\"pr\":86,\"stage\":\"ready-to-merge\",\"lane\":\"pr\",\"gated\":true,\"approved_sha\":\"$H1\",\"history\":[]}]}"
  GH_MERGES=(); : > "$GH_MERGES_FILE"; run_merge_lane || :
  [[ "$(field issue-86 .stage)" == ready-to-merge && ! -s "$GH_MERGES_FILE" ]] || fail 'an approved draft must keep waiting for its CI slot'
) || exit 1
fi
if [[ "$main_gate_subcase" == all || "$main_gate_subcase" == merge_retirement ]]; then
main_gate_prepare_merge_lane
# A process died after GitHub merged the PR but before the ledger write: the next tick retires the ready row.
(
  eval "$(declare -f gh | sed '1s/^gh /gh_before_kill /')"
  units "{\"units\":[{\"id\":\"issue-86\",\"issue\":86,\"pr\":86,\"stage\":\"ready-to-merge\",\"lane\":\"pr\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
  [[ "$(field issue-86 .stage)" == ready-to-merge ]] || fail 'the interrupted-merge fixture did not preserve the ready row'
  gh() { if [[ "$1 $2" == "pr view" ]]; then echo "$M2"; else gh_before_kill "$@"; fi; }
  tick_prs() { printf '[]'; }; pr_view() { echo MERGED; }
  scheduler_issue_state() { printf '{"state":"concluded","run":{"outcome":"pr-open"}}'; }
  concluded="$A/concluded"; : > "$concluded"
  scheduler_conclude_merged_pr() { echo "$1 $2" >> "$concluded"; (( $(wc -l < "$concluded") > 1 )); }
  retire_landed_pr_units
  [[ "$(field issue-86 .stage)" == merged && "$(field issue-86 .awaiting_release_pending)" == 86 && "$(field issue-86 .merge_sha)" == "$M2" ]] \
    || fail 'a refused awaiting-release write lost its pending mark'
  retire_landed_pr_units
  [[ "$(field issue-86 '.awaiting_release_pending // "none"')" == none && "$(wc -l < "$concluded")" == 2 ]] \
    || fail 'the killed merge never reached awaiting-release'
  units "{\"units\":[{\"id\":\"issue-87\",\"issue\":87,\"pr\":87,\"stage\":\"merged\",\"awaiting_release_pending\":87,\"awaiting_release_tries\":4,\"history\":[]}]}"
  scheduler_conclude_merged_pr() { return 1; }; : > "$A/alerts/merge.md"
  retire_landed_pr_units
  [[ "$(field issue-87 '.awaiting_release_pending // "none"')" == none ]] && grep -q 'retries exhausted for issue #87' "$A/alerts/merge.md" \
    || fail 'a permanently refused write must stop retrying and alert'
  units "{\"units\":[{\"id\":\"issue-87\",\"issue\":87,\"pr\":87,\"stage\":\"merged\",\"awaiting_release_pending\":87,\"history\":[]}]}"
  scheduler_issue_state() { return 1; }
  retire_landed_pr_units
  [[ "$(field issue-87 .awaiting_release_pending)" == 87 && "$(field issue-87 '.awaiting_release_tries // 0')" == 0 ]] \
    || fail 'a busy issue state must not spend a retry'
  scheduler_issue_state() { printf '{"state":"awaiting-release"}'; }
  units "{\"units\":[{\"id\":\"issue-88\",\"issue\":88,\"pr\":88,\"stage\":\"merged\",\"awaiting_release_pending\":88,\"history\":[]}]}"
  scheduler_conclude_merged_pr() { fail 'an issue already in awaiting-release must not conclude twice'; }
  retire_landed_pr_units
  [[ "$(field issue-88 '.awaiting_release_pending // "none"')" == none ]] || fail 'a concluded issue kept its pending mark'
  for past in concluded released on-hold; do
    scheduler_issue_state() { printf '{"state":"%s","run":{"outcome":"deployed"}}' "$past"; }
    units "{\"units\":[{\"id\":\"issue-89\",\"issue\":89,\"pr\":89,\"stage\":\"merged\",\"awaiting_release_pending\":89,\"history\":[]}]}"
    retire_landed_pr_units
    [[ "$(field issue-89 '.awaiting_release_pending // "none"')" == none ]] || fail "a $past issue kept its pending mark"
  done
  grep -q 'not written for on-hold issue #89' "$A/alerts/merge.md" || fail 'an on-hold issue left no alert'
  scheduler_issue_state() { printf '{"state":"on-hold"}'; }
  units "{\"units\":[{\"id\":\"issue-90\",\"issue\":90,\"pr\":90,\"stage\":\"parked\",\"approved_sha\":\"$H1\",\"history\":[]},{\"id\":\"issue-91\",\"issue\":91,\"pr\":91,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"supervisor_owned\":true,\"history\":[]},{\"id\":\"issue-92\",\"issue\":92,\"pr\":92,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"hotpatch\":true,\"history\":[]}]}"
  retire_landed_pr_units
  [[ "$(field issue-90 .stage)" == merged && "$(field issue-90 '.awaiting_release_pending // "none"')" == none \
    && "$(field issue-91 '.awaiting_release_pending // "none"')" == none \
    && "$(field issue-92 '.awaiting_release_pending // "none"')" == none ]] || fail 'a unit outside the lane must not get a pending mark'
) || exit 1
suites_run_for() { [[ "$1" == "$M3" ]] && jq -cn --arg sha "$1" '{headSha:$sha,status:"completed",conclusion:"failure",databaseId:9,attempt:1}'; }
units "{\"units\":[{\"id\":\"pr-86\",\"pr\":86,\"stage\":\"ready-to-merge\",\"lane\":\"pr\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
echo '{"'"$M3"'":"x"}' > "$A/gate-net-rerun.json"; omr_saved="$(declare -f open_main_red_unit)"; open_main_red_unit() { :; }
GH_MERGES=(); : > "$GH_MERGES_FILE"; run_merge_lane || :
[[ ! -s "$GH_MERGES_FILE" ]] || fail 'pipeline PR merged while main suites were red'
eval "$omr_saved"; rm -f "$A/gate-net-rerun.json"
suites_run_for() { [[ "$1" == "$M3" ]] && jq -cn --arg sha "$1" '{headSha:$sha,status:"in_progress",conclusion:null,databaseId:9,attempt:1}'; }
units "{\"units\":[{\"id\":\"pr-86\",\"pr\":86,\"stage\":\"ready-to-merge\",\"lane\":\"pr\",\"hotpatch\":true,\"approved_sha\":\"$H1\",\"history\":[]}]}"
GH_MERGES=(); : > "$GH_MERGES_FILE"; run_merge_lane || :
[[ "$(cat "$GH_MERGES_FILE")" == *"pr merge 86"* ]] || fail 'hot patch waited on pending (not red) main suites'
suites_run_for() { [[ "$1" == "$M3" ]] && jq -cn --arg sha "$1" '{headSha:$sha,status:"completed",conclusion:"failure",databaseId:9,attempt:1}'; }
echo '{}' > "$A/gate-net-rerun.json"; jq --arg s "$M3" '.[$s]="x"' "$A/gate-net-rerun.json" > "$A/g.tmp" && mv "$A/g.tmp" "$A/gate-net-rerun.json"
units "{\"units\":[{\"id\":\"pr-86\",\"pr\":86,\"stage\":\"ready-to-merge\",\"lane\":\"pr\",\"hotpatch\":true,\"approved_sha\":\"$H1\",\"history\":[]}]}"
GH_MERGES=(); : > "$GH_MERGES_FILE"; run_merge_lane || :
[[ ! -s "$GH_MERGES_FILE" ]] || fail 'hot patch merged onto red main suites'
# pending 是已识别的执行状态，不是 API 空值/损坏输出的通行证；产品车道仍只看自身 PR CI。
(
  suites_run_for() { printf '%s\n' "$pending_observation"; }
  GH_CHECKS='[{"name":"Pipeline suites","bucket":"pass"}]'
  gate_eval_sha() { printf '%s\n' "$M3"; }
  for pending_status in queued in_progress waiting pending requested; do
    pending_observation="$(jq -cn --arg sha "$M3" --arg status "$pending_status" '{headSha:$sha,status:$status,conclusion:null,databaseId:19,attempt:1}')"
    units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-86",pr:86,stage:"ready-to-merge",lane:"pr",approved_sha:$sha,history:[]}]}')"
    GH_MERGES=(); : > "$GH_MERGES_FILE"; run_merge_lane || :
    [[ "$(cat "$GH_MERGES_FILE")" == *"pr merge 86"* ]] || fail "valid $pending_status main observation blocked a pipeline PR"
  done
  for invalid_observation in missing malformed wrong-sha missing-run boolean-conclusion nonempty-conclusion unknown-status infra; do
    pending_observation="$(jq -cn --arg sha "$M3" '{headSha:$sha,status:"queued",conclusion:null,databaseId:19,attempt:1}')"
    case "$invalid_observation" in
      missing) pending_observation='' ;;
      malformed) pending_observation='{' ;;
      wrong-sha) pending_observation="$(jq --arg sha "$M1" '.headSha=$sha' <<<"$pending_observation")" ;;
      missing-run) pending_observation="$(jq 'del(.databaseId)' <<<"$pending_observation")" ;;
      boolean-conclusion) pending_observation="$(jq '.conclusion=false' <<<"$pending_observation")" ;;
      nonempty-conclusion) pending_observation="$(jq '.conclusion="failure"' <<<"$pending_observation")" ;;
      unknown-status) pending_observation="$(jq '.status="unavailable"' <<<"$pending_observation")" ;;
      infra) pending_observation="$(jq '.status="completed" | .conclusion="failure"' <<<"$pending_observation")"; GH_LOG='fatal: gnutls connection reset'; rm -f "$A/gate-net-rerun.json" ;;
    esac
    units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-86",pr:86,stage:"ready-to-merge",lane:"pr",approved_sha:$sha,history:[]}]}')"
    GH_MERGES=(); : > "$GH_MERGES_FILE"; run_merge_lane || :
    [[ ! -s "$GH_MERGES_FILE" && "$(field pr-86 .stage)" == ready-to-merge ]] || fail "$invalid_observation main observation opened the pipeline lane"
  done
  pending_observation=''; GH_CHECKS='[{"name":"ci","bucket":"pass"}]'
  units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-86",pr:86,stage:"ready-to-merge",lane:"pr",approved_sha:$sha,history:[]}]}')"
  GH_MERGES=(); : > "$GH_MERGES_FILE"; run_merge_lane || :
  [[ "$(cat "$GH_MERGES_FILE")" == *"pr merge 86"* && "$(field pr-86 .stage)" == merged ]] || fail 'missing pipeline observation blocked a green product PR'
)
fi
if [[ "$main_gate_subcase" == all || "$main_gate_subcase" == main_suite_retries ]]; then
main_gate_prepare_main_suites
# main suites 首红先重跑；CLI 未确认先保留，服务端更高 attempt 能完成对账
GH_RUNS="[{\"headSha\":\"$M1\",\"conclusion\":\"failure\",\"status\":\"completed\",\"createdAt\":\"t\",\"attempt\":1,\"databaseId\":31}]"
GH_LOG='[pipeline suites] FAILED suite=engine/x.test.sh exit_code=1 first_error=not ok 2 - boom'
main_suites_probe
GH_RERUNS=(); GH_RERUN_FAIL=1; rm -f "$A/gate-net-rerun.json"
run_merge_lane || :; run_merge_lane || :
[[ "$(jq '[.units[] | select(.main_red == true)] | length' "$UNITS")" == 0 && "$(field pr-main-suites .stage)" == ready-to-merge && ${#GH_RERUNS[@]} == 1 ]] \
  || fail "same red or unconfirmed rerun request opened main-red or spent another retry (units=$(jq -c '.units|map(.id)' "$UNITS"), reruns=${GH_RERUNS[*]:-none}, reservation=$(cat "$A/gate-net-rerun.json" 2>/dev/null))"
GH_RUNS="$(jq '.[0].attempt=2' <<<"$GH_RUNS")"
run_merge_lane || :; run_merge_lane || :
GH_RERUN_FAIL=0
grep -Fq 'run view 31 --attempt 2 --log-failed' "$fixture/run-view.calls" || fail 'code failure logs were not bound to the observed attempt'
[[ "$(jq -r '[.units[] | select(.main_red == true) | .id] | join(",")' "$UNITS")" == "main-red-${M1:0:9}" ]] || fail "red main did not open exactly one fix unit: $(jq -c '[.units[].id]' "$UNITS")"
[[ "$(field "main-red-${M1:0:9}" .task)" == *"x.test.sh"* && "$(field "main-red-${M1:0:9}" .lane)" == pr ]] || fail 'main-red unit lacks the failing suite or PR lane'
# 未知 attempt / 旧预算没有执行身份 / 不同 run 都不证明同一执行已经重跑失败。
for unavailable in missing-attempt legacy-reservation different-run; do
  main_suites_probe; GH_RERUNS=(); rm -f "$A/gate-net-rerun.json"
  GH_RUNS="$(jq '.[0].attempt=1 | .[0].databaseId=31' <<<"$GH_RUNS")"
  case "$unavailable" in
    missing-attempt) GH_RUNS="$(jq '.[0] |= del(.attempt)' <<<"$GH_RUNS")" ;;
    legacy-reservation) jq -n --arg sha "$M1" '{($sha):"2026-10-20T00:00:00Z"}' > "$A/gate-net-rerun.json" ;;
    different-run)
      run_merge_lane || :
      GH_RUNS="$(jq '.[0].databaseId=311 | .[0].attempt=2' <<<"$GH_RUNS")" ;;
  esac
  run_merge_lane || :; run_merge_lane || :
  [[ "$(jq '[.units[] | select(.main_red == true)] | length' "$UNITS")" == 0 && "$(field pr-main-suites .stage)" == ready-to-merge ]] \
    || fail "$unavailable opened main-red without a later attempt of the reserved run"
  expected_reruns=0; [[ "$unavailable" != different-run ]] || expected_reruns=1
  [[ ${#GH_RERUNS[@]} == "$expected_reruns" ]] || fail "$unavailable reset the retry budget"
done
# 只有 suite 超时的失败是 CI 负载：门禁重跑，不开修 main 单元；合并后验证重跑，不回退产品 PR
timeout_log='[pipeline suites] FAILED suite=engine/land-queue.test.sh exit_code=137 first_error=suite engine/land-queue.test.sh timed out after 492s'
suites_timeout_only "$timeout_log" || fail 'timeout-only suite failure not classified as infra'
! suites_timeout_only "$timeout_log
not ok 2 - real" || fail 'a real test failure was classified as a timeout'
GH_LOG="$timeout_log"; GH_RERUNS=(); rm -f "$A/gate-net-rerun.json"
GH_RUNS="[{\"headSha\":\"$M2\",\"conclusion\":\"failure\",\"status\":\"completed\",\"createdAt\":\"t\",\"attempt\":1,\"databaseId\":32}]"
gate_eval_sha() { printf '%s' "$M2"; }
main_suites_probe
run_merge_lane || :
[[ "${GH_RERUNS[*]:-}" == *"rerun 32 --failed"* && "$(jq '[.units[] | select(.main_red == true)] | length' "$UNITS")" == 0 ]] || fail 'timeout-only red main was not rerun (or opened a fix unit)'
GH_RUNS="$(jq '.[0].attempt=2' <<<"$GH_RUNS")"; run_merge_lane || :
[[ ${#GH_RERUNS[@]} == 1 && "$(jq '[.units[] | select(.main_red == true)] | length' "$UNITS")" == 0 && "$(field pr-main-suites .stage)" == ready-to-merge ]] \
  || fail 'second timeout attempt became a code verdict or reset the retry budget'
fi
if [[ "$main_gate_subcase" == all || "$main_gate_subcase" == main_suite_conflicts ]]; then
main_gate_prepare_main_suites
unset GH_CHECKS
GH_RUNS="$(jq '.[0].attempt=1' <<<"$GH_RUNS")"
gate_eval_sha() { printf '%s' "$M1"; }
GH_RERUNS=()
GH_LOG=""
GH_RUNS="[{\"headSha\":\"$M1\",\"conclusion\":\"success\",\"status\":\"completed\",\"createdAt\":\"t\",\"databaseId\":7}]"
# 合并失败因冲突 → repair（以前每拍空试）；落后 main 的红 → update-branch，不在旧 base 重跑
MAIN_HEAD="$M1"; git() {
  if [[ " $* " == *" ls-remote "* ]]; then printf '%s\trefs/heads/main\n' "$MAIN_HEAD"
  elif [[ "${1:-}" == -C && "${3:-}" == fetch && ( "${!#}" == refs/pull/*/head || "${!#}" == +refs/pull/*/head:refs/autopi/merge-candidates/* ) ]]; then return 0
  elif [[ "${1:-}" == -C && "${3:-}" == rev-parse && ( "${5:-}" == FETCH_HEAD* || "${5:-}" == refs/autopi/merge-candidates/* ) ]]; then echo "$GH_HEAD"
  else command git "$@"; fi
}
gh_conf_stub="$(declare -f gh)"
gh() {
  case "$1 $2" in
    "pr merge") return 1 ;;
    "pr update-branch") GH_UPDATES+=("$*") ;;
    "api -X") GH_UPDATES+=("$*") ;;
    "pr view") [[ "${5:-}" == mergeable ]] && { echo "$GH_MERGEABLE"; return; }; eval "${gh_conf_stub/gh ()/gh_c ()}"; gh_c "$@" ;;
    *) eval "${gh_conf_stub/gh ()/gh_c ()}"; gh_c "$@" ;;
  esac
}
GH_MERGEABLE=CONFLICTING; GH_UPDATES=()
gh_conf_pr_table_saved="${GH_PR_TABLE:-}"
GH_PR_TABLE="$fixture/mergeable-state.json"; echo '[]' > "$GH_PR_TABLE"; gh_pr_open 15 "$H1" false CONFLICTING fix/x; reset_gate_fixture_reads
units "{\"units\":[{\"id\":\"pr-15\",\"pr\":15,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
run_merge_lane || :
[[ "$(field pr-15 .stage)" == repair-pending && "$(field pr-15 .repair_hint)" == *"Rebase this PR branch onto origin/main"* ]] || fail 'conflicting PR not sent to repair'
pr_behind_main() { return 0; }
GH_MERGEABLE=MERGEABLE; GH_CHECKS='[{"name":"suites","bucket":"fail"}]'
echo '[]' > "$GH_PR_TABLE"; gh_pr_open 16 "$H1" false MERGEABLE fix/x '[{"name":"suites","status":"completed","conclusion":"failure"}]'; reset_gate_fixture_reads
units "{\"units\":[{\"id\":\"pr-16\",\"pr\":16,\"stage\":\"ready-to-merge\",\"approved_sha\":\"$H1\",\"history\":[]}]}"
run_merge_lane || :
[[ "${GH_UPDATES[*]:-}" == *"pulls/16/update-branch"*"expected_head_sha=$H1"* && "$(field pr-16 .stage)" == ready-to-merge && "$(field pr-16 '.history[-1].stage')" == ci-red-behind-main-update ]] || fail 'red PR on a stale base was not updated from main'
unset GH_CHECKS; unset -f git pr_behind_main; eval "$gh_conf_stub"
if [[ -n "$gh_conf_pr_table_saved" ]]; then GH_PR_TABLE="$gh_conf_pr_table_saved"; else unset GH_PR_TABLE; fi
reset_gate_fixture_reads
source <(sed -n '/^pr_behind_main() {/,/^}/p' "$script_dir/scheduler.d/merge-prep.sh")
# update-branch 的干净合并沿用批准；夹带改动的合并不沿用
ac="$fixture/carry"; rm -rf "$ac"; command git init -q -b main "$ac/src"
command git -C "$ac/src" commit -q --allow-empty -m m0
command git -C "$ac/src" checkout -q -b topic; echo a > "$ac/src/a"; command git -C "$ac/src" add a; command git -C "$ac/src" commit -q -m a1
ac_ok="$(command git -C "$ac/src" rev-parse HEAD)"
command git -C "$ac/src" checkout -q main; echo m > "$ac/src/m"; command git -C "$ac/src" add m; command git -C "$ac/src" commit -q -m m1
command git -C "$ac/src" checkout -q topic; command git -C "$ac/src" merge -q --no-edit main
ac_merge="$(command git -C "$ac/src" rev-parse HEAD)"
echo evil > "$ac/src/e"; command git -C "$ac/src" add e; command git -C "$ac/src" commit -q --amend --no-edit
ac_evil="$(command git -C "$ac/src" rev-parse HEAD)"
command git clone -q --bare "$ac/src" "$ac/remote.git"; command git clone -q "$ac/remote.git" "$ac/root"
command git -C "$ac/remote.git" update-ref refs/pull/16/head "$ac_merge"
( ROOT="$ac/root"; approval_carries 16 "$ac_ok" "$ac_merge" ) || fail 'clean update-branch merge did not carry the approval'
command git -C "$ac/remote.git" update-ref refs/pull/16/head "$ac_evil"
! ( ROOT="$ac/root"; approval_carries 16 "$ac_ok" "$ac_evil" ) || fail 'merge with extra changes carried the approval'
# main 在本地 origin/main 之后又前进（update-branch 合的是 GitHub 最新 main）：仍沿用批准。
command git -C "$ac/src" checkout -q main; echo m2 > "$ac/src/m2"; command git -C "$ac/src" add m2; command git -C "$ac/src" commit -q -m m2
command git -C "$ac/src" checkout -q -b topic2 "$ac_ok"; command git -C "$ac/src" merge -q --no-edit main
ac_merge2="$(command git -C "$ac/src" rev-parse HEAD)"
command git -C "$ac/src" push -q "$ac/remote.git" main topic2
command git -C "$ac/remote.git" update-ref refs/pull/16/head "$ac_merge2"
( ROOT="$ac/root"; approval_carries 16 "$ac_ok" "$ac_merge2" ) || fail 'a clean merge of a main newer than the local origin/main did not carry the approval'

NOW_EPOCH=100000

fi
if [[ "$main_gate_subcase" == all || "$main_gate_subcase" == blocked_cleanup ]]; then
# ---------- BLOCK 只在 head 变或 main 推进（各一次）时重派 ----------
GH_HEAD="$H1"; MAIN_HEAD="$M1"
units "{\"units\":[{\"id\":\"pr-30\",\"pr\":30,\"stage\":\"blocked-external\",\"reviewed_sha\":\"$H1\",\"blocked_main_sha\":\"$M1\",\"history\":[]}]}"
retry_blocked_units || :
[[ "$(field pr-30 .stage)" == blocked-external ]] || fail 'BLOCK re-dispatched with nothing changed'
MAIN_HEAD="$M2"; retry_blocked_units || :
[[ "$(field pr-30 .stage)" == review-pending ]] || fail 'BLOCK not retried once after main moved'
jq '(.units[0].stage)="blocked-external"' "$UNITS" > "$UNITS.t" && mv "$UNITS.t" "$UNITS"
MAIN_HEAD="$M3"; retry_blocked_units || :
[[ "$(field pr-30 .stage)" == blocked-external ]] || fail 'BLOCK retried more than once for main movement'
GH_HEAD="$H2"; retry_blocked_units || :
[[ "$(field pr-30 .stage)" == rereview-pending ]] || fail 'BLOCK not retried after head moved'
unset -f git gate_eval_sha
source <(sed -n '/^gate_eval_sha() {/,/^}/p' "$script_dir/scheduler.d/merge-prep.sh")
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

# ---------- 门禁评估点跳过 [skip ci] 提交；分支清理只删 [gone]；隔离 clone ----------
remote="$fixture/remote.git"; ROOT="$fixture/root"
command git init -q --bare "$remote"
command git init -q -b main "$ROOT"
command git -C "$ROOT" config user.email t@example.invalid; command git -C "$ROOT" config user.name t
command git -C "$ROOT" commit -q --allow-empty -m 'feat: real change'
real_sha="$(command git -C "$ROOT" rev-parse HEAD)"
command git -C "$ROOT" commit -q --allow-empty -m '[skip ci] docs: handoff'
command git -C "$ROOT" remote add origin "$remote"
command git -C "$ROOT" push -q origin main
command git -C "$ROOT" fetch -q origin
skip_sha="$(command git -C "$ROOT" rev-parse HEAD)"
[[ "$(gate_eval_sha | tr '\n' ' ')" == "$skip_sha $real_sha " ]] || fail 'gate candidates must run from HEAD back to the first non-[skip ci] commit'

command git -C "$ROOT" branch agent/pushed && command git -C "$ROOT" push -q -u origin agent/pushed 2>/dev/null
command git -C "$ROOT" branch agent/local-only
command git -C "$remote" branch -D agent/pushed >/dev/null
rm -f "$A/.branch-gc"
AP_TMPDIR="$fixture/ap-tmp"; mkdir -p "$AP_TMPDIR/stale-test/pg" "$AP_TMPDIR/live-test"
touch -d '-2 days' "$AP_TMPDIR/stale-test" # A fresh cleanup tick must work even when the suite has outlived the tick deadline.
( SECONDS=1680; SECONDS=0 AUTOPI_TICK_LIMIT_SECONDS=1800 AP_SYSTEM_TMP="$fixture/sys-tmp" AP_SYSTEM_TMP_FS=ext4 cleanup_tick ) || :
! command git -C "$ROOT" rev-parse -q --verify refs/heads/agent/pushed >/dev/null || fail 'branch with a gone upstream was kept'
command git -C "$ROOT" rev-parse -q --verify refs/heads/agent/local-only >/dev/null || fail 'never-pushed local branch was deleted'
[[ ! -e "$AP_TMPDIR/stale-test" && -d "$AP_TMPDIR/live-test" ]] || fail 'worker tmp reap must drop day-old entries and keep fresh ones'
unset AP_TMPDIR
fi
if [[ "$main_gate_subcase" == all || "$main_gate_subcase" == cleanup_rotation ]]; then
st="$fixture/sys-tmp"; sh="$fixture/sys-shm"; mkdir -p "$st/old-log-dir" "$st/live-build/out" "$st/claude-1000" "$sh"
touch -d '-8 hours' "$st/old-log-dir" "$st/live-build" "$st/claude-1000"; touch "$st/live-build/out/fresh.js"
printf 'x' > "$st/old.zip"; touch -d '-8 hours' "$st/old.zip"
mkdir -p "$st/old-engine-sync/versions/id/engine/bin"; printf 'x' > "$st/old-engine-sync/versions/id/engine/bin/f"
touch -d '-8 hours' "$st/old-engine-sync/versions/id/engine/bin/f" "$st/old-engine-sync/versions/id/engine/bin" \
  "$st/old-engine-sync/versions/id/engine" "$st/old-engine-sync/versions/id" "$st/old-engine-sync/versions" "$st/old-engine-sync"
chmod -R a-w "$st/old-engine-sync/versions/id"
system_tmpfs_cleanup() {
  AP_SYSTEM_TMP_FS="$1" AP_SYSTEM_SHM_FS="$2" cleanup_tick
}
system_tmpfs_cleanup tmpfs ext4 || :
[[ ! -e "$st/old-engine-sync" ]] || fail 'system /tmp reap left a read-only engine version tree behind'
[[ ! -e "$st/old-log-dir" && ! -e "$st/old.zip" && -d "$st/live-build" && -d "$st/claude-1000" ]] \
  || fail "system /tmp reap removed live or Claude entries, or kept stale ones ($(ls "$st" | tr '\n' ' '))"
system_tmp_orphan_reap_case() {
  local orphan="$st/orphan-31m"
  mkdir -p "$orphan"
  touch -d '-31 minutes' "$orphan"
  system_tmpfs_cleanup tmpfs ext4 || fail 'cleanup tick failed for a 31-minute system /tmp orphan'
  [[ ! -e "$orphan" ]] || fail 'system /tmp reap kept an unheld entry idle for 31 minutes'
}
system_tmp_orphan_reap_case
system_shm_sweep_case() {
  local orphan="$sh/orphan-31m" other_user="$sh/other-user-31m" postgres_segment="$sh/PostgreSQL.654321"
  local current_uid other_uid
  mkdir -p "$orphan" "$other_user"
  printf x > "$postgres_segment"
  touch -d '-31 minutes' "$orphan" "$other_user" "$postgres_segment"
  current_uid="$(id -u)"
  other_uid="$(id -u nobody)" || fail 'system /dev/shm ownership fixture needs the nobody account'
  if [[ "$other_uid" == "$current_uid" ]]; then
    other_uid="$(id -u root)" || fail 'system /dev/shm ownership fixture needs a second account'
  fi
  [[ "$other_uid" != "$current_uid" ]] || fail 'system /dev/shm ownership fixture has no second account'
  if ! chown "$other_uid" "$other_user" 2>/dev/null; then
    command -v sudo >/dev/null 2>&1 && sudo -n chown "$other_uid" "$other_user" 2>/dev/null \
      || fail 'system /dev/shm ownership fixture could not assign another owner'
  fi
  [[ "$(stat -c %u "$other_user")" == "$other_uid" ]] || fail 'system /dev/shm ownership fixture has the wrong owner'
  system_tmpfs_cleanup ext4 tmpfs || fail 'cleanup tick failed for /dev/shm entries'
  [[ ! -e "$orphan" ]] || fail 'system /dev/shm reap kept an unheld entry idle for 31 minutes'
  [[ -d "$other_user" ]] || fail 'system /dev/shm reap removed an entry owned by another user'
  [[ -f "$postgres_segment" ]] || fail 'system /dev/shm reap removed a PostgreSQL segment'
}
system_shm_sweep_case
system_tmpfs_cwd_holder() { cd -- "$1"; exec sleep 60; }
system_tmpfs_fd_holder() { exec 9< "$1/open"; exec sleep 60; }
system_tmpfs_held_entry_reap_case() {
  local root="$1" name="$2" holder="$3" proc_link="$4" idle_age="$5" tmp_fs="$6" shm_fs="$7"
  local held="$root/$name" expected_target='' held_pid held_target='' kept=false cleanup_status=0
  mkdir -p "$held"
  case "$proc_link" in
    cwd) expected_target="$held" ;;
    fd/9) printf x > "$held/open"; touch -d "$idle_age" "$held/open"; expected_target="$held/open" ;;
    *) fail "unknown system tmpfs holder link: $proc_link" ;;
  esac
  touch -d "$idle_age" "$held"
  "$holder" "$held" &
  held_pid=$!
  for _ in {1..100}; do
    held_target="$(readlink "/proc/$held_pid/$proc_link" 2>/dev/null || :)"
    [[ "$held_target" == "$expected_target" ]] && break
    sleep 0.01
  done
  if [[ "$held_target" != "$expected_target" ]]; then
    kill "$held_pid" 2>/dev/null || :
    wait "$held_pid" 2>/dev/null || :
    fail "system tmpfs holder fixture did not expose $proc_link"
  fi
  if system_tmpfs_cleanup "$tmp_fs" "$shm_fs"; then :; else cleanup_status=$?; fi
  [[ -e "$held" ]] && kept=true
  kill "$held_pid" 2>/dev/null || :
  wait "$held_pid" 2>/dev/null || :
  [[ "$cleanup_status" == 0 ]] || fail "cleanup tick failed for held system tmpfs link $proc_link"
  [[ "$kept" == true ]] || fail "system tmpfs reap removed an entry with a process $proc_link inside it"
}
system_tmpfs_held_entry_reap_case "$st" held-31m-cwd system_tmpfs_cwd_holder cwd '-31 minutes' tmpfs ext4
system_tmpfs_held_entry_reap_case "$st" held-31m-fd system_tmpfs_fd_holder fd/9 '-31 minutes' tmpfs ext4
system_tmpfs_held_entry_reap_case "$sh" held-7h-cwd system_tmpfs_cwd_holder cwd '-7 hours' ext4 tmpfs
system_tmpfs_held_entry_reap_case "$sh" held-7h-fd system_tmpfs_fd_holder fd/9 '-7 hours' ext4 tmpfs
mkdir -p "$st/old-on-disk"; touch -d '-8 hours' "$st/old-on-disk"
system_tmpfs_cleanup ext4 ext4 || :
[[ -d "$st/old-on-disk" ]] || fail 'reaped a disk-backed /tmp'

# loop.out rotates by size in place, and the canary's offset survives the truncate.
mkdir -p "$AGENT_HOME/logs"
stale_triage_log="$AGENT_HOME/logs/triage-triage-batch-retention-stale-$$.log"
fresh_triage_log="$AGENT_HOME/logs/triage-triage-batch-retention-fresh-$$.log"
: > "$stale_triage_log"; : > "$fresh_triage_log"
touch -d '-9 days' "$stale_triage_log"
rotate_logs
[[ ! -e "$stale_triage_log" && -e "$fresh_triage_log" ]] || fail 'triage metrics retention removed a recent log or kept a stale one'
rm -f "$fresh_triage_log"
lo="$A/loop.out"
exec 7>> "$lo"; printf 'old-1\n' >&7; AUTOPI_LOOP_OUT_MAX_BYTES=3 rotate_logs
printf 'old-2\n' >&7; AUTOPI_LOOP_OUT_MAX_BYTES=3 rotate_logs
printf 'old-3\n' >&7; AUTOPI_LOOP_OUT_MAX_BYTES=3 rotate_logs
printf 'new\n' >&7; exec 7>&-
[[ "$(cat "$lo")" == new ]] || fail 'the open append fd did not survive the loop.out truncate'
[[ "$(gzip -dc "$lo.1.gz")" == old-3 && "$(gzip -dc "$lo.2.gz")" == old-2 ]] || fail 'loop.out did not keep two compressed copies'
[[ "$(find "$A" -maxdepth 1 -name 'loop.out*' | wc -l)" == 3 ]] || fail 'loop.out rotation kept more than two copies'
eval "$(sed -n '/^file_bytes()/,/^}/p;/^read_after_offset()/,/^}/p' "$script_dir/engine-canary.sh")"
[[ "$(read_after_offset "$lo" 2343905611)" == new ]] || fail 'canary lost lines after the loop.out truncate'
rm -f -- "$lo" "$lo.1.gz" "$lo.2.gz"

gh_measure_file="$fixture/gh-calls.tsv"
ZF_GH_MEASURE_FILE="$gh_measure_file" ZF_GH_MEASURE_MAX_BYTES=3 rotate_logs
[[ ! -e "$gh_measure_file" && ! -e "$gh_measure_file.1" ]] || fail 'gh-measure rotation changed a missing file'
printf 'old-row-1\n' > "$gh_measure_file"
ZF_GH_MEASURE_FILE="$gh_measure_file" ZF_GH_MEASURE_MAX_BYTES=3 rotate_logs
[[ ! -e "$gh_measure_file" && "$(cat "$gh_measure_file.1")" == old-row-1 ]] || fail 'gh-measure rotation did not move the oversize file'
printf 'x\n' > "$gh_measure_file"
ZF_GH_MEASURE_FILE="$gh_measure_file" ZF_GH_MEASURE_MAX_BYTES=3 rotate_logs
[[ -f "$gh_measure_file" && "$(cat "$gh_measure_file")" == x && "$(cat "$gh_measure_file.1")" == old-row-1 ]] \
  || fail 'gh-measure rotation changed a file under the limit'
printf 'new-row-2\n' > "$gh_measure_file"
ZF_GH_MEASURE_FILE="$gh_measure_file" ZF_GH_MEASURE_MAX_BYTES=3 rotate_logs
[[ ! -e "$gh_measure_file" && "$(cat "$gh_measure_file.1")" == new-row-2 ]] || fail 'gh-measure rotation did not replace the older generation'
rm -f -- "$gh_measure_file.1"

fi
if [[ "$main_gate_subcase" == all || "$main_gate_subcase" == cleanup_worktrees ]]; then
# A terminal unit may still own work that cleanup_tick must preserve, in either
# supported worktree location. A pushed, clean worktree remains reclaimable.
cleanup_fixture="$fixture/cleanup-preservation"
cleanup_tmp_suffix="$$"
cleanup_dirty_id="cleanup-dirty-$cleanup_tmp_suffix"
cleanup_stash_id="cleanup-stash-$cleanup_tmp_suffix"
cleanup_unpushed_id="cleanup-unpushed-$cleanup_tmp_suffix"
cleanup_clean_id="cleanup-clean-$cleanup_tmp_suffix"
cleanup_tmp_clean_id="cleanup-tmp-clean-$cleanup_tmp_suffix"
cleanup_tmp_stash="/tmp/wt-$cleanup_stash_id"
cleanup_tmp_clean="/tmp/wt-$cleanup_tmp_clean_id"
[[ ! -e "$cleanup_tmp_stash" && ! -e "$cleanup_tmp_clean" ]] || fail 'cleanup test /tmp path already exists'
mkdir -p "$cleanup_fixture" "$cleanup_fixture/runtime" "$cleanup_fixture/supervisor" "$cleanup_fixture/wt"
cleanup_remote="$cleanup_fixture/remote.git"
cleanup_seed="$cleanup_fixture/seed"
command git init -q --bare "$cleanup_remote"
command git init -q -b main "$cleanup_seed"
command git -C "$cleanup_seed" config user.email t@example.invalid
command git -C "$cleanup_seed" config user.name t
echo base > "$cleanup_seed/tracked.txt"
command git -C "$cleanup_seed" add tracked.txt
command git -C "$cleanup_seed" commit -q -m cleanup-base
command git -C "$cleanup_seed" remote add origin "$cleanup_remote"
command git -C "$cleanup_seed" push -q -u origin main
command git --git-dir="$cleanup_remote" symbolic-ref HEAD refs/heads/main
cleanup_dirty_wt="$cleanup_fixture/wt/wt-$cleanup_dirty_id"
cleanup_unpushed_wt="$cleanup_fixture/wt/wt-$cleanup_unpushed_id"
cleanup_clean_wt="$cleanup_fixture/wt/wt-$cleanup_clean_id"
command git clone -q "$cleanup_remote" "$cleanup_dirty_wt"
echo uncommitted > "$cleanup_dirty_wt/scratch.txt"
command git clone -q "$cleanup_remote" "$cleanup_tmp_stash"
echo stashed > "$cleanup_tmp_stash/scratch.txt"
command git -C "$cleanup_tmp_stash" stash push -u -q -m issue-4463-cleanup-test
command git clone -q "$cleanup_remote" "$cleanup_unpushed_wt"
command git -C "$cleanup_unpushed_wt" commit -q --allow-empty -m cleanup-unpushed-test
command git clone -q "$cleanup_remote" "$cleanup_clean_wt"
command git clone -q "$cleanup_remote" "$cleanup_tmp_clean"
cleanup_unpushed_sha="$(command git -C "$cleanup_unpushed_wt" rev-parse HEAD)"
cleanup_saved_root="$ROOT" cleanup_saved_wt_root="$WT_ROOT" cleanup_saved_units="$UNITS"
cleanup_saved_workers="$WORKERS" cleanup_saved_sup="$SUP" cleanup_saved_runtime="$A" cleanup_saved_log="$LOG"
ROOT="$cleanup_fixture/root" WT_ROOT="$cleanup_fixture/wt" UNITS="$cleanup_fixture/units.json"
WORKERS="$cleanup_fixture/workers.json" SUP="$cleanup_fixture/supervisor" A="$cleanup_fixture/runtime" LOG="$cleanup_fixture/scheduler.log"
printf '{"workers":[]}\n' > "$WORKERS"
touch "$A/.branch-gc"
units "$(jq -cn --arg dirty "$cleanup_dirty_id" --arg stash "$cleanup_stash_id" \
  --arg unpushed "$cleanup_unpushed_id" --arg clean "$cleanup_clean_id" --arg tmp_clean "$cleanup_tmp_clean_id" \
  '{units:[$dirty,$stash,$unpushed,$clean,$tmp_clean] | map({id:.,stage:"closed"})}')"
SECONDS=0 AUTOPI_TICK_LIMIT_SECONDS=1800 AP_SYSTEM_TMP="$fixture/sys-tmp" AP_SYSTEM_TMP_FS=ext4 cleanup_tick || fail 'cleanup tick failed while preserving terminal worktrees'
[[ -f "$cleanup_dirty_wt/scratch.txt" ]] || fail 'cleanup removed a terminal worktree with uncommitted changes'
[[ -d "$cleanup_tmp_stash" && -n "$(command git -C "$cleanup_tmp_stash" stash list)" ]] \
  || fail 'cleanup removed a terminal /tmp worktree with a stash'
[[ -d "$cleanup_unpushed_wt" && "$(command git -C "$cleanup_unpushed_wt" rev-parse HEAD)" == "$cleanup_unpushed_sha" ]] \
  || fail 'cleanup removed a terminal worktree with an unpushed HEAD'
[[ ! -e "$cleanup_clean_wt" && ! -e "$cleanup_tmp_clean" ]] \
  || fail 'cleanup kept a clean, pushed terminal worktree'
# cleanup_tick leaves the worktree walk at tick limit - 120s, counts what it left, and keeps the worktrees.
command git clone -q "$cleanup_remote" "$cleanup_clean_wt"
: > "$LOG"
( SECONDS=1680; AUTOPI_TICK_LIMIT_SECONDS=1800 AP_SYSTEM_TMP="$fixture/sys-tmp" AP_SYSTEM_TMP_FS=ext4 cleanup_tick ) || fail 'late cleanup tick failed'
[[ -d "$cleanup_clean_wt" ]] || fail 'cleanup walked a worktree past its deadline'
grep -Eq 'cleanup worktree walk stopped at [0-9]+s: left 4 worktrees for the next tick' "$LOG" || fail "no deadline line naming the 4 left worktrees: $(cat "$LOG")"
( SECONDS=1000; AUTOPI_TICK_LIMIT_SECONDS=1800 AP_SYSTEM_TMP="$fixture/sys-tmp" AP_SYSTEM_TMP_FS=ext4 cleanup_tick ) || fail 'early cleanup tick failed'
[[ ! -e "$cleanup_clean_wt" ]] || fail 'cleanup stopped before its deadline'
rm -rf -- "$cleanup_dirty_wt" "$cleanup_tmp_stash" "$cleanup_unpushed_wt" "$cleanup_seed" "$cleanup_remote" "$cleanup_fixture"
ROOT="$cleanup_saved_root" WT_ROOT="$cleanup_saved_wt_root" UNITS="$cleanup_saved_units"
WORKERS="$cleanup_saved_workers" SUP="$cleanup_saved_sup" A="$cleanup_saved_runtime" LOG="$cleanup_saved_log"

fi
if [[ "$main_gate_subcase" == all || "$main_gate_subcase" == clone_recovery ]]; then
remote="$fixture/remote.git"; ROOT="$fixture/root"
command git init -q --bare "$remote"
command git init -q -b main "$ROOT"
command git -C "$ROOT" config user.email t@example.invalid; command git -C "$ROOT" config user.name t
command git -C "$ROOT" commit -q --allow-empty -m 'feat: real change'
command git -C "$ROOT" commit -q --allow-empty -m '[skip ci] docs: handoff'
command git -C "$ROOT" remote add origin "$remote"
command git -C "$ROOT" push -q origin main
command git -C "$ROOT" fetch -q origin
unset -f ensure_clone
source <(sed -n '/^fetch_local_first() {/,/^}/p' "$script_dir/scheduler.d/worker-command.sh"; sed -n '/^ensure_clone() {/,/^}/p' "$script_dir/scheduler.d/clones.sh")
WT_ROOT="$fixture/wt"
wt="$(ensure_clone pr-40)"
[[ "$(command git -C "$wt" rev-parse HEAD)" == "$(command git -C "$ROOT" rev-parse origin/main)" ]] || fail 'review clone not at origin/main'
[[ "$(command git -C "$wt" remote get-url origin)" == "$remote" ]] || fail 'clone origin not the real remote'
if ensure_clone pr-41 fix/missing 1 >/dev/null; then fail 'repair clone accepted a branch missing on origin'; fi
# 评审 clone 检出 PR head（refs/pull/N/head）
pr_sha="$(command git -C "$ROOT" rev-parse HEAD~1)"
command git -C "$remote" update-ref refs/pull/40/head "$pr_sha"
unset -f checkout_pr_head
source <(sed -n '/^checkout_pr_head() {/,/^}/p' "$script_dir/scheduler.d/clones.sh")
checkout_pr_head "$wt" 40 "$pr_sha" "$pr_sha" || fail 'checkout_pr_head failed'
[[ "$(command git -C "$wt" rev-parse HEAD)" == "$pr_sha" ]] || fail 'review clone not at the PR head'
if command git -C "$wt" show-ref --verify --quiet refs/remotes/origin/pr/40; then
  fail 'review clone retained a PR remote-tracking ref'
fi
command git -C "$wt" checkout -q --detach origin/main
echo dirty > "$wt/scratch.txt"
ensure_clone pr-40 >/dev/null || fail 'redispatch on a dirty clone failed'
command git -C "$wt" stash list | grep -q 'kept before redispatch' || fail 'dirty clone work was not preserved in a stash'
# 上一轮已提交未推送的修复：再派发时保留本地领先提交；分叉时留备份 ref
command git -C "$ROOT" branch fix/keep main 2>/dev/null; command git -C "$ROOT" push -q origin fix/keep 2>/dev/null
kwt="$(ensure_clone pr-43 fix/keep 1)" || fail 'clone for fix/keep failed'
command git -C "$kwt" commit -q --allow-empty -m 'local unpushed repair'
local_sha="$(command git -C "$kwt" rev-parse HEAD)"
ensure_clone pr-43 fix/keep 1 >/dev/null || fail 'redispatch on a branch with a local commit failed'
[[ "$(command git -C "$kwt" rev-parse HEAD)" == "$local_sha" ]] || fail 'unpushed local repair commit was reset away'
command git -C "$ROOT" checkout -q fix/keep && command git -C "$ROOT" commit -q --allow-empty -m 'remote moved' && command git -C "$ROOT" push -q origin fix/keep && command git -C "$ROOT" checkout -q main
ensure_clone pr-43 fix/keep 1 >/dev/null || fail 'redispatch on a diverged branch failed'
command git -C "$kwt" for-each-ref --format='%(objectname)' 'refs/autopilot-kept/' | grep -qx "$local_sha" || fail 'diverged local commit not kept in refs/autopilot-kept'
# 本地对象库已有目标提交就不碰 GitHub：把 ROOT 的 origin 指到不存在的路径，本地命中仍成功，对不上才走（此时失败的）GitHub 取。
real_origin="$(command git -C "$ROOT" remote get-url origin)"
command git -C "$ROOT" remote set-url origin "$fixture/no-such-remote"
MAIN_HEAD="$(command git -C "$ROOT" rev-parse refs/remotes/origin/main)"
lwt="$(ensure_clone pr-90)" || fail 'a target commit present in ROOT still needed GitHub'
[[ "$(command git -C "$lwt" rev-parse HEAD)" == "$MAIN_HEAD" && "$(command git -C "$lwt" remote get-url origin)" == "$fixture/no-such-remote" ]] || fail 'local seed missed main or changed the clone origin'
MAIN_HEAD="$M1"
if ensure_clone pr-90 >/dev/null; then fail 'a missing target commit did not fall back to the GitHub fetch'; fi
command git -C "$ROOT" remote set-url origin "$real_origin"
command git -C "$lwt" remote set-url origin "$real_origin"
MAIN_HEAD="$M1"
ensure_clone pr-90 >/dev/null || fail 'the retained GitHub fetch did not deliver main when the target was missing locally'
MAIN_HEAD=""
fi


)
scheduler_gate_run_case main_gate_cleanup

scheduler_gate_case_provider_priority() (
scheduler_gate_dispatch_provider_fixture
# ---------- 模型提供方：claude-* 走 claude 评审；codex 带 service_tier ----------
claude_reviewer_case
[[ "${CODEX_COMMAND[0]}" == claude && "$WORKER_STDOUT_REPORT" == 1 ]] || fail 'claude model not routed to claude CLI'
[[ " ${CODEX_COMMAND[*]} " == *" --model claude-haiku-5-5 --effort xhigh --permission-mode plan --strict-mcp-config "* ]] || fail "claude flags wrong (MCP servers must not load): ${CODEX_COMMAND[*]}"
[[ " ${CODEX_COMMAND[*]} " != *"Bash(gh api"* && " ${CODEX_COMMAND[*]} " != *"Bash(sed"* ]] || fail 'claude reviewer allowlist grants an unapproved command'
PICK_SERVICE_TIER=fast
build_codex_command implement gpt-6-luna max fix-1 'implement prompt'
[[ "${CODEX_COMMAND[0]}" == codex && "$WORKER_STDOUT_REPORT" == 0 && " ${CODEX_COMMAND[*]} " == *' --config service_tier="fast" '* ]] || fail "codex service tier missing: ${CODEX_COMMAND[*]}"
[[ " ${CODEX_COMMAND[*]} " == *" -c shell_environment_policy.inherit=all "* ]] || fail 'codex workers would lose the proxy env (L44)'
(
  PICK_SERVICE_TIER=""
  CFG='{"models":[["gpt-6-luna","max"]]}'
  codex_sid=223e4567-e89b-12d3-a456-426614174000
  UNITS="$fixture/resume-tier-units.json"
  printf '{"units":[{"id":"tier-resume","sessions":{"repair":{"id":"%s","provider":"codex","model":"gpt-6-luna"}}}]}' "$codex_sid" > "$UNITS"
  unit_field() { case "$2" in .sessions.repair*) printf '{"id":"%s","provider":"codex","model":"gpt-6-luna"}' "$codex_sid" ;; *) printf false ;; esac; }
  worker_rules() { :; }
  last_review_side_failed() { return 1; }
  session_file_for_id() { printf '/dev/null'; }
  session_usage_for_id() { printf '{"input_tokens":12000000,"cached_input_tokens":0,"output_tokens":0,"raw":12000000}'; }
  session_tokens_for_id() { printf '12000000'; }
  build_codex_command repair gpt-6-luna max tier-resume 'repair prompt' || fail 'Codex resume with no configured tier was refused'
  [[ "$CODEX_MODE" == resume && " ${CODEX_COMMAND[*]} " == *' --config service_tier="default" '* ]] \
    || fail "Codex resume without a configured tier omitted the default service tier: ${CODEX_COMMAND[*]}"
)
units '{"units":[{"id":"pr-70","pr":70,"stage":"repair-pending","session_ids":{"repair":"11111111-2222-3333-4444-555555555555"}}]}'
build_codex_command repair gpt-6-luna max pr-70 'p'
[[ " ${CODEX_COMMAND[*]} " == *" -c shell_environment_policy.inherit=all "* ]] || fail 'codex command lost proxy env policy'

source <(sed -n '/^dispatch() {/,/^}/p' "$script_dir/scheduler.d/dispatch.sh")
mkdir -p "$fixture/cbin" "$fixture/cwd"
cat > "$fixture/cbin/claude" <<'SH'
#!/usr/bin/env bash
[[ "${FAKE_CLAUDE_FAIL:-0}" == 1 ]] && { echo partial; exit 1; }
printf 'VERDICT: APPROVE\nreviewed in %s\n' "$PWD"
SH
chmod +x "$fixture/cbin/claude"
units '{"units":[{"id":"pr-50-review","pr":50,"stage":"review-pending","history":[]}]}'
PATH="$fixture/cbin:$PATH" dispatch review claude-haiku-5-5 xhigh pr-50-review r50.log r50.md 'p' "$H1" "$fixture/cwd" "$H2"
wait "$(jq -r '.workers[-1].pid' "$WORKERS")" || :
[[ "$(verdict_of "$SUP/r50.md")" == READY ]] && grep -Fq "reviewed in $fixture/cwd" "$SUP/r50.md" || fail 'claude stdout report not written from the unit clone'
[[ "$(jq -r '.workers[-1].pr_head' "$WORKERS")" == "$H2" ]] || fail 'reviewed PR head was not preserved with the worker'
units '{"units":[{"id":"pr-50-review-failed","pr":50,"stage":"review-pending","history":[]}]}'
FAKE_CLAUDE_FAIL=1 PATH="$fixture/cbin:$PATH" dispatch review claude-haiku-5-5 xhigh pr-50-review-failed r51.log r51.md 'p' "$H1" "$fixture/cwd"
wait "$(jq -r '.workers[-1].pid' "$WORKERS")" || :
[[ ! -e "$SUP/r51.md" ]] || fail 'failed claude run left a harvestable report'

# ---------- 提供方上限：冷却+回退，不计无产出、不转人工 ----------
MODEL_POLICY_FILE=""; MODEL_POLICY_FORBIDDEN_FILE=""; MODEL_POLICY_FORBIDDEN_WORDS=()
printf 'tokens used\n617,176 20026092214463990\n' > "$fixture/tok.log"
[[ "$(tokens_of "$fixture/tok.log")" == 617176 ]] || fail 'tokens_of must take only the first number'
NOW_EPOCH=200000; rm -f "$A/cooldown.json"
CFG="$(jq '.models.review=["GLM-5.3","max"] | .models.review_fallback=["gpt-6-luna","max","fast"]' <<<"$CFG")"
alive() { return 1; }
units '{"units":[{"id":"pr-60","pr":60,"stage":"review","history":[{"stage":"worker-no-output"}]}]}'
printf "You've hit your session limit · resets 5pm\n" > "$sup/rv60.md.partial"
jq -n '{workers:[{pid:6060,unit:"pr-60",type:"review",log:"rv60.log",report:"rv60.md",model:"GLM-5.3"}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-60 .stage)" == review && "$(field pr-60 '.history[-1].stage')" == worker-provider-limit ]] || fail 'provider limit escalated or counted as no-output'
[[ ! -e "$sup/rv60.md.partial" ]] || fail 'limit partial not removed'
cooling zcode || fail 'zcode not cooling after a session-limit death'
NOW_EPOCH=$((NOW_EPOCH + 301)); cooling zcode || fail 'session limit released after 5 minutes'; NOW_EPOCH=$((NOW_EPOCH - 301))
pick review && [[ "$PICK_MODEL" == gpt-6-luna && "$PICK_EFFORT" == max ]] || fail "review did not fall back while zcode cools ($PICK_MODEL)"
NOW_EPOCH=$((NOW_EPOCH + 1801))
pick review && [[ "$PICK_MODEL" == gpt-6-luna ]] || fail 'GLM review remained selectable after policy refusal'
codex_model_saved="${CODEX_MODEL:-}"; CODEX_MODEL=""
codex_quota_snapshot_saved="${CODEX_QUOTA_SNAPSHOT_FILE:-}"
zcode_quota_snapshot_saved="${ZCODE_QUOTA_SNAPSHOT_FILE:-}"
zcode_provider_config_saved="${ZCODE_PROVIDER_CONFIG_FILE:-}"
codex_exhausted_marker_saved="${CODEX_EXHAUSTED_MARKER_FILE:-}"
codex_probe_required_saved="${CODEX_PROVIDER_PROBE_REQUIRED_FILE:-}"
codex_unavailable_marker_saved="${CODEX_UNAVAILABLE_MARKER_FILE:-}"
CODEX_QUOTA_SNAPSHOT_FILE="$fixture/codex-quota.json"
printf '{"week_pct":0,"week_reset":%s}\n' "$((NOW_EPOCH + 604800))" > "$CODEX_QUOTA_SNAPSHOT_FILE"
ZCODE_QUOTA_SNAPSHOT_FILE="$fixture/zcode-quota.json"
printf '{"freshness":"fresh","read_at":%s,"max_age_seconds":900,"five_h_pct":1,"week_pct":1,"cap_5h":85,"cap_week":100}\n' "$(date +%s)" > "$ZCODE_QUOTA_SNAPSHOT_FILE"
ZCODE_PROVIDER_CONFIG_FILE="$fixture/zcode-provider.json"
printf '%s\n' '{"config":{"defaultModelSelection":{"modelId":"GLM-5.3"}}}' > "$ZCODE_PROVIDER_CONFIG_FILE"
CODEX_EXHAUSTED_MARKER_FILE="$fixture/codex-exhausted-until"
CODEX_PROVIDER_PROBE_REQUIRED_FILE="$fixture/codex-probe-required"
CODEX_UNAVAILABLE_MARKER_FILE="$fixture/codex-unavailable-until"
rm -f "$CODEX_EXHAUSTED_MARKER_FILE" "$CODEX_EXHAUSTED_MARKER_FILE.alerted" \
  "$CODEX_EXHAUSTED_MARKER_FILE.model-gpt-6-luna.capacity" "$CODEX_PROVIDER_PROBE_REQUIRED_FILE" "$CODEX_UNAVAILABLE_MARKER_FILE"
sched_policy_saved="$SCHED_MODEL_POLICY_JSON"; SCHED_MODEL_POLICY_JSON='{"roles":{"work":{"provider":"codex","model":"gpt-6-luna","effort":"max","service_tier":"fast"}}}'
CFG="$(jq 'del(.models.routing_file) | .models.implement_share={codex:100,claude:0,zcode:0} | .models.implement=["gpt-6-luna","max","fast"] | .models.implement_hotfix=["gpt-6-luna","high"]' <<<"$CFG")"
pick implement '{"labels":["bug","hotfix"]}' && [[ "$PICK_MODEL" == gpt-6-luna && "$PICK_EFFORT" == high ]] || fail "hotfix unit did not pick implement_hotfix ($PICK_MODEL provider=$PICK_PROVIDER reason=$PICK_REASON routed=$(routing_configured && echo yes || echo no) shares=$(jq -c '.models.implement_share' <<<"$CFG"); log=$(tail -n 16 "$LOG"))"
pick implement '{"labels":["bug"]}' && [[ "$PICK_MODEL" == gpt-6-luna ]] || fail "non-hotfix unit did not select its configured work model ($PICK_MODEL provider=$PICK_PROVIDER reason=$PICK_REASON; log=$(tail -n 8 "$LOG"))"
SCHED_MODEL_POLICY_JSON="$sched_policy_saved"
CODEX_MODEL="$codex_model_saved"
build_codex_command review gpt-6-luna max pr-60 'p'
[[ " ${CODEX_COMMAND[*]} " == *' --config service_tier="fast" '* ]] || fail 'fallback codex review lost its service tier'
CODEX_QUOTA_SNAPSHOT_FILE="$codex_quota_snapshot_saved"
ZCODE_QUOTA_SNAPSHOT_FILE="$zcode_quota_snapshot_saved"
ZCODE_PROVIDER_CONFIG_FILE="$zcode_provider_config_saved"
CODEX_EXHAUSTED_MARKER_FILE="$codex_exhausted_marker_saved"
CODEX_PROVIDER_PROBE_REQUIRED_FILE="$codex_probe_required_saved"
CODEX_UNAVAILABLE_MARKER_FILE="$codex_unavailable_marker_saved"

# ---------- 模型解析：配置点名 model policy 禁用族 → 确定性跳过 + 日志告警（11-03：models.review=claude-haiku-5-5） ----------
MODEL_POLICY_FILE=""; MODEL_POLICY_FORBIDDEN_FILE=""; MODEL_POLICY_FORBIDDEN_WORDS=()   # 回到引擎默认 policy（禁用的模型族）
CFG="$(jq '.models.review=["claude-opus-4-5","high"] | .models.review_fallback=["gpt-6-luna","max","fast"] | .models.implement_hotfix=["gpt-6.1-terra","high"] | .models.implement=["gpt-6-luna","max","fast"]' <<<"$CFG")"
rm -f "$A/.models-policy-warned"
pick review && [[ "$PICK_MODEL" == gpt-6-luna && "$PICK_EFFORT" == max ]] \
  || fail "forbidden review family was not skipped to the deterministic fallback ($PICK_MODEL)"
grep -q 'models.review=claude-opus-4-5 is a forbidden family per model policy; skipping to the next key' "$LOG" \
  || fail 'skipping a forbidden family at pick() was not logged'
pick review && [[ "$PICK_MODEL" == gpt-6-luna ]] || fail 'forbidden-family resolution is not deterministic across calls'
# 配置加载检查：坏组合一次性点名；同一配置状态不重复告警
warn_forbidden_model_config
grep -Eq 'config models name forbidden model families.*models.review=claude-opus-4-5.*models.implement_hotfix=gpt-6.1-terra' "$LOG" \
  || fail 'config-load warning did not name every forbidden models.* key'
warns_before="$(grep -c 'config models name forbidden model families' "$LOG")"
warn_forbidden_model_config
[[ "$(grep -c 'config models name forbidden model families' "$LOG")" == "$warns_before" ]] \
  || fail 'config-load warning repeated for an unchanged config state'
# 全部键都被禁且无可用回退：拒绝派发并说明原因（不是谎报 provider cooldown）
# #190 之后 implement 先解析 policy 的 work 角色；角色不可用时才落回 models.implement，
# 所以这里同时清空 policy 角色，在 legacy 配置路径上验证拒绝仍然点名禁用键。
CFG="$(jq '.models.implement=["claude-haiku-5-5","high"] | del(.models.implement_fallback, .models.implement_hotfix)' <<<"$CFG")"
sched_policy_saved="$SCHED_MODEL_POLICY_JSON"; SCHED_MODEL_POLICY_JSON='{}'
if pick implement '{"labels":["bug"]}'; then fail "pick did not refuse a config where every key names a forbidden family ($PICK_MODEL)"; fi
SCHED_MODEL_POLICY_JSON="$sched_policy_saved"
grep -q 'no implement model available (implement=claude-haiku-5-5 is forbidden and no allowed key is configured)' "$LOG" \
  || fail 'pick refusal reason did not name the forbidden key'
MODEL_POLICY_FILE=""; MODEL_POLICY_FORBIDDEN_FILE=""; MODEL_POLICY_FORBIDDEN_WORDS=()
CFG="$(jq '.models.review=["claude-haiku-5-5","xhigh"] | .models.review_fallback=["gpt-6-luna","max","fast"] | .models.implement=["gpt-6-luna","max","fast"] | .models.implement_hotfix=["gpt-6.1-terra","high"]' <<<"$CFG")"

# 日志里的普通文字（技能说明 "an overloaded word"）不能触发冷却；真实的 codex 错误行可以
rm -f "$A/cooldown.json"; NOW_EPOCH=300000
units '{"units":[{"id":"pr-61","pr":61,"stage":"repair","history":[]}]}'
printf -- '- /domain-modeling: resolve an overloaded word ("account" doing three jobs)\nrate limit handling is described in docs\n' > "$sup/rp61.worker.log"
jq -n '{workers:[{pid:6161,unit:"pr-61",type:"repair",log:"rp61.worker.log",report:"rp61.md",model:"gpt-6-luna"}]}' > "$WORKERS"
harvest_workers || :
! cooling codex || fail 'ordinary log text triggered a provider cooldown'
units '{"units":[{"id":"pr-62","pr":62,"stage":"repair","history":[]}]}'
printf 'working...\nERROR: Selected model is at capacity. Please try a different model.\n' > "$sup/rp62.worker.log"
jq -n '{workers:[{pid:6262,unit:"pr-62",type:"repair",log:"rp62.worker.log",report:"rp62.md",model:"gpt-6-luna"}]}' > "$WORKERS"
harvest_workers || :
cooling codex || fail 'real codex capacity error did not start a cooldown'
NOW_EPOCH=$((300000 + 301))
! cooling codex || fail 'transient capacity error held codex longer than 5 minutes'

# #4356 moves product Postsubmit recovery to issue-pipeline's durable tick;
# the old scheduler watcher would create a second owner and duplicate PRs.
! grep -q 'phase watch_main_postsubmit' "$script_dir/scheduler.sh" "$script_dir"/scheduler.d/*.sh || fail 'scheduler still dispatches the retired main Postsubmit watcher'
grep -q 'main-red-bisect' "$script_dir/../issue-pipeline.sh" \
  || fail 'issue-pipeline maintenance does not own main-red recovery'
# L71：没有 pid 文件时 CI 花费采样必须启动（kill -0 0 恒成功曾让它永不启动）
here_saved="$HERE"; HERE="$fixture/health-code"; mkdir -p "$HERE"
printf 'import sys\n' > "$HERE/node_health.py"; cp "$HERE/node_health.py" "$HERE/quota_spend.py"
printf 'open("%s/ci-spend.started", "w").write("1")\n' "$A" > "$HERE/ci_spend.py"
rm -f "$A/.ci-spend.pid" "$A/ci-spend.json" "$A/ci-spend.started"
run_node_health
wait "$(cat "$A/.ci-spend.pid")" 2>/dev/null || :
[[ -e "$A/ci-spend.started" ]] || fail 'CI spend sampler never started without a pid file'
printf 'import sys\nopen("%s/nh-argv", "w").write(" ".join(sys.argv[1:]))\n' "$A" > "$HERE/quota_spend.py"
pause_saved="$PAUSE_FILE"; PAUSE_FILE="$fixture/PAUSE-health"; touch "$PAUSE_FILE"
run_node_health; wait "$(cat "$A/.ci-spend.pid" 2>/dev/null)" 2>/dev/null || :
[[ " $(cat "$A/nh-argv") " == *" --json "* && " $(cat "$A/nh-argv") " != *" --file-issues "* ]] || fail 'paused health scoring did not score without filing issues'
rm -f "$PAUSE_FILE"; run_node_health; wait "$(cat "$A/.ci-spend.pid" 2>/dev/null)" 2>/dev/null || :
[[ " $(cat "$A/nh-argv") " == *" --file-issues --inbox "* ]] || fail 'unpaused health scoring stopped filing issues'
PAUSE_FILE="$pause_saved"
grep -A3 'harvest and release train only' "$script_dir/scheduler.sh" | grep -q 'views_mode=full' || fail 'a paused tick does not run the full views (health scoring)'
rm -f "$HERE/node_health.py" "$A/nh-argv" "$HERE/ci_spend.py" "$A/.ci-spend.pid" "$A/ci-spend.started"
HERE="$here_saved"

# A moved approved predecessor head is rebased under the dependent branch, and the dependent approval is invalidated.
stack_saved_root="$ROOT"; stack_saved_wt_root="$WT_ROOT"; stack_saved_main_head="$MAIN_HEAD"
NOW_EPOCH=900000; DEP_CHECK_SECONDS=0; printf '0\n' > "$A/dep-check.epoch"
stack_root="$fixture/stack-root"; stack_remote="$fixture/stack-origin.git"; stack_wt="$fixture/stack-wt"
ROOT="$stack_root"; WT_ROOT="$stack_wt"
unset -f ensure_clone
source <(sed -n '/^fetch_local_first() {/,/^}/p' "$script_dir/scheduler.d/worker-command.sh"; sed -n '/^ensure_clone() {/,/^}/p' "$script_dir/scheduler.d/clones.sh")
command git init -q --bare "$stack_remote"
command git init -q -b main "$stack_root"
command git -C "$stack_root" config user.email t@example.invalid
command git -C "$stack_root" config user.name t
printf 'base\n' > "$stack_root/base.txt"
command git -C "$stack_root" add base.txt; command git -C "$stack_root" commit -q -m base
command git -C "$stack_root" remote add origin "$stack_remote"
command git -C "$stack_root" push -q -u origin main
command git --git-dir="$stack_remote" symbolic-ref HEAD refs/heads/main
stack_main_sha="$(command git -C "$stack_root" rev-parse HEAD)"
command git -C "$stack_root" checkout -q -b agent/issue-1
printf 'parent one\n' > "$stack_root/parent.txt"
command git -C "$stack_root" add parent.txt; command git -C "$stack_root" commit -q -m parent-one
stack_parent_old="$(command git -C "$stack_root" rev-parse HEAD)"
command git -C "$stack_root" push -q origin HEAD:refs/heads/agent/issue-1
command git -C "$stack_root" checkout -q -b agent/issue-2 "$stack_parent_old"
printf 'child work\n' > "$stack_root/child.txt"
command git -C "$stack_root" add child.txt; command git -C "$stack_root" commit -q -m child-work
stack_child_old="$(command git -C "$stack_root" rev-parse HEAD)"
command git -C "$stack_root" push -q origin HEAD:refs/heads/agent/issue-2
command git -C "$stack_root" checkout -q agent/issue-1
printf 'parent two\n' > "$stack_root/parent.txt"
command git -C "$stack_root" commit -qam parent-two
stack_parent_new="$(command git -C "$stack_root" rev-parse HEAD)"
command git -C "$stack_root" push -q origin HEAD:refs/heads/agent/issue-1
ROOT="$stack_root" WT_ROOT="$stack_wt" MAIN_HEAD="$stack_main_sha"
stack_pr_view_real="$(declare -f pr_view)"; stack_dep_states_real="$(declare -f dep_states)"
stack_initial_gh_real="$(declare -f gh)"; stack_initial_gate_real="$(declare -f pr_branch_writer_gate_for_branch)"; stack_initial_edit_log="$fixture/stack-initial-pr-edit.log"
pr_view() { case "$2" in state) echo OPEN ;; headRefOid) echo "$stack_parent_new" ;; esac; }
dep_states() { printf '1\tOPEN\t\n'; }
gh() {
  if [[ "$1 $2" == 'pr edit' ]]; then printf '%s\n' "$*" >> "$stack_initial_edit_log";
  elif [[ "$1 $2" == 'pr view' ]]; then printf '{"state":"OPEN","headRefOid":"%s"}\n' "$stack_parent_new";
  elif [[ "$1 $2" == 'pr list' ]]; then printf '[{"number":101,"headRefOid":"%s","headRefName":"agent/issue-1","isDraft":false,"title":"p","labels":[],"body":"","statusCheckRollup":[]}]' "$stack_parent_new"; elif [[ "$1 $2" == 'api --paginate' && "$3" == *'/pulls/102/commits?per_page=100' ]]; then printf '[{"author":{"login":"t"},"commit":{"author":{"email":"t@example.invalid"}}}]'; elif [[ "$1" == api && "$2" == *'/pulls/102' ]]; then jq -cn --arg head "$(git --git-dir="$stack_remote" rev-parse refs/heads/agent/issue-2)" '{user:{login:"fixture-factory"},base:{repo:{owner:{login:"fixture-org"}}},head:{sha:$head}}';
  fi
}
# A unit that already created its local branch before discovering the dependency must still move onto the approved head.
mkdir -p "$stack_wt"
command git clone -q "$stack_remote" "$stack_wt/wt-issue-3"
command git -C "$stack_wt/wt-issue-3" checkout -q -b agent/issue-3 refs/remotes/origin/main
command git -C "$stack_wt/wt-issue-3" push -q origin HEAD:refs/heads/agent/issue-3
units "$(jq -cn --arg parent "$stack_parent_new" '{units:[
  {id:"issue-1",issue:1,lane:"pr",pr:101,branch:"agent/issue-1",stage:"ready-to-merge",approved_sha:$parent,reviewed_pr_head:$parent,history:[]},
  {id:"issue-3",issue:3,lane:"pr",pr:103,branch:"agent/issue-3",labels:["stack-pilot"],stage:"blocked-external",blocked_on:1,history:[]}
]}')"
printf '0\n' > "$A/dep-check.epoch"
pr_branch_writer_gate_for_branch() { return 0; }
release_dependency_blocks
[[ "$(field issue-3 .stage)" == implement-pending \
  && "$(command git -C "$stack_wt/wt-issue-3" rev-parse HEAD)" == "$stack_parent_new" \
  && "$(field issue-3 .stacked_on_sha)" == "$stack_parent_new" \
  && "$(cat "$stack_initial_edit_log")" == 'pr edit 103 --base agent/issue-1' ]] \
  || fail "an existing dependent branch did not move onto its approved predecessor before dispatch (stage=$(field issue-3 .stage) head=$(command git -C "$stack_wt/wt-issue-3" rev-parse HEAD) stacked=$(field issue-3 .stacked_on_sha) pr_edit=$(cat "$stack_initial_edit_log" 2>/dev/null || true); log=$(tail -n 12 "$A/scheduler.log"))"
eval "$stack_initial_gate_real"; eval "$stack_initial_gh_real"
# The census-first stack reconcile reads the predecessor head from the open-PR table, so give it one that follows stack_parent_new.
GH_PR_TABLE="$fixture/stack-open-table"; echo '[]' > "$GH_PR_TABLE"; gh_pr_open 101 "$stack_parent_new" false MERGEABLE agent/issue-1
units "$(jq -cn --arg parent "$stack_parent_new" '{units:[
  {id:"issue-1",issue:1,lane:"pr",pr:101,branch:"agent/issue-1",stage:"ready-to-merge",approved_sha:$parent,reviewed_pr_head:$parent,history:[]},
  {id:"issue-3",issue:3,lane:"pr",branch:"agent/issue-3",stage:"implement-pending",stacked_on_unit:"issue-1",stacked_on_sha:$parent,stacked_on_branch:"agent/issue-1",history:[]}
]}')"
stack_fresh_wt="$(ensure_clone issue-3 agent/issue-3 0 '' agent/issue-1 "$stack_parent_new")"
[[ "$(command git -C "$stack_fresh_wt" rev-parse HEAD)" == "$stack_parent_new" ]] \
  || fail 'new stacked implementation branch did not start at its predecessor head'
# A dependency refresh must not rewrite the branch while its implementer is still running.
stack_child_inflight_before="$(command git -C "$stack_wt/wt-issue-3" rev-parse HEAD)"
command git -C "$stack_root" checkout -q agent/issue-1
printf 'parent three\n' > "$stack_root/parent.txt"
command git -C "$stack_root" commit -qam parent-three
stack_parent_active_old="$stack_parent_new"
stack_parent_new="$(command git -C "$stack_root" rev-parse HEAD)"
command git -C "$stack_root" push -q origin HEAD:refs/heads/agent/issue-1
echo '[]' > "$GH_PR_TABLE"; gh_pr_open 101 "$stack_parent_new" false MERGEABLE agent/issue-1
# A worker refused this release twice, so an approved parent does not free the child: only a delivery does.
units "$(jq -cn --arg parent "$stack_parent_new" --arg old "$stack_parent_active_old" '{units:[
  {id:"issue-1",issue:1,pr:101,branch:"agent/issue-1",stage:"ready-to-merge",approved_sha:$parent,reviewed_pr_head:$parent,history:[]},
  {id:"issue-3",issue:3,pr:103,branch:"agent/issue-3",stage:"blocked-external",blocked_on:1,dep_wait_delivery:1,stacked_on:"issue-1@\($old)",stacked_on_unit:"issue-1",stacked_on_sha:$old,stacked_on_branch:"agent/issue-1",history:[]}
]}')"
reconcile_stacked_units
[[ "$(field issue-3 .stage)" == blocked-external ]] || fail "a refused release must not restack free: $(field issue-3 .stage)"
units "$(jq -cn --arg parent "$stack_parent_new" --arg old "$stack_parent_active_old" '{units:[
  {id:"issue-1",issue:1,pr:101,branch:"agent/issue-1",stage:"ready-to-merge",approved_sha:$parent,reviewed_pr_head:$parent,history:[]},
  {id:"issue-3",issue:3,pr:103,branch:"agent/issue-3",stage:"implement",blocked_on:1,stacked_on:"issue-1@\($old)",stacked_on_unit:"issue-1",stacked_on_sha:$old,stacked_on_branch:"agent/issue-1",history:[]}
]}')"
reconcile_stacked_units
[[ "$(field issue-3 .stage)" == implement \
  && "$(field issue-3 .stacked_on_sha)" == "$stack_parent_active_old" \
  && "$(command git -C "$stack_wt/wt-issue-3" rev-parse HEAD)" == "$stack_child_inflight_before" ]] \
  || fail 'stack reconciliation rewrote a branch while its implementer was running'
units "$(jq -cn --arg parent "$stack_parent_new" --arg old "$stack_parent_old" --arg child "$stack_child_old" '{units:[
  {id:"issue-1",issue:1,pr:101,branch:"agent/issue-1",stage:"ready-to-merge",approved_sha:$parent,reviewed_pr_head:$parent,history:[]},
  {id:"issue-2",issue:2,pr:102,branch:"agent/issue-2",stage:"ready-to-merge",blocked_on:1,stacked_on:"issue-1@\($old)",stacked_on_unit:"issue-1",stacked_on_sha:$old,stacked_on_branch:"agent/issue-1",approved_sha:$child,reviewed_pr_head:$child,history:[]}
]}')"
pr_branch_writer_gate_for_branch() { return 0; }
reconcile_stacked_units
eval "$stack_initial_gate_real"
stack_verify="$fixture/stack-verify"
command git clone -q "$stack_remote" "$stack_verify"
stack_child_new="$(command git -C "$stack_verify" rev-parse refs/remotes/origin/agent/issue-2)"
[[ "$(command git -C "$stack_verify" merge-base "$stack_parent_new" "$stack_child_new")" == "$stack_parent_new" \
  && -n "$(command git -C "$stack_verify" show "$stack_child_new:child.txt")" \
  && "$(field issue-2 .stacked_on_sha)" == "$stack_parent_new" \
  && "$(field issue-2 .stage)" == review-pending \
  && "$(field issue-2 '.approved_sha // "none"')" == none ]] \
  || fail 'dependent branch did not restack onto the changed predecessor or invalidate its review'
# 前置 PR 已关：census 只列 open PR（219b57adc 起优先读 census），指一张空表让 101 不在
# census 里，reconcile 才落到 pr_view 的 CLOSED 裁决。
GH_PR_TABLE="$fixture/stack-closed-table"; echo '[]' > "$GH_PR_TABLE"
pr_view() { case "$2" in state) echo CLOSED ;; esac; }
reconcile_stacked_units
[[ "$(field issue-2 .stage)" == blocked-external && "$(field issue-2 .blocked_on)" == 1 \
  && "$(field issue-2 '.history[-1].blocked_on')" == 1 && "$(field issue-2 '.history[-1].source')" == stacked-pr ]] \
  || fail 'dependent unit did not return to waiting when its predecessor PR closed'
pr_view() { case "$2" in state) echo MERGED ;; esac; }
dep_states() { printf '1\tMERGED\t\n'; }
gh() { [[ "$1 $2" == 'issue view' ]] && echo OPEN; }
jq --arg id issue-1 '(.units[] | select(.id==$id) | .stage) = "merged"' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
NOW_EPOCH=$((NOW_EPOCH + 1))
release_dependency_blocks
[[ "$(field issue-2 .stage)" == blocked-external && "$(field issue-2 .stacked_on_sha)" == "$stack_parent_new" ]] \
  || fail 'dependent unit left waiting before the merged predecessor completed its release cycle'
command git -C "$stack_root" checkout -q main
printf 'parent two\n' > "$stack_root/parent.txt"
command git -C "$stack_root" add parent.txt; command git -C "$stack_root" commit -q -m parent-squash-merge
command git -C "$stack_root" push -q origin main
stack_merged_main="$(command git -C "$stack_root" rev-parse HEAD)"; MAIN_HEAD="$stack_merged_main"
stack_pr_edit_log="$fixture/stack-pr-edit.log"
pr_view() { case "$2" in state) echo MERGED ;; esac; }
gh() {
  case "$1 $2" in
    'issue view') echo CLOSED ;;
    'pr edit') printf '%s\n' "$*" >> "$stack_pr_edit_log" ;;
  esac
}
NOW_EPOCH=$((NOW_EPOCH + 1))
pr_branch_writer_gate_for_branch() { return 0; }
set_unit issue-2 '.dep_wait_delivery = .blocked_on' # a marked child still frees on a real delivery
release_dependency_blocks
stack_child_released="$(command git --git-dir="$stack_remote" rev-parse refs/heads/agent/issue-2)"
[[ "$(command git --git-dir="$stack_remote" merge-base "$stack_merged_main" "$stack_child_released")" == "$stack_merged_main" \
  && -n "$(command git --git-dir="$stack_remote" show "$stack_child_released:child.txt")" \
  && "$(field issue-2 .stacked_on_released)" == true \
  && "$(field issue-2 .stacked_on_branch)" == main \
  && "$(field issue-2 .stacked_on_sha)" == "$stack_merged_main" \
  && "$(field issue-2 '.blocked_on // "none"')" == none \
  && "$(field issue-2 .stage)" == review-pending \
  && "$(cat "$stack_pr_edit_log")" == 'pr edit 102 --base main' ]] \
  || fail 'dependent unit did not restack onto main after its predecessor release'
eval "$stack_initial_gate_real"
eval "$stack_pr_view_real"
eval "$stack_dep_states_real"
ROOT="$stack_saved_root"; WT_ROOT="$stack_saved_wt_root"; MAIN_HEAD="$stack_saved_main_head"
# ---------- PR 在 GitHub 已合并/关闭：派活前收掉（10-28 #4039/#4040 被重复派活）----------
retire_saved_tick_prs="$(declare -f tick_prs)"; retire_saved_pr_view="$(declare -f pr_view)"
retire_saved_issue_state="$(declare -f scheduler_issue_state)"; retire_saved_issue_transition="$(declare -f scheduler_issue_transition)"; retire_saved_gh="$(declare -f gh)"
retire_repo_saved="${REPO:-}"
retire_routes="$fixture/pr-close-routes"; : > "$retire_routes"
tick_prs() { printf '[{"number":9001}]'; }
pr_view() { case "$1" in 9002) echo MERGED ;; 9003|9006|9007) echo CLOSED ;; *) echo OPEN ;; esac; }
scheduler_issue_state() { case "$1" in 77) echo '{"state":"finish-first"}' ;; 78) echo '{"state":"tracker"}' ;; 79) echo '{"attempts":0}' ;; esac; }
scheduler_issue_transition() { printf '%s:%s:%s\n' "$1" "$2" "$3" >> "$retire_routes"; return 0; }
gh() { [[ "$1 $2" == 'issue view' ]] && jq -cn --argjson n "$3" '{number:$n,state:"OPEN",title:"test",body:"test",labels:[]}'; }
REPO=test/repo
units '{"units":[{"id":"pr-9001","pr":9001,"stage":"repair-pending","history":[]},{"id":"pr-9002","pr":9002,"stage":"repair-pending","history":[]},{"id":"issue-77","issue":77,"lane":"pr","pr":9003,"stage":"rereview-pending","history":[]},{"id":"issue-78","issue":78,"lane":"pr","pr":9006,"stage":"repair-pending","history":[]},{"id":"issue-79","issue":79,"lane":"pr","pr":9007,"stage":"review-pending","history":[]},{"id":"pr-9004","pr":9004,"stage":"review-pending","history":[]},{"id":"pr-9005","pr":9005,"stage":"merged","history":[]}]}'
retire_landed_pr_units
[[ "$(field pr-9001 .stage)" == repair-pending ]] || fail 'an open PR unit must stay in its work stage'
[[ "$(field pr-9002 .stage)" == merged ]] || fail 'a PR merged outside the pipeline must retire as merged'
[[ "$(field issue-77 .stage)" == closed ]] || fail 'a PR closed outside the pipeline must retire as closed'
grep -Fqx '77:finish-first:pr-closed-label-reconcile' "$retire_routes" \
  && grep -Fqx '78:tracker:recut-parent-retired' "$retire_routes" \
  && grep -Fqx '79:needs-triage:pr-closed-requeue' "$retire_routes" \
  && ! grep -Fqx '79:ready-for-agent:pr-closed-requeue' "$retire_routes" \
  || fail "closed PR retirement did not restore the issue lane or tracker marker: $(cat "$retire_routes")"
[[ "$(field pr-9004 .stage)" == review-pending ]] || fail 'a PR missing from the open list but still OPEN must stay'
eval "$retire_saved_tick_prs"; eval "$retire_saved_pr_view"; eval "$retire_saved_issue_state"; eval "$retire_saved_issue_transition"; eval "$retire_saved_gh"
REPO="$retire_repo_saved"

# ---------- #4621：按 hotfix > opt > 普通 pipeline 让位；旧 waiter 不挡派发 ----------
priority_admission_case
priority_admission_pacing_case
priority_memory_case
rm -f "$LUNA_SLOTS"/wait-*
units '{"units":[{"id":"issue-9","lane":"pr","stage":"review-pending","history":[]},{"id":"issue-opt","lane":"pr","legacy_direct_main":true,"stage":"review-pending","history":[]},{"id":"issue-hp","hotpatch":true,"stage":"review-pending","history":[]}]}'
priority_gate_cpu_busy_real="$(declare -f cpu_busy)"
priority_gate_meminfo="$fixture/priority-gate-meminfo"; priority_gate_psi="$fixture/priority-gate-psi"
printf 'MemAvailable: 6291456 kB\n' > "$priority_gate_meminfo"
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$priority_gate_psi"
LUNA_PROC_MEMINFO="$priority_gate_meminfo"; LUNA_PROC_PSI_MEMORY="$priority_gate_psi"
LUNA_ADMIT_AVAIL_MB=3328; LUNA_CPU_TARGET=101; LUNA_MIN=0; LUNA_MAX=10; LUNA_AGE_ADMIT_SECONDS=1200
AUTOPI_PRIORITY_HOLD_MAX_SECONDS=1200
cpu_busy() { echo 90; }
unset LUNA_CPU_BUSY_AT LUNA_CPU_BUSY_VALUE
priority_gate_codex_runs_real="$(declare -f codex_runs)"; priority_gate_total_cap="$(luna_run_cap)"
PRIORITY_GATE_RUNS="$priority_gate_total_cap"; codex_runs() { printf '%s\n' "$PRIORITY_GATE_RUNS"; }
: > "$LUNA_SLOTS/wait-opt-$$"   # 本测试 shell 的 pid，即存活等待者
room_for issue-9 implement "" true false && fail 'ordinary dispatch admitted while total capacity is full and an opt run waits'
grep -q 'skip dispatch unit=issue-9 priority=normal (higher-priority run waiting at luna/zc gate: wait-opt-' "$A/scheduler.log" \
  || fail 'the priority hold left no record in scheduler.log'
room_for issue-opt review || fail 'an opt dispatch was held behind another opt waiter'
room_for issue-hp review || fail 'a hotpatch dispatch was held behind an opt waiter'
PRIORITY_GATE_RUNS=$((priority_gate_total_cap - 1))
room_for issue-9 implement "" true false || fail 'an opt waiter blocked normal dispatch while shared capacity was available'
PRIORITY_GATE_RUNS="$priority_gate_total_cap"
room_for issue-9 implement "" true false && fail 'an opt waiter did not hold normal dispatch when total capacity was full'
rm -f "$LUNA_SLOTS/wait-opt-$$"
: > "$LUNA_SLOTS/wait-hotfix-$$"
PRIORITY_GATE_RUNS=$((priority_gate_total_cap - 1)) # headroom for the host gate; the hold itself is what this line checks
room_for issue-9 implement "" true false || fail 'normal dispatch was held while hotfix admission was open'
room_for issue-opt implement "" true false && fail 'an opt dispatch was admitted while a higher-priority hotfix waits'
room_for issue-hp review || fail 'a hotpatch dispatch was held behind another hotfix waiter'
grep -q 'skip dispatch unit=issue-opt priority=opt (higher-priority run waiting at luna/zc gate: wait-hotfix-' "$A/scheduler.log" \
  || fail 'the hotfix hold of opt work left no record in scheduler.log'
set_unit issue-opt '.pr=123'
room_for issue-opt implement "" true false || fail 'a migrated unit kept opt priority after publishing its PR'
rm -f "$LUNA_SLOTS/wait-hotfix-$$"
room_for issue-9 review || fail 'dispatch did not resume after the wait file went away'
: > "$LUNA_SLOTS/wait-normal-$$"
room_for issue-9 review || fail 'a normal waiter must not hold other normal dispatches'
sleep 0.1 & gate_dead=$!; wait "$gate_dead"
kill -0 "$gate_dead" 2>/dev/null && fail "test setup: pid $gate_dead still alive"
: > "$LUNA_SLOTS/wait-hotfix-$gate_dead"
room_for issue-9 implement "" true false || fail 'a stale wait file of a dead wrapper blocked dispatch'
[[ -e "$LUNA_SLOTS/wait-hotfix-$gate_dead" ]] && fail 'a stale wait file was not dropped'
rm -f "$LUNA_SLOTS"/wait-*

: > "$A/scheduler.log"; : > "$A/alerts/waste.md"; : > "$LUNA_SLOTS/wait-opt-$$"
room_for issue-9 review || fail 'a live opt waiter held review'
touch -d "@$(($(date +%s) - 1300))" "$LUNA_SLOTS/wait-opt-$$"
TICK_PRIORITY_HOLD_EXPIRED=()
for pass in 1 2; do room_for issue-9 implement "" true false || fail 'an old opt waiter held dispatch'; done
[[ "$(grep -c 'priority hold expired for wait-opt-.* after .*s; normal dispatch resumes' "$A/scheduler.log")" == 1 ]] || fail 'expired waiter was not logged once per pass'
touch -d "@$(($(date +%s) - 60))" "$LUNA_SLOTS/wait-opt-$$"
PRIORITY_GATE_RUNS="$priority_gate_total_cap"
room_for issue-9 implement "" true false && fail 'a fresh opt waiter did not hold dispatch'
set_unit issue-9 ".priority_hold={since_epoch:$(( $(date +%s) - 1201 )),alerted:false}"
: > "$A/scheduler.log"; : > "$A/alerts/waste.md"
for pass in 1 2; do if room_for issue-9 implement "" true false; then fail 'a starved unit was admitted'; fi; done
[[ "$(grep -c 'PRIORITY-HOLD-STARVE unit=issue-9 waiter=wait-opt-' "$A/scheduler.log")" == 1 && "$(grep -c 'PRIORITY-HOLD-STARVE unit=issue-9 waiter=wait-opt-' "$A/alerts/waste.md")" == 1 ]] || fail 'starvation alert was not written once to both paths'
rm -f "$LUNA_SLOTS"/wait-*
unset PRIORITY_GATE_RUNS LUNA_PROC_MEMINFO LUNA_PROC_PSI_MEMORY LUNA_ADMIT_AVAIL_MB LUNA_CPU_TARGET LUNA_MIN LUNA_MAX LUNA_AGE_ADMIT_SECONDS AUTOPI_PRIORITY_HOLD_MAX_SECONDS
eval "$priority_gate_cpu_busy_real"; eval "$priority_gate_codex_runs_real"

# A normal start with no waiter passes the same host gate as bin/luna: low memory defers it with a dispatch why line, ample memory admits it.
host_meminfo="$fixture/host-gate-meminfo"; host_psi="$fixture/host-gate-psi"
host_runs_fn="$(declare -f codex_runs)"; host_cpu_fn="$(declare -f cpu_busy)"
codex_runs() { echo 0; }; cpu_busy() { echo 90; }; unset LUNA_CPU_BUSY_AT LUNA_CPU_BUSY_VALUE
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$host_psi"
units '{"units":[{"id":"issue-9","stage":"implement-pending","history":[]}]}'
rm -f "$LUNA_SLOTS"/wait-*; dispatch_why_clear issue-9; : > "$A/scheduler.log"
LUNA_PROC_PSI_MEMORY="$host_psi" LUNA_MIN=0 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_TARGET=101 LUNA_PROC_MEMINFO="$host_meminfo"
printf 'MemAvailable: 3072000 kB\n' > "$host_meminfo"
room_for issue-9 implement "" true false && fail 'a normal start with no waiter was admitted under low memory'
grep -q 'dispatch why unit=issue-9 gate=host-capacity' "$A/scheduler.log" || fail 'host-capacity deferral left no dispatch why line'
printf 'MemAvailable: 6291456 kB\n' > "$host_meminfo"
cpu_busy() { echo 0; }; unset LUNA_CPU_BUSY_AT LUNA_CPU_BUSY_VALUE
room_for issue-9 implement "" true false || fail 'a normal start was refused with ample memory'
# 11-13: CPU busy alone never defers a start (workers yield through CPUWeight=10); the dispatch CPU target stays settable.
cpu_busy() { echo 100; }; unset LUNA_CPU_BUSY_AT LUNA_CPU_BUSY_VALUE
room_for issue-9 implement "" true false || fail 'a normal start was refused for CPU busy alone with ample memory'
AUTOPI_DISPATCH_CPU_TARGET=85 room_for issue-9 implement "" true false && fail 'AUTOPI_DISPATCH_CPU_TARGET=85 did not defer a start at CPU 100'
cpu_busy() { echo 90; }; unset LUNA_CPU_BUSY_AT LUNA_CPU_BUSY_VALUE
rm -f "$host_meminfo"; : > "$A/scheduler.log"
room_for issue-9 implement "" true false && fail 'a normal start was admitted without a readable host memory sample'
grep -q 'host capacity:' "$A/scheduler.log" || fail 'missing host memory data left no host-capacity refusal'
unset LUNA_PROC_MEMINFO LUNA_PROC_PSI_MEMORY LUNA_MIN LUNA_MAX LUNA_ADMIT_AVAIL_MB LUNA_CPU_TARGET
eval "$host_runs_fn"; eval "$host_cpu_fn"

# Row 905 (part A): the dispatch hold's memory ask is backend-aware for a start already known to run on zcode — the
# unit's sticky implement provider, or a Codex quota hold (pick_implementer fails codex-assigned work over to zcode) —
# so the ask uses the zc measured peak (512 here after the floor) instead of the backend-less interim 800, while the
# admission cache never answers one backend's ask with another's.
zc_gate_meminfo="$fixture/zc-gate-meminfo"; zc_gate_psi="$fixture/zc-gate-psi"
printf 'MemAvailable: 6291456 kB\n' > "$zc_gate_meminfo"
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$zc_gate_psi"
zc_gate_slice="$fixture/zc-gate-slice"; rm -rf -- "$zc_gate_slice"; mkdir -p "$zc_gate_slice"
printf '%s\n' 4294967296 > "$zc_gate_slice/memory.high" # 4096 MB high
printf '%s\n' "$(( (4096 - 700) * 1048576 ))" > "$zc_gate_slice/memory.current" # 700 left: over the zc 512 peak, under the interim 800
mkdir -p "$AGENT_HOME/locks"
printf '%s\n' '{"backend":"zc","memory_peak_mb":400}' > "$AGENT_HOME/locks/execution-memory-peaks-backend.jsonl"
units '{"units":[{"id":"issue-zc","stage":"implement-pending","history":[],"implement_provider":"zcode"},{"id":"issue-cl","stage":"implement-pending","history":[],"implement_provider":"claude"},{"id":"issue-9","stage":"implement-pending","history":[]}]}'
LUNA_PROC_MEMINFO="$zc_gate_meminfo"; LUNA_PROC_PSI_MEMORY="$zc_gate_psi"; LUNA_WORKER_SLICE_DIR="$zc_gate_slice"
LUNA_MIN=0 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_TARGET=101
cpu_busy() { echo 90; }; unset LUNA_CPU_BUSY_AT LUNA_CPU_BUSY_VALUE
rm -f "$LUNA_SLOTS"/wait-*; : > "$A/scheduler.log"
room_for issue-zc implement "" true false || fail 'a sticky-zcode implement was held by the interim 800MB ask at 700MB left'
room_for issue-zc repair "" true false || fail 'a sticky-zcode repair was held by the interim 800MB ask at 700MB left'
room_for issue-9 implement "" true false && fail 'a provider-unknown implement passed the interim 800MB ask at 700MB left'
grep -q 'skip dispatch unit=issue-9 priority=normal (host capacity: worker slice 700MB left under memory.high < 800MB worker peak backend=- source=interim)' "$A/scheduler.log" \
  || fail 'the backend-less refusal did not name the interim peak'
room_for issue-cl implement "" true false && fail 'a sticky-claude implement rode the Codex rule into the zc ask'
printf '%s\n' "$(( $(date +%s) + 600 ))" > "$AGENT_HOME/codex-exhausted-until" # a Codex quota hold sends codex-assigned work to zcode
room_for issue-9 implement "" true false || fail 'under a Codex quota hold an implement was held by the interim ask at 700MB left'
room_for issue-cl implement "" true false && fail 'a sticky-claude implement rode the Codex hold into the zc ask'
rm -f "$AGENT_HOME/codex-exhausted-until"
# The admission cache keys on the backend: a backend-less hold must not answer a later zc ask, nor a zc admit a backend-less ask.
TICK_DISPATCH_PENDING_ACTIVE=true; TICK_PRIORITY_ADMISSION_CACHE=()
priority_admission_has_room normal 0 && fail 'a backend-less ask admitted at 700MB left under the interim 800'
[[ "$BOX_ROOM_WHY" == *'backend=- source=interim' ]] || fail "backend-less hold reason: $BOX_ROOM_WHY"
priority_admission_has_room normal 0 zc || fail 'the zc ask reused the backend-less hold'
TICK_PRIORITY_ADMISSION_CACHE=()
priority_admission_has_room normal 0 zc || fail 'the zc ask was refused at 700MB left with a 512MB peak'
priority_admission_has_room normal 0 && fail 'the backend-less ask reused the zc admit'
TICK_DISPATCH_PENDING_ACTIVE=false
unset LUNA_PROC_MEMINFO LUNA_PROC_PSI_MEMORY LUNA_MIN LUNA_MAX LUNA_ADMIT_AVAIL_MB LUNA_CPU_TARGET
LUNA_WORKER_SLICE_DIR="$fixture/no-slice"
rm -f "$AGENT_HOME/locks/execution-memory-peaks-backend.jsonl"

# factory_prs_only: sessions' PRs leave the ledger before any acting phase, and the orphan pass neither adopts nor closes them.
cfg_saved="$CFG"; CFG="$(jq '.factory_prs_only=true' <<<"$CFG")"
session_prs='[{"number":31,"labels":[],"headRefName":"agent/s","isDraft":false,"title":"s"},{"number":32,"labels":[{"name":"agent/ci-gated"}],"headRefName":"agent/issue-32","isDraft":true,"title":"f"},{"number":33,"labels":[{"name":"session-owned"}],"headRefName":"agent/issue-33","isDraft":false,"title":"c"},{"number":34,"labels":[],"headRefName":"agent/issue-34","isDraft":false,"title":"o"},{"number":35,"labels":[],"headRefName":"old","isDraft":false,"title":"i"}]'
# The live census is over 500 KB, past jqf's argv limit.
session_prs="$(jq -c --arg pad "$(printf '%70000s' '')" '.[0].body = $pad' <<<"$session_prs")"
tick_prs_saved="$(declare -f tick_prs)"; tick_prs() { printf '%s' "$session_prs"; }; tick_prs_prime() { :; }
units '{"units":[{"id":"pr-31","stage":"review","pr":31},{"id":"pr-32","stage":"review","pr":32},{"id":"issue-33","issue":33,"stage":"supervisor-review","pr":33},{"id":"issue-35","issue":35,"stage":"repair","pr":35},{"id":"issue-36","issue":34,"stage":"merged","pr":3}]}'
release_session_pr_units
[[ "$(jq -c '[.units[] | select(.stage=="parked" and .parked_reason=="session-owned") | .id]' "$UNITS")" == '["pr-31","issue-33"]' ]] \
  || fail "session-owned release parked $(jq -c '[.units[] | select(.stage=="parked") | .id]' "$UNITS")"
: > "$fixture/pr-ops"; rm -f "$A/orphan-check.epoch"; reconcile_orphan_prs || :
[[ ! -s "$fixture/pr-ops" ]] || fail "orphan pass touched a session PR: $(cat "$fixture/pr-ops")"
jq -e 'any(.units[]; .pr == 34) | not' "$UNITS" >/dev/null || fail 'orphan pass adopted a session PR'
CFG="$cfg_saved"; eval "$tick_prs_saved"

# merge-prep 的 TypeSafe 分类：key 已设但端点不可达时，必须回落到原有 CI 分类，结果与无 key 相同
classify_ci_failure() { # $1 = TYPESAFE_API_KEY value, empty for no key
  (
    jqf() { command jq "$@"; }
    main_gate_workflow() { echo ci; }
    main_red_failed_checks() { echo '[]'; }
    gh() { printf 'FAILED suite=fixture.test.sh\n'; }
    source <(sed -n '/^ci_classify_run() {/,/^}/p' "$script_dir/scheduler.d/merge-prep.sh")
    ZF_ENGINE_DIR="$script_dir/.."
    if [[ -n "$1" ]]; then export TYPESAFE_API_KEY="$1" TYPESAFE_BASE_URL=http://127.0.0.1:9; else unset TYPESAFE_API_KEY TYPESAFE_ENV_FILE; fi
    ci_classify_run '{"databaseId":9001,"attempt":1,"headSha":"'"$(printf 'a%.0s' {1..40})"'","status":"completed","conclusion":"failure"}' "$(printf 'a%.0s' {1..40})"
    printf '%s\n' "$CI_CLASS"
  )
}
ci_no_key="$(classify_ci_failure '')"
ci_unreachable="$(classify_ci_failure test-unreachable-key)"
[[ -n "$ci_no_key" && "$ci_unreachable" == "$ci_no_key" ]] || fail "merge-prep TypeSafe fallback changed CI class: no-key=$ci_no_key unreachable=$ci_unreachable"

# row 553：评审 checkout 被本地未推送修复挡住（issue-6965 循环 3 h）。领先 PR head 的修复快进推送并记历史；只快进到 origin/main 的分支转 supervisor。
jqf() { jq "$@"; }; STAMP=t; SAY_LINES=(); SUP_CALLS=()
say() { SAY_LINES+=("$*"); }
to_supervisor() { SUP_CALLS+=("$1|$2"); }
set_unit() { UNIT_EXPR="$2"; }
hist() { printf '.history += [{"stage":"%s"}]' "$1"; } # stub: the asserts read only the stage name
source <(sed -n '/^recover_local_ahead_head() {/,/^}/p' "$script_dir/scheduler.d/dispatch-queue.sh")
ahead_fixture="$fixture/local-ahead"; rm -rf "$ahead_fixture"; mkdir -p "$ahead_fixture"
command git init -q -b main "$ahead_fixture/source"
command git -C "$ahead_fixture/source" config user.name t
command git -C "$ahead_fixture/source" config user.email t@example.invalid
command git -C "$ahead_fixture/source" commit -q --allow-empty -m base
command git -C "$ahead_fixture/source" checkout -q -b agent/issue-41
command git -C "$ahead_fixture/source" commit -q --allow-empty -m PR-head
ahead_pr_head="$(command git -C "$ahead_fixture/source" rev-parse HEAD)"
command git init -q --bare "$ahead_fixture/remote.git"
command git -C "$ahead_fixture/source" remote add origin "$ahead_fixture/remote.git"
command git -C "$ahead_fixture/source" push -q origin main agent/issue-41
command git clone -q "$ahead_fixture/remote.git" "$ahead_fixture/clone"
command git -C "$ahead_fixture/clone" config user.name t
command git -C "$ahead_fixture/clone" config user.email t@example.invalid
command git -C "$ahead_fixture/clone" checkout -q -B agent/issue-41 origin/agent/issue-41
command git -C "$ahead_fixture/clone" commit -q --allow-empty -m real-repair
ahead_local="$(command git -C "$ahead_fixture/clone" rev-parse HEAD)"
ahead_gate_real="$(declare -f pr_branch_writer_gate)"; pr_branch_writer_gate() { return 0; }
recover_local_ahead_head pr-41 "$ahead_fixture/clone" "$ahead_pr_head" agent/issue-41 || fail 'local branch ahead of the PR head was not recovered'
[[ "$(command git --git-dir="$ahead_fixture/remote.git" rev-parse refs/heads/agent/issue-41)" == "$ahead_local" ]] || fail 'recovery did not fast-forward the PR branch to the local head'
[[ "$UNIT_EXPR" == *'"stage":"review-push-recovered"'* && ${#SUP_CALLS[@]} == 0 ]] || fail "recovery did not record review-push-recovered (expr=$UNIT_EXPR)"
command git clone -q "$ahead_fixture/remote.git" "$ahead_fixture/clone-main"
command git -C "$ahead_fixture/clone-main" config user.name t
command git -C "$ahead_fixture/clone-main" config user.email t@example.invalid
# (b) 分叉：本地提交既不在 PR head 之上，也不在 origin/main 之内 -> 转 supervisor，不推送
command git -C "$ahead_fixture/clone-main" checkout -q -B agent/issue-41 origin/main
command git -C "$ahead_fixture/clone-main" commit -q --allow-empty -m diverged
diverged_local="$(command git -C "$ahead_fixture/clone-main" rev-parse HEAD)"
SUP_CALLS=(); UNIT_EXPR=""
if recover_local_ahead_head pr-41 "$ahead_fixture/clone-main" "$ahead_local" agent/issue-41; then
  fail 'a diverged branch was pushed as recovered work'
fi
[[ "$(command git --git-dir="$ahead_fixture/remote.git" rev-parse refs/heads/agent/issue-41)" == "$ahead_local" ]] || fail 'a diverged branch moved the PR branch'
[[ ${#SUP_CALLS[@]} == 1 && "${SUP_CALLS[0]}" == "pr-41|PR head $ahead_local unavailable"* && -z "$UNIT_EXPR" ]] || fail "a diverged branch did not go to the supervisor (${SUP_CALLS[*]:-none})"
# (c) 瞬时：本地分支等于 PR head（拉取失败后 checkout 未拒绝）、或只是 origin/main 的祖先 -> 静默返回 1，不推送，不转 supervisor
SUP_CALLS=(); UNIT_EXPR=""
command git -C "$ahead_fixture/clone-main" checkout -q -B agent/issue-41 "$ahead_local"
if recover_local_ahead_head pr-41 "$ahead_fixture/clone-main" "$ahead_local" agent/issue-41; then fail 'a local branch equal to the PR head was treated as recovered'; fi
[[ ${#SUP_CALLS[@]} == 0 && -z "$UNIT_EXPR" ]] || fail "a local branch equal to the PR head reached the supervisor or history (${SUP_CALLS[*]:-none})"
command git -C "$ahead_fixture/clone-main" checkout -q -B agent/issue-41 origin/main
if recover_local_ahead_head pr-41 "$ahead_fixture/clone-main" "$ahead_local" agent/issue-41; then fail 'a branch at origin/main was treated as recovered'; fi
[[ ${#SUP_CALLS[@]} == 0 && -z "$UNIT_EXPR" && "$(command git --git-dir="$ahead_fixture/remote.git" rev-parse refs/heads/agent/issue-41)" == "$ahead_local" ]] || fail 'a branch at origin/main reached the supervisor or moved the PR branch'

eval "$ahead_gate_real"
)
scheduler_gate_run_case provider_priority
[[ "$scheduler_gate_case_matched" == true || -z "${SCHED_TEST_CASE:-}" ]] || fail "unknown SCHED_TEST_CASE='${SCHED_TEST_CASE}'"
echo 'scheduler-gates.test.sh: PASS'
