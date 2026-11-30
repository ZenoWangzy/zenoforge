source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/ci-stuck-unqueued.sh"

# 打开 PR census 的归一化与按需检查行在 tick-census.sh（pr_census_by_number / pr_census_checks_fill /
# repair_check_rows）：列表不再携带 statusCheckRollup，检查行按候选的 head SHA 单独取。

# 队头阻塞（2026-10-21 06:42）：车道每拍只看排序后的前 BATCH_MAX*3 个就绪单元（热修、critical、最老），82 个就绪里
# 前 12 个全在等 CI 或被挡，排在 21–60 位的绿单元从来轮不到看。对 ready-to-merge PR 子集批量取检查汇总再排序：
# 还没占到 CI 名额的（本拍不可能合）排到最后；其余同档内 CI 已出结论（绿/红）的先看，还在跑的其次。
# supervisor-owned 热修单元不进合并车道（update-branch、接管 pipeline-ci、gh pr merge 都不碰），
# 热修 supervisor 会话自己合；台账里留着它们做 census 与发布阻断计数。
merge_candidates() { # window → 就绪单元（每行一个 JSON）
  local rf prs_file bs="" bs_started=$SECONDS bs_t0=$SECONDS; rf="$(mktemp)" || return 0
  prs_file="$(mktemp)" || { rm -f -- "$rf"; return 0; }
  # Use the same light open-PR census for head/draft/mergeable, then fetch check rows per candidate head SHA
  # (one REST check-runs call per SHA, deduped in-process) before sorting all candidates.
  jqf -c '[.units[] | select(.stage=="ready-to-merge" and (.hold_handoff_waiting // false) == false and (.supervisor_owned // false) == false and (.pr // null) != null and (.lane // "") != "direct-main") | .pr | tostring] | unique' "$UNITS" > "$prs_file" \
    || { rm -f -- "$rf" "$prs_file"; return 0; }
  bs+=" ready_ids=$((SECONDS - bs_t0))s"; bs_t0=$SECONDS
  if [[ "$(jqf -r 'length' "$prs_file")" == 0 ]]; then
    printf '{}\n' > "$rf"
  else
    tick_prs | jqf --slurpfile prs "$prs_file" '[.[] | select((.number | tostring) as $n | $prs[0] | index($n) != null)]' | pr_census_by_number | pr_census_checks_fill > "$rf"
  fi
  bs+=" census=$((SECONDS - bs_t0))s"; bs_t0=$SECONDS
  jqf -e 'type == "object"' "$rf" >/dev/null 2>&1 || echo '{}' > "$rf"
  jqf -c --slurpfile r "$rf" '[.units[] | select(.stage=="ready-to-merge" and (.hold_handoff_waiting // false) == false and (.supervisor_owned // false) == false and (.pr // null) != null and (.lane // "") != "direct-main")]
    | sort_by([(if (.ci_wip_wait != null and .ci_wip_wait == .approved_sha) then 1 else 0 end),
        (if .hotpatch == true then 0 elif .critical == true then 1 else 2 end),
        ($r[0][(.pr | tostring)].ci // 2), (.merge_checked_epoch // 0), '"$(ready_since_epoch)"'])
    | .[0:'"$1"'] | map(. + {pr_open_head: ($r[0][(.pr | tostring)].head // null), pr_open_draft: $r[0][(.pr | tostring)].draft, pr_open_mergeable: $r[0][(.pr | tostring)].mergeable, pr_open_checks: ($r[0][(.pr | tostring)].checks // null)}) | .[]' "$UNITS"
  bs+=" sort_select=$((SECONDS - bs_t0))s"
  (( SECONDS - bs_started < 2 )) || say "merge detail build_steps${bs}"
  rm -f -- "$rf" "$prs_file"
}

# 冲突路径全集：对 main_sha 与 pr_head 跑 git merge-tree；head 不在本地对象库时先按 refs/pull/<pr>/head 取（66/84 条归因行曾因
# 对象缺失记成 unavailable）。stdout 每行一个路径；失败时 rc 1，stdout 只有一行原因。
merge_conflict_paths() { # main_sha pr_head [pr]
  local out rc=0
  [[ "$1" =~ $SHA_RE && "$2" =~ $SHA_RE ]] || { echo "no sha"; return 1; }
  [[ ! "${3:-}" =~ ^[0-9]+$ ]] || git -C "$ROOT" cat-file -e "$2^{commit}" 2>/dev/null \
    || timeout 60 git -C "$ROOT" fetch -q --no-write-fetch-head origin "refs/pull/$3/head" 2>/dev/null || :
  git -C "$ROOT" cat-file -e "$1^{commit}" 2>/dev/null && git -C "$ROOT" cat-file -e "$2^{commit}" 2>/dev/null || { echo "objects missing"; return 1; }
  out="$(git -C "$ROOT" merge-tree --write-tree --name-only "$1" "$2" 2>/dev/null)" || rc=$?
  (( rc <= 1 )) || { echo "merge-tree rc=$rc"; return 1; }
  (( rc == 1 )) || { echo "none (merge-tree clean)"; return 1; }
  sed -n '2,/^$/{/./p}' <<<"$out" | sort -u
}
# 归因行的冲突文件：对该行记录的 main_sha 与 pr_head 跑 git merge-tree，列前 5 个路径加总数；对象缺失或命令失败才 unavailable 并写原因。
merge_conflict_files() { # main_sha pr_head [pr]
  local out n
  out="$(merge_conflict_paths "$@")" || { [[ "$out" == none* ]] && echo "$out" || echo "unavailable ($out)"; return 0; }
  n="$(grep -c . <<<"$out" || :)"
  (( n > 0 )) || { echo "none (merge-tree clean)"; return 0; }
  echo "$(head -n 5 <<<"$out" | paste -sd, -) count=$n"
}

# 冲突的单元送修复：作废批准、留历史、给 repair 提示。合并车道两处发现冲突（checks 未齐时、合并失败后）共用；
# cause 同时进历史和日志，hint 各处自己的话（热修回迁 / 迁移编号）。
merge_conflict_to_repair() { # id pr cause repair_hint head
  local head="${5:-}" fresh files raw conflict_files paths attempts same_head rebase_hint extra=""
  # 已排队：上一次冲突送了 repair-pending 且其后没有 write-start。修复 worker 合并的是它开跑时的 main，再标一次（扫描+评审，
  # 或 main 又动了）只多记一次 merge-conflict，merge.conflict_repairs_per_day 把它算成又一次修复。
  if [[ "$(unit_field "$1" '(.stage // "") + " " + ([(.history // [])[] | select(.stage | IN("merge-conflict","write-start")) | .stage] | last // "")')" == "repair-pending merge-conflict" ]]; then
    say "merge-conflict PR#$2 ($3) already queued for repair at ${head:-unknown}; not flagged again"
    return 0
  fi
  # GitHub 的 CONFLICTING 常是过期事实（83 个冲突修复里 8 个没有真冲突）：再问一次当前 mergeability，已无冲突就服务端
  # update-branch 一次（按 unit/head 记账，写在台账行里），批准随后由 approval_carries 沿用。锁文件与迁移 PR、更新失败、
  # 仍冲突或未知都照旧派修复。
  if [[ "$head" =~ $SHA_RE && "$(unit_field "$1" '.conflict_update_head // empty')" != "$head" ]]; then
    set_unit "$1" ".conflict_update_head=$(js "$head")" || :
    fresh="$(gh pr view "$2" --json mergeable,headRefOid --jq '"\(.mergeable) \(.headRefOid)"' 2>/dev/null)"
    if [[ "$fresh" == "MERGEABLE $head" ]]; then
      raw="$(gh_pr_files_cached "$(gh_key_cache_repo)" "$2" "$head" 2>/dev/null)" || raw=""
      files="$(jqf -r '.[] | .filename' <<<"$raw" 2>/dev/null)" || files=""
      if [[ -n "$files" ]] && ! grep -qE '(^|/)(pnpm-lock\.yaml|package-lock\.json|yarn\.lock)$|(^|/)migrations/' <<<"$files" \
        && ci_update_branch "$2" "$head"; then
        set_unit "$1" "$(hist conflict-cleared "PR#$2 GitHub reports no conflict; update-branch at $head")"
        say "PR#$2 conflict already gone; update-branch requested at $head, approval carries on the new head"
        return 0
      fi
    fi
  fi
  conflict_files="$(merge_conflict_files "${MAIN_HEAD:-}" "$head" "$2")"
  # 第二次冲突起、且冲突文件全在热点文件类里：确定性解决并 push，不派 LLM 修复（见 conflict-resolve.sh）；否则照旧。
  if declare -F conflict_auto_resolve >/dev/null && paths="$(merge_conflict_paths "${MAIN_HEAD:-}" "$head" "$2")" \
    && conflict_auto_resolve "$1" "$2" "$head" "$paths"; then return 0; fi
  rebase_hint="$4"
  if [[ "$head" =~ $SHA_RE ]]; then
    attempts="$(unit_field "$1" '[(.history // [])[] | select(.merge_rebase_head != null)] | length')"; [[ "$attempts" =~ ^[0-9]+$ ]] || attempts=0
    same_head="$(unit_field "$1" "[(.history // [])[] | select(.merge_rebase_head == \"$head\")] | length")"; [[ "$same_head" =~ ^[0-9]+$ ]] || same_head=0
    if (( attempts >= 2 )); then
      if [[ "$(unit_field "$1" '.merge_rebase_alerted_head // empty')" != "$head" ]]; then
        printf '[%s] merge rebase exhausted PR#%s head=%s attempts=%s; no third rebase queued\n' "$STAMP" "$2" "$head" "$attempts" >> "$A/alerts/merge.md"
        set_unit "$1" "$(hist merge-rebase-exhausted "PR#$2 remains conflicting after $attempts rebase attempts at $head") | .merge_rebase_alerted_head=$(js "$head") | .approved_sha=null"
      fi
      say "merge rebase exhausted PR#$2 head=$head attempts=$attempts; no third rebase queued"
      return 0
    fi
    if (( same_head > 0 )); then
      say "merge rebase PR#$2 head=$head already attempted; not queued again"
      return 0
    fi
    rebase_hint="Rebase this PR branch onto origin/main, resolve conflicts preserving both sides, run only static checks, and publish with git push --force-with-lease origin HEAD:<branch>; PR CI runs the tests and provides the receipt."
    extra=" | .merge_rebase_pending=true | .merge_rebase_head=$(js "$head")"
  else
    extra=' | del(.merge_rebase_pending,.merge_rebase_head)'
  fi
  set_unit "$1" "$(hist merge-conflict "PR#$2 $3") | .history[-1].conflict_files=$(js "$conflict_files") | .approved_sha=null | .repair_hint=$(js "$rebase_hint") | .stage=\"repair-pending\"$extra" || return 0
  say "merge skipped PR#$2 ($3) -> repair-pending"
  [[ ! "$head" =~ $SHA_RE ]] || say "merge rebase queued PR#$2 head=$head attempt=$((attempts + 1))"
  say "merge-conflict-attribution unit=$1 pr=$2 pr_head=${head:-unknown} main_sha=${MAIN_HEAD:-unknown} conflicting_files=$conflict_files"
}

# 评审派发前的冲突分流：只读本拍已取的 open-PR census（TICK_PRS，不补取、不逐单元 gh）；census 说 CONFLICTING 才走
# merge_conflict_to_repair（它自带一次 GitHub 复核，按 unit/head 记账）。返回 0 = 已处理，调用方本拍跳过评审。
review_conflict_to_repair() { # id pr head
  [[ "$2" =~ ^[0-9]+$ && -n "${TICK_PRS:-}" ]] || return 1
  [[ "$(jqf -r --argjson p "$2" '[.[] | select(.number == $p) | .mergeable][0] // empty' <<<"$TICK_PRS")" == CONFLICTING ]] || return 1
  merge_conflict_to_repair "$1" "$2" "conflicts with main before review" "PR 与最新 main 冲突，评审前发现，评审只会落在合不进去的 head 上。git merge --no-edit origin/main，按两边意图解决冲突，只运行静态检查并 push，由 PR CI 验证。" "$3"
}

# 合入即写 awaiting-release（#4515 发布状态单一事实源）：unit 台账的 unit→issue 关系驱动，
# 不读 PR 正文。无 issue 的单元（外部 PR，关闭词由 GitHub 在合并时自动关票）无事可写。
# 写失败不回滚合入（PR 已在 main 上），告警到 alerts/merge.md 人工补 conclude_merged_run。
merge_lane_awaiting_release() { # ready-unit-json pr
  local issue before_state="" after_state=""
  issue="$(jqf -r '.issue // empty' <<<"$1")"
  [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 0
  before_state="$(scheduler_issue_state "$issue" 2>/dev/null | jqf -r '.state // "untracked"')" || before_state=""
  if scheduler_conclude_merged_pr "$issue" "$2" >>"$LOG" 2>&1; then
    after_state="$(scheduler_issue_state "$issue" 2>/dev/null | jqf -r '.state // "untracked"')" || after_state=""
    set_unit "$(jqf -r .id <<<"$1")" 'del(.awaiting_release_pending) | del(.awaiting_release_tries)'
    if [[ "$after_state" == awaiting-release && -n "$before_state" && "$before_state" != "$after_state" ]]; then
      say "issue #$issue entered awaiting-release at merge of PR#$2"
    else
      say "issue #$issue release handoff state=${after_state:-unknown} (previous=${before_state:-unknown}) after merge of PR#$2"
    fi
  else
    echo "[$STAMP] merged PR#$2 but the awaiting-release write for issue #$issue failed; rerun conclude_merged_run #$issue $2" >> "$A/alerts/merge.md"
    say "awaiting-release write failed for issue #$issue after PR#$2 merge"
  fi
  return 0
}

merge_live_luna_worker_for_clone() {
  local clone="$1" scratch="${WORKER_SCRATCH_ROOT:-${HOME:-/tmp}/.zenoforge/scratch}/luna" dir cwd pid
  [[ -d "$clone" && -d "$scratch" ]] || return 1
  for dir in "$scratch"/*; do
    [[ -d "$dir" && ! -e "$dir/rc" ]] || continue
    IFS= read -r cwd < "$dir/cwd" || continue
    [[ "$cwd" == "$clone" ]] || continue
    IFS= read -r pid < "$dir/wrapper.pid" || continue
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null || continue
    printf '%s' "${dir##*/}"
    return 0
  done
  return 1
}

# 10-29 事故：jqf 吞错后 check census 静默不可用约 2 小时，每拍只有一行不起眼的 skip。连续 2 拍
# census 缺失经 supervisor inbox 告警一次（append_once 按 episode 递增的 key 去重），恢复前不重发。
merge_census_watch() { # missed=1/0：本拍 merge lane 是否出现 check census unavailable
  local f="$A/merge-census-watch.json" streak alerted episode
  [[ -f "$f" ]] || printf '{"streak":0,"alerted":0,"episode":0}\n' > "$f"
  streak="$(jqf -r '.streak // 0' "$f")"; alerted="$(jqf -r '.alerted // 0' "$f")"; episode="$(jqf -r '.episode // 0' "$f")"
  if [[ "$1" == 1 ]]; then
    streak=$((streak + 1))
    if (( streak >= 2 && alerted == 0 )); then
      episode=$((episode + 1))
      if ( source "$SCHEDULER_AGENT_LIB" && supervisor_inbox_append_once "merge-census-down:$episode" \
        "merge-census-down check census 连续 ${streak} 拍不可用，合并车道整拍空转；根因多为上游坏 JSON，查 scheduler.log 当拍 jqf error 行" ) >/dev/null 2>&1; then
        alerted=1
      fi
    fi
  else
    streak=0; alerted=0
  fi
  jqf -cn --argjson streak "$streak" --argjson alerted "$alerted" --argjson episode "$episode" \
    '{streak:$streak,alerted:$alerted,episode:$episode}' | write_state "$f" || say "merge census watch: could not persist state"
}

# One merge pass at a time across the tick and the refill: the tick yields the ledger lock around its merge pass, so
# without this a refill pass could merge the same PR concurrently. MERGE_LANE_WAIT is the seconds to wait for the
# pass in progress (the tick waits; the refill passes 0 and skips).
run_merge_lane() { if declare -F aged_pr_admission_run >/dev/null 2>&1; then aged_pr_admission_run run_merge_lane_guarded "$@"; else run_merge_lane_guarded "$@"; fi; }

run_merge_lane_guarded() {
  local fd rc=0 owner="" status wait="${MERGE_LANE_WAIT:-120}"
  exec {fd}>"${A:-${TMPDIR:-/tmp}}/.merge-lane.lock" || return 1 # the build gate sources this file without the runtime dir
  if ! flock -w "$wait" "$fd"; then exec {fd}>&-; say "merge lane busy: pass skipped"; return 0; fi
  if [[ "${ZF_COORD:-off}" == on ]]; then
    owner="$(coord_new_owner)" || { exec {fd}>&-; return 3; }
    if coord_lane_acquire merge "$owner" "$wait"; then :; else
      status=$?; exec {fd}>&-
      if (( status == 1 )); then say "merge lane busy: pass skipped"; return 0; fi
      say "merge lane unavailable: pass skipped status=$status"; return "$status"
    fi
  fi
  [[ -z "${A:-}" ]] || date +%s > "$A/.merge-pass-epoch" # node_health merge_pass_gap_min: the last pass that held the lane, whoever ran it
  if [[ "${ZF_COORD:-off}" == on ]]; then
    local ZF_COORD_LANE=merge ZF_COORD_LANE_OWNER="$owner"; export ZF_COORD_LANE ZF_COORD_LANE_OWNER
  fi
  run_merge_lane_pass || rc=$?
  if [[ "${ZF_COORD:-off}" == on ]]; then coord_lane_release merge "$owner" || { status=$?; (( rc != 0 )) || rc=$status; }; fi
  exec {fd}>&-
  return "$rc"
}
# A unit that turned ready-to-merge after the tick's merge pass waited for the next full tick (about half a cycle).
# The refill runs one pass when such a unit exists, at most once per merge_refill_min_seconds (60: 440 of 661 refill gaps in 24h were under 120s, p90 pass cost 47s of the 300s limit).
# Nothing inside the pre-candidate stages can stop at the refill deadline (5 of 7 refill kills since 05:52Z, 2026-11-08), so check the budget between them.
merge_refill_budget_spent() { if declare -F aged_pr_admission_yield_requested >/dev/null 2>&1 && aged_pr_admission_yield_requested; then return 0; fi
  refill_stopped && return 0 # a refused ledger lock wait ended the refill; its one line is already in the log
  [[ "${TICK_LOCAL_REFILL:-false}" == true ]] && (( SECONDS >= ${AUTOPI_REFILL_LIMIT_SECONDS:-300} - 120 )) || return 1
  say "merge pass stopped before $1 at ${SECONDS}s: the refill budget is spent; the next refill resumes"
}
# A live merge station (loop.sh launches scheduler.sh --merge) owns the pass: the refill and the full tick skip theirs while a station pass
# started within the freshness window, and run it again when this loop is an older one that never launches the station or the station is stuck.
# Both ways go through run_merge_lane's flock, so a pass never runs beside another.
merge_station_fresh() { # 0 = a station pass started within the freshness window
  local at; at="$(cat "$A/.merge-station-epoch" 2>/dev/null)"
  [[ "$at" =~ ^[0-9]+$ ]] && (( $(date +%s) - at < ${AUTOPI_MERGE_STATION_FRESH_SECONDS:-600} ))
}
refill_merge_pass() {
  local now last min
  ! merge_station_fresh || return 0
  [[ "$(jqf -r .auto_merge <<<"$CFG")" == "true" ]] || return 0
  jqf -e 'any(.units[]; .stage == "ready-to-merge" and (.hold_handoff_waiting // false) == false
    and (.supervisor_owned // false) == false and (.pr // null) != null and (.lane // "") != "direct-main")' "$UNITS" >/dev/null || return 0
  min="$(jqf -r '.merge_refill_min_seconds // 60' <<<"$CFG")"; [[ "$min" =~ ^[0-9]+$ ]] || min=60
  now="$(date +%s)"; last="$(cat "$A/.refill-merge-epoch" 2>/dev/null || true)"; [[ "$last" =~ ^[0-9]+$ ]] || last=0
  (( now - last >= min )) || return 0
  ! merge_refill_budget_spent refill_merge_pass || return 0
  refill_room refill_merge_pass || return 0
  printf '%s\n' "$now" > "$A/.refill-merge-epoch"
  MERGE_LANE_WAIT=0 run_merge_lane
}
# scheduler.sh --merge: the merge lane alone, as its own process. It has no refill budget (TICK_LOCAL_REFILL is unset, so the budget stops above
# and refill_room never fire), takes no ledger lock for the pass (set_unit and units_update take it per write, as under the tick's yield) and
# starts no worker: no dispatch, no intake. One pass at a time across the tick, the refill and this entry stays with run_merge_lane's flock;
# MERGE_LANE_WAIT=0 makes this entry skip a pass already in progress instead of queueing behind it.
merge_entry() {
  local gh_calls rest_used
  cd "$ROOT" || { echo "scheduler: root $ROOT unavailable" >&2; return 1; }
  date +%s > "$A/.merge-station-epoch" # also while paused or busy: the tick and the refill must not start a second merger beside a live station
  if [[ -e "$PAUSE_FILE" ]]; then
    say "merge entry paused by $PAUSE_FILE: no merge"
    return 0
  fi
  if ! state_schema_ok; then
    say "state schema invalid; merge entry stopped before external actions"
    return 2
  fi
  tick_gh_calls_begin
  MAIN_HEAD="$(git -C "$ROOT" rev-parse -q --verify refs/remotes/origin/main 2>/dev/null)"
  # Same order as the tick: the supervisor-owned marking comes before the lane, which skips those units.
  mark_supervisor_owned_units
  release_session_pr_units
  if supervisor_marking_deferred; then
    say "merge entry held: supervisor-owned marking deferred"
  else
    MERGE_SCAN_NOWAIT=true MERGE_LANE_WAIT=0 run_merge_lane || :
  fi
  engine_batch_land || : # the Zenoforge engine PRs, behind engine_batch_land.enabled (scheduler.d/engine-batch-land.sh)
  gh_calls="$(tick_gh_calls_summary)"
  rest_used="$(tick_rest_usage_summary)"
  say "merge entry done secs=$SECONDS $gh_calls ended=$(date -u +%H:%M:%SZ) $rest_used"
  rm -f -- "$GH_TICK_CALLS_FILE" "$TICK_INTAKE_READS_FILE" "$TICK_INTAKE_READS_FILE.lock" "$TICK_INTAKE_READS_FILE.reached" 2>/dev/null || :
}
# A failed open-PR read left every candidate with no check rows, so the whole pass skipped and waited a round (2026-11-04: 10 PRs, 27 minutes).
# Read again inside the pass, bounded by its deadline. Only an empty read counts: a PR that is really red or pending has rows and never lands here.
merge_census_retry() {
  local try
  for try in 1 2 3; do
    [[ -z "${TICK_PRS:-}" ]] || return 0
    merge_refill_budget_spent census_retry && break
    say "merge census read failed; retry $try inside the pass"
    read -r -t "${MERGE_CENSUS_RETRY_WAIT:-2}" <> <(:) || :
    tick_prs >/dev/null 2>&1 || :
  done
}
# Candidate-pass timing (log only): each candidate's seconds go to the branch it took.
pass_step_begin() { PASS_STEP_T0=$SECONDS; }
pass_step_end() { # outcome pr
  local secs=$((SECONDS - PASS_STEP_T0))
  PASS_STEP_SECS[$1]=$(( ${PASS_STEP_SECS[$1]:-0} + secs ))
  PASS_STEP_COUNT[$1]=$(( ${PASS_STEP_COUNT[$1]:-0} + 1 ))
  (( secs > PASS_SLOW_SECS )) && { PASS_SLOW_SECS=$secs; PASS_SLOW_PR=$2; PASS_SLOW_OUTCOME=$1; } || :
}
pass_steps_line() { # "name=<secs>s/<count> ..." slowest first
  local k
  for k in "${!PASS_STEP_SECS[@]}"; do printf '%08d %s=%ss/%s\n' "${PASS_STEP_SECS[$k]}" "$k" "${PASS_STEP_SECS[$k]}" "${PASS_STEP_COUNT[$k]}"; done \
    | sort -rn | cut -d' ' -f2- | paste -sd' ' -
}
# The PR body is derived from the unit's report, rendered here once for the open and again for the refresh (PR 5650, 2026-11-08: a
# report that gained ## prior-art never reached the body, and the next review round was spent on the missing section).
source "$(dirname -- "${BASH_SOURCE[0]}")/pr-body.sh"

run_merge_lane_pass() {
  local scan_lock scan_skipped merge_max eval_sha gate_run suites grid glf gnet gtest tmpnr ready id pr adoption_pr_number approved head state branch adopted_head adopt_at adopted_label pre_merge_sha merge_sha merge_error merge_error_file merge_status checks red fails missing_required ready_at ready_sha rule_head rule_result rule_event rule_hint rule_actor rule_ok merge_result_errors merge_result_hint candidate_ids cands detail_started detail_elapsed candidate_pr candidate_head candidate_ref behind_main merge_head_fetch_started merge_head_fetch_elapsed merge_head_batch_ok=false carry red_out="" red_facts current_unit verified_by
  local merge_worker pin_status
  local -A merge_head_ref=()
  local -a merge_head_refspecs=() merge_head_refs=()
  if declare -F scheduler_scope_lib >/dev/null 2>&1; then
    scheduler_scope_lib gh-key-cache || return 1
  elif ! declare -F gh_key_cache_repo >/dev/null 2>&1; then
    source "${SCHEDULER_SCOPE_LIB_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d" && pwd -P)}/gh-key-cache.sh" || return 1
  fi
  # 所有 PR（含流水线 PR）都只由自己 head 上的必需检查把关，合并后由 main CI 验证；没有待验证批、没有合并后等裁决的 merging 态。
  # main 已完成的红裁决仍拦流水线 PR（pipe_open）；产品 PR 照旧不被脚本红拦（2026-10-20：15 个产品 PR 排队 3–22 小时）。
  local pipe_open=1 pipe_dep merged_count=0 mstate i
  MERGE_CENSUS_MISSED=0
  [[ "$(jqf -r .auto_merge <<<"$CFG")" == "true" ]] || return 0
  if ! jqf -e 'any(.units[]; .stage == "ready-to-merge" and (.hold_handoff_waiting // false) == false
      and (.supervisor_owned // false) == false and (.pr // null) != null and (.lane // "") != "direct-main")' "$UNITS" >/dev/null; then
    # The merge gate and PR census cannot change any outcome when the local queue
    # has no candidates. Keep the separate blocked-PR recovery path current.
    if jqf -e 'any(.units[]; .stage == "blocked-external" and .blocked_on == null
        and .size_recut_pending != true and ((.note // "") | contains("CONFLICTED") | not)
        and (.pr // null) != null)' "$UNITS" >/dev/null; then
      if git -C "$ROOT" fetch -q origin main 2>/dev/null; then
        MAIN_HEAD="$(git -C "$ROOT" rev-parse -q --verify refs/remotes/origin/main 2>/dev/null)"
      fi
      retry_blocked_units
    fi
    merge_census_watch 0
    return 0
  fi
  # fast_land_lane may advance main earlier in this tick; refresh the rule-lane and suite-gate base here.
  detail_started=$SECONDS
  if git -C "$ROOT" fetch -q origin main 2>/dev/null; then
    MAIN_HEAD="$(git -C "$ROOT" rev-parse -q --verify refs/remotes/origin/main 2>/dev/null)"
  fi
  detail_elapsed=$((SECONDS - detail_started))
  (( detail_elapsed < 2 )) || say "merge detail refresh_main=${detail_elapsed}s"
  merge_refill_budget_spent suite_gate_lookup && return 0
  merge_max="$(jqf -r '.batch_max // 4' <<<"$CFG")"
  [[ "$merge_max" =~ ^[1-9][0-9]*$ ]] || merge_max=4
  eval_sha=""; gate_run=""
  local candidate suites_gate=1
  merge_gate_suites_active || suites_gate=0
  # 取候选链上最新一个「已完成」的 run；更新的 [skip ci] 直落提交只有在跑的 run 时不让产品合并干等它（直落频繁会饿死车道）。
  local first_eval="" first_run="" run
  detail_started=$SECONDS
  if (( suites_gate )); then
    for candidate in $(gate_eval_sha); do
      [[ "$candidate" =~ $SHA_RE ]] || continue
      run="$(suites_run_for "$candidate")"
      [[ -n "$run" ]] || { [[ -z "$first_eval" ]] && first_eval="$candidate"; continue; }
      [[ -z "$first_run" ]] && { first_eval="$candidate"; first_run="$run"; }
      # 被取消的 run 不是裁决（去重会取消被取代的排队 run），继续往链上找
      if [[ "$(jqf -r '.status // empty' <<<"$run")" == completed && "$(jqf -r '.conclusion // empty' <<<"$run")" != cancelled ]]; then eval_sha="$candidate"; gate_run="$run"; break; fi
    done
    [[ -n "$eval_sha" ]] || { eval_sha="$first_eval"; gate_run="$first_run"; }
  fi
  detail_elapsed=$((SECONDS - detail_started))
  (( detail_elapsed < 2 )) || say "merge detail suite_gate_lookup=${detail_elapsed}s"
  merge_refill_budget_spent main_ci_classify && return 0
  say "merge stage main_ci_classify start"
  detail_started=$SECONDS
  ci_classify_run "$gate_run" "$eval_sha"
  detail_elapsed=$((SECONDS - detail_started))
  (( detail_elapsed < 2 )) || say "merge detail main_ci_classify=${detail_elapsed}s"
  suites="$(jqf -r '.conclusion // empty' <<<"$gate_run")"
  if [[ "$(jqf -r '.status // empty' <<<"$gate_run")" == completed && "$suites" == failure ]]; then
    local retry_record
    MAIN_RED_REVERTED=0; MAIN_RED_PENDING=0
    open_landed_red_unit "$eval_sha" "$CI_RUN_ID" "$CI_RUN_ATTEMPT"
    [[ "$CI_CLASS" != code ]] || main_red_attribution "$eval_sha" "$CI_RUN_ID" "$CI_RUN_ATTEMPT"
    [[ -f "$A/gate-net-rerun.json" ]] || echo '{}' > "$A/gate-net-rerun.json"
    retry_record="$(jqf_optional_file "$A/gate-net-rerun.json" -c --arg sha "$eval_sha" 'if has($sha) then .[$sha] else null end' 2>/dev/null)" || retry_record='{}'
    ci_failure_retry_status "$eval_sha" "$gate_run" "$retry_record"
    if (( MAIN_RED_REVERTED )); then
      CI_REASON="$CI_REASON; culprit reverted, awaiting $(main_gate_workflow) on the revert"
    elif [[ "$CI_RETRY_ACTION" == request ]]; then
      if jqf --arg sha "$eval_sha" --argjson record "$CI_RETRY_RECORD" \
        '.[$sha]=$record' "$A/gate-net-rerun.json" | write_state "$A/gate-net-rerun.json"; then
        if gh run rerun "$CI_RUN_ID" --failed >/dev/null 2>&1; then
          gh_commit_check_runs_invalidate "$eval_sha"
          CI_REASON="$CI_REASON; first-failure rerun requested (1/1), awaiting a later attempt"
        else
          CI_REASON="$CI_REASON; first-failure rerun request unconfirmed (1/1), awaiting server evidence"
        fi
      else
        CI_REASON="$CI_REASON; retry reservation failed, lane held"
      fi
    elif [[ "$CI_RETRY_ACTION" == observed && "$CI_CLASS" == code ]]; then
      if (( MAIN_RED_PENDING )); then CI_REASON="$CI_REASON; reproduction still running, main-red unit waits"
      else open_main_red_unit "$eval_sha" "$CI_RUN_ID" "$CI_RUN_ATTEMPT"; fi
    fi
  fi
  local pending_pass=0 hotpatch_pass=0
  if (( ! suites_gate )); then
    # 门禁已退役（工作流不在 origin/main 或 config 显式关闭）：不再等一个永远不会到来的 verdict，
    # 也不再每个 main 提交刷 GATE unknown；一次性行告警后流水线 PR 与产品 PR 一样只看自己 head 的检查。
    hotpatch_pass=1
    gate_note "$MERGE_GATE_SUITES_NOTE"
  else
    if [[ "$CI_CLASS" == unknown ]] && jqf -e --arg sha "$eval_sha" '
        type=="object" and .headSha==$sha and ($sha | test("^[0-9a-f]{40}$"))
        and (.databaseId | type=="number" and .>0 and floor==.)
        and (.conclusion==null or .conclusion=="")
        and (.status | IN("queued", "in_progress", "waiting", "pending", "requested"))
      ' <<<"$gate_run" >/dev/null; then pending_pass=1; fi
    if [[ "$CI_CLASS" == pass ]] || (( pending_pass )); then hotpatch_pass=1; fi
    if [[ "$CI_CLASS" != pass ]] && (( ! pending_pass )); then
      gate_note "GATE class=$CI_CLASS main=${eval_sha:-unknown} run=${CI_RUN_ID:-unknown}; $CI_REASON; merge lane held for pipeline PRs; product PRs still merge"
      pipe_open=0
    elif [[ "$suites" != "success" ]] && (( pipe_open )); then
      gate_note "GATE main=${eval_sha:-unknown} run=${CI_RUN_ID:-unknown} status=$(jqf -r .status <<<"$gate_run") — pipeline PRs merge on their own checks; main CI verifies after merge"
    elif (( pipe_open )); then
      gate_note "GATE main=$eval_sha suites=success — merge lane open"
    fi
  fi

  # 候选的检查行由 merge_candidates 按各候选的 head SHA 单独取（tick_pr_check_runs，REST check-runs），不再随批量 gh pr list 下发；合并仍用 --match-head-commit 钉住 head。
  merge_refill_budget_spent candidate_build && return 0
  say "merge stage candidate_build start"
  tick_prs_prime
  merge_census_retry
  detail_started=$SECONDS
  cands="$(merge_candidates "$((merge_max * 3))")"
  candidate_ids="$(jqf -cs '[.[] | select(type=="object") | .id] | unique' <<<"$cands")"
  # The scan time only rotates which candidates come first. The station (MERGE_SCAN_NOWAIT) does not queue for the ledger lock here: a tick that holds it
  # for minutes would hold the merge back, and the merge is what the station is for. A busy lock skips the record; the later writes still wait for it.
  scan_lock=false; scan_skipped=false
  if [[ "${MERGE_SCAN_NOWAIT:-false}" == true && "${SCHED_LOCK_HELD:-false}" != true ]]; then
    if acquire_scheduler_lock; then scan_lock=true; else scan_skipped=true; say "merge scan time not recorded: ledger lock busy"; fi
  fi
  if [[ "$scan_skipped" != true ]] && jqf -e 'length > 0' <<<"$candidate_ids" >/dev/null; then
    units_update --slurpfile ids <(printf '%s' "$candidate_ids") --argjson checked "$NOW_EPOCH" \
      '.units |= map(if (.id as $id | $ids[0] | index($id)) != null then .merge_checked_epoch=$checked else . end)' \
      || { [[ "$scan_lock" != true ]] || release_scheduler_lock; detail_elapsed=$((SECONDS - detail_started)); (( detail_elapsed < 2 )) || say "merge detail candidate_build=${detail_elapsed}s"; say "merge lane stopped: could not record the current candidate scan"; return 0; }
  fi
  [[ "$scan_lock" != true ]] || release_scheduler_lock
  detail_elapsed=$((SECONDS - detail_started))
  (( detail_elapsed < 2 )) || say "merge detail candidate_build=${detail_elapsed}s"
  # Fetch all bounded candidate heads in one GitHub round trip. The census SHA
  # remains authoritative: if a PR moves after the census, its fetched ref will
  # not match and that candidate waits for the next pass.
  merge_head_fetch_started=$SECONDS
  while IFS=$'\t' read -r candidate_pr candidate_head; do
    [[ "$candidate_pr" =~ ^[1-9][0-9]*$ && "$candidate_head" =~ $SHA_RE ]] || continue
    candidate_ref="refs/autopi/merge-candidates/$NOW_EPOCH/$candidate_pr"
    merge_head_ref["$candidate_pr"]="$candidate_ref"
    merge_head_refs+=("$candidate_ref")
    merge_head_refspecs+=("+refs/pull/$candidate_pr/head:$candidate_ref")
  done < <(jqf -sr '.[] | select((.pr | type) == "number" and (.pr_open_head | type) == "string") | [.pr,.pr_open_head] | @tsv' <<<"$cands")
  if (( ${#merge_head_refspecs[@]} > 0 )) \
      && git -C "$ROOT" fetch -q --no-tags origin "${merge_head_refspecs[@]}" 2>/dev/null; then
    merge_head_batch_ok=true
  elif (( ${#merge_head_refspecs[@]} > 0 )); then
    say "merge candidate head batch fetch incomplete; validating candidates individually"
  fi
  merge_head_fetch_elapsed=$((SECONDS - merge_head_fetch_started))
  (( merge_head_fetch_elapsed < 2 )) || say "merge detail candidate_head_fetch=${merge_head_fetch_elapsed}s"
  detail_started=$SECONDS
  declare -gA PASS_STEP_SECS=() PASS_STEP_COUNT=(); PASS_SLOW_SECS=-1; PASS_SLOW_PR=""; PASS_SLOW_OUTCOME=""
  while IFS= read -r ready; do
    [[ -z "$ready" || "$ready" == "null" ]] && break; if declare -F aged_pr_admission_yield_requested >/dev/null 2>&1 && aged_pr_admission_yield_requested; then break; fi
    tick_prs_prime
    id="$(jqf -r .id <<<"$ready")"; pr="$(jqf -r .pr <<<"$ready")"
    if declare -F aged_pr_reserved >/dev/null 2>&1 && aged_pr_reserved "$pr" "$(jqf -r '.issue // empty' <<<"$ready")"; then continue; fi
    pass_step_begin
    refill_stopped && break # a merge whose ledger write is refused would leave a merged PR unrecorded
    # The kill counts from the refill's start, and one merge with its ledger writes took 27 to 45s on 2026-11-07.
    if [[ "${TICK_LOCAL_REFILL:-false}" == true ]] && (( SECONDS >= ${AUTOPI_REFILL_LIMIT_SECONDS:-300} - 90 )); then
      say "merge pass deadline after ${SECONDS}s: PR#$pr and later wait for the next pass"
      break
    fi
    if merge_worker="$(merge_live_luna_worker_for_clone "$WT_ROOT/wt-$id")"; then
      say "merge PR#$pr held: worker $merge_worker still running"
      pass_step_end held-worker "$pr"; continue
    fi
    checks="$(jqf -c '.pr_open_checks // null' <<<"$ready")"
    if [[ "$checks" == null && "${TICK_PR_STATE[$pr]:-}" != MERGED && "${TICK_PR_STATE[$pr]:-}" != CLOSED ]]; then
      say "merge skipped PR#$pr (check census unavailable)"
      MERGE_CENSUS_MISSED=1
      pass_step_end skipped-census "$pr"; continue
    fi
    # Fair bounded scans rotate past repeatedly blocked candidates; their scan time was written as one ledger update above.
    approved="$(jqf -r '.approved_sha // empty' <<<"$ready")"
    head="$(jqf -r '.pr_open_head // empty' <<<"$ready")"
    if [[ "$head" =~ $SHA_RE ]]; then
      state=OPEN
    elif [[ -n "${TICK_PR_STATE[$pr]:-}" ]]; then
      state="${TICK_PR_STATE[$pr]}"
    else
      state="$(pr_view "$pr" state)"
      [[ -n "$state" ]] && TICK_PR_STATE["$pr"]="$state"
    fi
    if [[ "$state" == "MERGED" || "$state" == "CLOSED" ]]; then
      [[ "$state" == MERGED ]] && state=merged || state=closed
      set_unit "$id" "$(hist pr-"$state" "outside the merge lane") | .stage=\"$state\""
      say "unit=$id PR#$pr already $state; left the merge lane"
      pass_step_end left-lane "$pr"; continue
    fi
    if ! jqf -e '(.stacked_on == null) or (.stacked_on_released == true)' <<<"$ready" >/dev/null; then
      say "merge skipped PR#$pr (stacked predecessor has not completed its release cycle)"
      pass_step_end skipped-stacked "$pr"; continue
    fi
    if [[ -n "${READIED_PRS[$pr]:-}" ]]; then say "merge skipped PR#$pr (readied this pass; CI starts now)"; pass_step_end skipped-readied "$pr"; continue; fi
    [[ "$head" =~ $SHA_RE ]] || head="$(pr_view "$pr" headRefOid)"
    # 先沿用批准再跳过 draft：slot_sync 的 update-branch 会换 draft 的 head，不沿用的话 gated_ready 永远不 ready 它
    if [[ "$approved" =~ $SHA_RE && "$head" =~ $SHA_RE && "$head" != "$approved" ]] && approval_carries "$pr" "$approved" "$head"; then
      # 门控单元的 ready 证据跟批准换到同一 head：update-branch 的新 head 晚于原 ready 事件才存在，新 head 的检查必然
      # 晚于旧 ci_ready_at 启动，旧时间下限对新 head 依然成立，不重开 ready 也不重跑检查。不换的话 ready 门永远在等
      # 旧 head 的证据（2026-11-03：批准沿用后每拍 merge skipped ready_for_review evidence missing，PR 卡 40+ 分钟）。
      carry="$(hist approval-carried "clean main merge $head on approved $approved") | .approved_sha=$(js "$head")"
      if [[ "$(jqf -r '.gated // false' <<<"$ready")" == true && -n "$(jqf -r '.ci_ready_at // empty' <<<"$ready")" ]]; then
        carry="$carry | .ci_ready_sha=$(js "$head")"
        ready="$(jqf --arg sha "$head" '.ci_ready_sha=$sha' <<<"$ready")"
      fi
      set_unit "$id" "$carry"
      say "approval carried PR#$pr $approved -> $head (clean update-branch merge)"
      post_approved_status "$id" "$head"
      approved="$head"
    fi
    # Only an approved head can win a CI slot, so a draft with no approval goes to review below instead of waiting forever.
    if [[ "$(jqf -r '.pr_open_draft // false' <<<"$ready")" == true && "$approved" =~ $SHA_RE && "$head" =~ $SHA_RE && "$head" == "$approved" ]]; then say "merge skipped PR#$pr (draft, waiting for its CI slot)"; pass_step_end skipped-draft "$pr"; continue; fi
    if [[ ! "$head" =~ $SHA_RE ]]; then say "merge skipped PR#$pr (head unreadable; unit left unchanged)"; pass_step_end skipped-head-unreadable "$pr"; continue; fi
    if [[ ! "$approved" =~ $SHA_RE || "$head" != "$approved" ]]; then
      # 批准绑定的 head 已变（或旧台账无绑定）：新提交必须先评审，不能带着旧批准合并。
      set_unit "$id" "$(hist approval-stale "approved=${approved:-none} head=${head:-unknown}") | .stage=\"rereview-pending\""
      say "merge skipped PR#$pr (head ${head:-unknown} != approved ${approved:-none}) -> rereview-pending"
      pass_step_end rereview "$pr"; continue
    fi
    # #4484：非 agent 分支的接管 PR，重活 job 的 if 只认 agent/issue- 前缀或 pipeline-ci 标签，不打标签
    # 就永远拿不到必需检查。首次接管确保产生 labeled 事件并记录时间下限；已有同名标签时先移除再加回，
    # 因为 gh pr edit --add-label 对已有标签是 no-op，不会启动 policy 与重活检查。之后新 head 的
    # synchronize/update-branch 事件已开 CI，沿用原下限，避免把已经启动的检查误判为过期。
    branch="$(jqf -r '.branch // empty' <<<"$ready")"
    adopted_head="$(unit_field "$id" '.ci_adopt_head // empty')"
    adopt_at="$(unit_field "$id" '.ci_adopt_at // empty')"
    if [[ -n "$branch" && ! "$branch" =~ $GATED_BRANCH_RE && "$adopted_head" != "$head" && "$(jqf -r '.supervisor_owned // false' <<<"$ready")" != true ]]; then
      if [[ -n "$adopt_at" ]]; then
        # The label already triggered CI for the prior head; synchronize/update-branch started
        # fresh checks for this head. Keep the original floor rather than resetting it after
        # those runs have already started.
        set_unit "$id" ".ci_adopt_head=$(js "$head")"
        say "adopt PR#$pr: $PIPELINE_CI_LABEL retained for new head; synchronize CI supplies fresh checks"
      else
        ensure_pipeline_ci_label
        adoption_pr_number="$pr"
        adopted_label="$(tick_prs | jqf -r --arg pr "$adoption_pr_number" --arg label "$PIPELINE_CI_LABEL" '[.[] | select((.number | tostring) == $pr) | .labels[]?.name] | any(.[]; . == $label)')"
        if tick_prs_changed \
          && { [[ "$adopted_label" != true ]] || gh pr edit "$pr" --remove-label "$PIPELINE_CI_LABEL" >/dev/null 2>&1; } \
          && gh pr edit "$pr" --add-label "$PIPELINE_CI_LABEL" >/dev/null 2>&1; then
          gh_commit_check_runs_invalidate "$head"
          set_unit "$id" "$(hist ci-adopt "non-agent branch gets a fresh $PIPELINE_CI_LABEL labeled event; heavy PR CI starts") | .ci_adopt_head=$(js "$head") | .ci_adopt_at=$(js "$STAMP")"
          say "adopt PR#$pr: $PIPELINE_CI_LABEL label event started branch policy and heavy gates"
        else
          say "merge skipped PR#$pr ($PIPELINE_CI_LABEL label event setup failed; retried next pass)"
        fi
      fi
      pass_step_end adopt-pipeline-ci "$pr"; continue
    fi
    [[ "$checks" != null && -n "$checks" ]] || { say "merge skipped PR#$pr (check census unavailable)"; MERGE_CENSUS_MISSED=1; pass_step_end skipped-census "$pr"; continue; }
    fails="$(jqf -r '[.[] | select(.bucket == "fail") | .name] | sort | join(",")' <<<"$checks" 2>/dev/null || true)"
    if [[ -n "$fails" ]] && park_ci_red_for_main_red "$id" "$pr" "$head" "$checks"; then pass_step_end ci-red-main-park "$pr"; continue; fi
    if [[ -n "$fails" ]] && ci_dagger_engine_loss_red "$id" "$head" "$fails" "$checks"; then ci_red "$id" "$pr" "$head" "$fails" dagger-engine-loss; pass_step_end runner-infra-red "$pr"; continue; fi
    if [[ -n "$fails" ]] && ci_red_behind_main_hop "$id" "$pr" "$head" "$fails"; then pass_step_end ci-red-behind-main-update "$pr"; continue; fi
    if [[ -n "$fails" && "$(jqf -r '.ci_test_checked // empty' <<<"$ready")" != "$head:$fails" ]]; then
      set_unit "$id" ".ci_test_checked=$(js "$head:$fails")"
      red_out="${CI_DAGGER_LOG_RED_OUT:-$(ci_test_red_checks "$checks")}"; red="$(head -n1 <<<"$red_out" | cut -f1)"; red_facts="$(tail -n +2 <<<"$red_out")"
      if [[ -n "$red" ]]; then
        if ci_stale_base_hop "$id" "$pr" "$head" "$red_facts"; then pass_step_end ci-stale-base-hop "$pr"; continue; fi
        set_unit "$id" ".ci_facts_head=$(js "$head") | .ci_facts=$(js "$red_facts")"
        say "triage PR#$pr head ${head:0:9}: $(ci_triage "$head" "$red_facts") (verdict only; routing unchanged)"
        cancel_branch_runs "$(jqf -r '.branch // empty' <<<"$ready")" "tests already red; repair pushes a new head" || :
        set_unit "$id" "$(hist ci-test-red "$red") | .history[-1].tests=$(ci_red_tests "$red_facts" "$red") | .approved_sha=null | .repair_hint=$(js "PR head $head 的必需检查已有测试失败：${red}。用 gh pr checks $pr 与失败 job 日志定位：读取日志用 gh api --allow-escape-sequences repos/{owner}/{repo}/actions/jobs/<job id>/logs，绝不要用 gh run view --log；${CI_REPRO_RULE}；本 PR 引起的就修并补回归测试；确属与本 PR 无关的环境故障就不改代码，在报告里写明证据。$(ci_fact_hint "$head" "$red_facts")") | .stage=\"repair-pending\""
        set_unit "$id" ".history[-1].head=$(js "$head")"
        say "merge skipped PR#$pr (tests failed in: $red) -> repair-pending without waiting for the other checks or a rerun"
        pass_step_end repair-tests-red "$pr"; continue
      fi
    fi
    if ! jqf -e 'length > 0 and all(.[]; .bucket != "pending")' <<<"$checks" >/dev/null; then
      # 冲突的 PR GitHub 不跑 pull_request CI，checks 永远 pending；以前只在合并失败后才查冲突，于是永远等下去
      # （2026-10-20 热修回迁 pr-3588 已批准却 CONFLICTING）。checks 未齐时先看是否冲突，冲突就派修复合 main。
      candidate_ref="${merge_head_ref[$pr]:-}"
      if [[ "$merge_head_batch_ok" == true && -n "$candidate_ref" ]]; then
        candidate_head="$(git -C "$ROOT" rev-parse --verify "${candidate_ref}^{commit}" 2>/dev/null || true)"
        [[ "$candidate_head" == "$head" ]] || { say "merge skipped PR#$pr (head moved after census)"; pass_step_end skipped-head-moved "$pr"; continue; }
        state="$(jqf -r '.pr_open_mergeable // empty' <<<"$ready")"
        [[ -n "$state" ]] || state="$(tick_pr_mergeable "$pr" 2>/dev/null || true)"
      else
        state="$(tick_pr_mergeable "$pr")"
      fi
      if [[ "$state" == CONFLICTING ]]; then
        merge_conflict_to_repair "$id" "$pr" "conflicts with main; CI cannot start" "PR 与最新 main 冲突，GitHub 不会跑 CI 也拒绝合并。git merge --no-edit origin/main，按两边意图解决冲突（热修回迁以生产已验证行为为准），只运行静态检查并 push，由 PR CI 验证。" "$head"
        pass_step_end conflict-repair "$pr"; continue
      fi
      if ci_stuck_unqueued_pending "$id" "$pr" "$head" "$branch"; then pass_step_end stuck-unqueued "$pr"; continue; fi
      # A completed failure is a failure even while other checks still run; only pending or unreadable rows are "pending or unavailable".
      if [[ -n "$fails" ]]; then say "merge skipped PR#$pr (check failed: $fails; other checks still pending)"
      else say "merge skipped PR#$pr (checks pending or unavailable)"; fi
      pass_step_end skipped-pending "$pr"; continue
    fi
    red="$(jqf -r '[.[] | select(.bucket=="fail" or .bucket=="cancel") | .name] | unique | join(", ")' <<<"$checks")"
    if [[ -n "$red" ]]; then
      if jqf -e 'any(.[]; .bucket == "fail")' <<<"$checks" >/dev/null; then
        if ci_cancelled_upstream "$checks"; then
          if [[ "$(unit_field "$id" '.ci_wip_wait // empty')" == "$head" ]]; then say "merge skipped PR#$pr (CI waits for a WIP slot)"
          else ci_cancelled "$id" "$pr" "$head" "$red" upstream; fi
        else ci_red "$id" "$pr" "$head" "$red"; fi
      elif [[ "$(unit_field "$id" '.ci_wip_wait // empty')" == "$head" ]]; then say "merge skipped PR#$pr (CI waits for a WIP slot)"
      else ci_cancelled "$id" "$pr" "$head" "$red"; fi
      pass_step_end ci-red "$pr"; continue
    fi
    if [[ "$(jqf -r '.gated // false' <<<"$ready")" == true ]]; then
      ready_at="$(jqf -r '.ci_ready_at // empty' <<<"$ready")"
      ready_sha="$(jqf -r '.ci_ready_sha // empty' <<<"$ready")"
      if [[ -z "$ready_at" || "$ready_sha" != "$head" ]]; then
        say "merge skipped PR#$pr (ready_for_review evidence missing for approved head)"
        pass_step_end skipped-ready-evidence "$pr"; continue
      fi
      missing_required="$(required_checks_without_pass "$checks" "$ready_at")"
    else
      # #4484：接管（打 pipeline-ci 标签）前的旧绿行不算数，时间下限同门控 ready_for_review 语义；
      # 标签留在 PR 上，所以后续 synchronize/update-branch 已触发同一批检查；保留首次 labeled 时间下限。
      adopt_at="$(jqf -r '.ci_adopt_at // empty' <<<"$ready")"
      missing_required="$(required_checks_without_pass "$checks" "$adopt_at")"
    fi
    if [[ -n "$missing_required" ]]; then
      # #4484：聚合 job 定义在分支自带的 workflow 里，先于它创建的分支永远没有这一行。不是无限等：
      # 落后 main 且干净就服务端 update-branch（新 head 带上聚合 job 与 label 条件，批准由
      # approval_carries 沿用），冲突照旧派修复合 main；只在真正转移时记账，每个 head 一次，
      # 转不动的由 ready-to-merge SLO 升级。
      behind_main=false
      candidate_ref="${merge_head_ref[$pr]:-}"
      if [[ "$merge_head_batch_ok" == true && -n "$candidate_ref" ]]; then
        candidate_head="$(git -C "$ROOT" rev-parse --verify "${candidate_ref}^{commit}" 2>/dev/null || true)"
        if [[ "$candidate_head" == "$head" && -n "$MAIN_HEAD" ]] \
            && ! git -C "$ROOT" merge-base --is-ancestor "$MAIN_HEAD" "$head" 2>/dev/null; then
          behind_main=true
        fi
        state="$(jqf -r '.pr_open_mergeable // empty' <<<"$ready")"
        [[ -n "$state" || "$behind_main" != true ]] || state="$(tick_pr_mergeable "$pr" 2>/dev/null || true)"
      elif pr_behind_main "$pr" "$head"; then
        behind_main=true
        state="$(tick_pr_mergeable "$pr")"
      fi
      if [[ "$(unit_field "$id" '.ci_sync_head // empty')" != "$head" && "$behind_main" == true ]]; then
        if [[ "$state" == MERGEABLE ]] && ci_update_branch "$pr" "$head"; then
          set_unit "$id" "$(hist ci-sync-update-branch "required checks missing: $missing_required") | .ci_sync_head=$(js "$head")"
          say "merge skipped PR#$pr (required checks without a real pass: $missing_required) -> update-branch refreshes the branch workflows"
          pass_step_end update-branch "$pr"; continue
        fi
        if [[ "$state" == CONFLICTING ]]; then
          set_unit "$id" ".ci_sync_head=$(js "$head")"
          merge_conflict_to_repair "$id" "$pr" "required checks never ran; branch conflicts with main" "PR 长期拿不到必需检查且与最新 main 冲突。git merge --no-edit origin/main，按两边意图解决冲突，只运行静态检查并 push，由 PR CI 验证。" "$head"
          pass_step_end conflict-repair "$pr"; continue
        fi
      fi
      say "merge skipped PR#$pr (required checks without a real pass: $missing_required)"
      pass_step_end skipped-required-checks "$pr"; continue
    fi
    pipe_dep=0
    jqf -e 'any(.[]; .name | startswith("Pipeline suites") or . == "Select pipeline-suite scope")' <<<"$checks" >/dev/null && pipe_dep=1
    if (( pipe_dep && ! pipe_open )); then
      mstate="$(jqf -r '.pr_open_mergeable // empty' <<<"$ready")"
      [[ -n "$mstate" ]] || mstate="$(tick_pr_mergeable "$pr" 2>/dev/null || true)"
      if [[ "$mstate" == CONFLICTING ]]; then
        merge_conflict_to_repair "$id" "$pr" "conflicts with main; pipeline-path changes include files deleted from main" "PR 与最新 main 冲突，且 main 已删除 PR 涉及的 pipeline 文件。git merge --no-edit origin/main，丢弃 main 已删除文件上的改动，保留其余改动，按两边意图解决剩余冲突，只运行静态检查并 push，由 PR CI 验证。" "$head"
        pass_step_end conflict-repair "$pr"; continue
      fi
      if (( hotpatch_pass )) && [[ "$(jqf -r '.hotpatch // false' <<<"$ready")" == true ]]; then
        say "merge PR#$pr hot patch while main suites are pending (not red)"
      else
        say "merge skipped PR#$pr (touches pipeline paths; pipeline merges held)"; pass_step_end skipped-pipeline-paths "$pr"; continue
      fi
    fi
    # 先取当前 PR ref 并确认它仍是刚才审核/批准的 head，再对这个固定 SHA 执行同一规则判定（#4548 CTO 裁决
    # 2026-10-29）：原样复用 rule-lane.sh，actor 与 direct-main 同源取合并身份——supervisor 起拍
    # （ZF_AGENT_NAME=supervisor）时非 unit 分支的 PR 走规则通道，按 2026-10-31 裁决做语法检查；
    # unit worker 的分支（agent/issue-*、agent/auto-issue-*、factory/*、hand/*）无论环境一律按 unit 判定，
    # 改到规则文件即拒、PR 留修复说明并转 supervisor 队列。
    candidate_ref="${merge_head_ref[$pr]:-}"
    if [[ -z "$candidate_ref" ]]; then
      say "merge skipped PR#$pr (rule diff unavailable)"
      pass_step_end skipped-rule-diff "$pr"; continue
    fi
    if [[ "$merge_head_batch_ok" != true ]] \
        && ! git -C "$ROOT" fetch -q --no-tags origin "+refs/pull/$pr/head:$candidate_ref" 2>/dev/null; then
      say "merge skipped PR#$pr (rule diff unavailable)"
      pass_step_end skipped-rule-diff "$pr"; continue
    fi
    rule_head="$(git -C "$ROOT" rev-parse --verify "$candidate_ref^{commit}" 2>/dev/null || true)"
    if [[ "$rule_head" != "$head" ]]; then
      say "merge skipped PR#$pr (rule diff head moved)"
      pass_step_end skipped-rule-diff "$pr"; continue
    fi
    case "$branch" in
      agent/issue-*|agent/auto-issue-*|factory/*|hand/*) rule_actor="unit:${branch}" ;;
      *) rule_actor="${ZF_AGENT_NAME:-unit}" ;;
    esac
    if rule_result="$(cd "$ROOT" && ZF_AGENT_NAME="$rule_actor" bash "${ZF_ENGINE_DIR:-$ROOT/engine}/rule-lane.sh" "$MAIN_HEAD" "$rule_head" 2>&1)"; then
      rule_ok=1
    else
      rule_ok=0
    fi
    rule_event="${rule_result%%$'\n'*}"
    if [[ "$rule_event" != rule-lane:\ decision=* ]]; then
      say "merge skipped PR#$pr (rule lane unavailable: ${rule_event:-no result})"
      pass_step_end skipped-rule-lane "$pr"; continue
    fi
    say "$rule_event"
    if (( ! rule_ok )); then
      if [[ "$rule_event" == *decision=unit-reject* ]]; then
        if [[ "$(unit_field "$id" '.rule_lane_commented_sha // empty')" != "$head" ]]; then
          rule_hint="${rule_result#*$'\n'}"
          rule_hint="${rule_hint#rule-lane: }"
          if gh pr comment "$pr" --body "$rule_hint" >/dev/null 2>&1; then
            set_unit "$id" ".rule_lane_commented_sha=$(js "$head")" \
              || say "rule-lane: could not record repair comment PR#$pr head=${head:0:12}"
          else
            say "rule-lane: repair comment failed PR#$pr head=${head:0:12}"
          fi
        fi
        to_supervisor "$id" "PR#$pr 改到规则文件（${rule_event#*files=}）：unit 不能合入规则改动，转 supervisor 规则通道处理"
      elif [[ "$rule_event" == *decision=rule-reject* ]]; then
        say "merge skipped PR#$pr (rule lane rejected the syntax check)"
      else
        say "merge skipped PR#$pr (rule lane failed)"
      fi
      pass_step_end rule-reject "$pr"; continue
    fi
    if ! merge_result_errors="$(merge_result_node_check "$ROOT" refs/remotes/origin/main "$approved" 2>&1)"; then
      merge_result_hint="Squash merge result failed Node syntax checking. Repair the reported syntax errors, push the fix, and request review:"$'\n'"$merge_result_errors"
      set_unit "$id" "$(hist merge-result-syntax "$merge_result_errors") | .approved_sha=null | .repair_hint=$(js "$merge_result_hint") | .stage=\"repair-pending\""
      say "merge skipped PR#$pr (merge result Node syntax check failed) -> repair-pending"
      pass_step_end repair-merge-result "$pr"; continue
    fi
    [[ -z "$merge_result_errors" ]] || say "PR#$pr $merge_result_errors"
    if [[ "$(jqf -r '.supervisor_owned // false' <<<"$ready")" == true ]]; then
      # merge_candidates 已滤掉 supervisor-owned 单元；此处是最后防线：热修 supervisor 会话自己合并。
      say "merge skipped PR#$pr (supervisor-owned hotfix lane; the hotfix supervisor merges it)"
      pass_step_end skipped-supervisor-owned "$pr"; continue
    fi
    pr_body_refresh "$ready"
    pre_merge_sha="$(git -C "$ROOT" ls-remote origin refs/heads/main 2>/dev/null | awk 'NR==1 {print $1}')"
    # Live state right before the merge: another pass may have merged this candidate since the pass snapshot. No merge call, no refusal.
    pstate="$(gh pr view "$pr" --json state --jq .state 2>/dev/null || true)"
    if [[ "$pstate" == MERGED || "$pstate" == CLOSED ]]; then
      [[ "$pstate" == MERGED ]] && pstate=merged || pstate=closed
      set_unit "$id" "$(hist pr-"$pstate" "outside the merge lane") | .stage=\"$pstate\""
      say "unit=$id PR#$pr already $pstate; left the merge lane"
      pass_step_end left-lane "$pr"; continue
    fi
    # main may advance while PR checks run or another lane lands; exact-head PR checks gate the merge,
    # and post-merge exact-SHA CI verifies the resulting main commit without a stable-main barrier.
    if [[ "$pre_merge_sha" =~ $SHA_RE ]]; then
      tick_prs_changed
      merge_error_file="$(mktemp)" || merge_error_file=""
      merge_status=1; pin_status=0
      if [[ -n "$merge_error_file" ]] && pushd "$ROOT" >/dev/null; then
        if { if merge_lane_engine_pin_dry "$pr" "$approved"; then land_merge_pr "$pr" "$approved"; else pin_status=$?; (exit "$pin_status"); fi; } >"$merge_error_file" 2>&1; then merge_status=0; else merge_status=$?; fi
        popd >/dev/null || true
        merge_error="$(<"$merge_error_file")"
        rm -f -- "$merge_error_file"
      else
        [[ -z "$merge_error_file" ]] || rm -f -- "$merge_error_file"
        merge_error="could not capture merge admission result"
      fi
      if (( merge_status == 0 )); then
        current_unit="$(jqf -c --arg id "$id" '[.units[] | select(.id==$id)][0] // {}' "$UNITS")"; verified_by="$(unit_verification_stamp "$current_unit" "$head" "$checks")"
        merge_sha="$(gh pr view "$pr" --json mergeCommit --jq '.mergeCommit.oid // empty' 2>/dev/null)"; [[ "$merge_sha" =~ $SHA_RE ]] || merge_sha=""
        if [[ -n "$merge_sha" ]]; then
          set_unit "$id" "$(hist merged "verified_by=$verified_by; merged on green PR CI; main CI verifies $merge_sha") | (.stage=\"merged\") | .verified_by=\"$verified_by\" | .merge_sha=\"$merge_sha\" | .pre_merge_sha=\"$pre_merge_sha\" | $(awaiting_release_mark "$pr")"
          risk_tiered_review_record_escape "$ready" "$pre_merge_sha" "$approved" || say "risk-tiered-review: escape invalidation deferred PR#$pr"
          merge_lane_awaiting_release "$ready" "$pr"
          merged_count=$((merged_count + 1))
          say "merged PR#$pr merge=$merge_sha (own checks green; main CI verifies)"
          (( merged_count >= merge_max )) && { pass_step_end merged "$pr"; break; }
          pass_step_end merged "$pr"; continue
        fi
        set_unit "$id" "$(hist merged "verified_by=$verified_by; merged on green PR CI; mergeCommit SHA unavailable") | (.stage=\"merged\") | .verified_by=\"$verified_by\" | $(awaiting_release_mark "$pr")"
        risk_tiered_review_record_escape "$ready" "$pre_merge_sha" "$approved" || say "risk-tiered-review: escape invalidation deferred PR#$pr"
        merge_lane_awaiting_release "$ready" "$pr"
        echo "[$STAMP] merged PR#$pr but mergeCommit SHA unavailable; unit=$id marked merged, main CI covers it" >> "$A/alerts/merge.md"
        pass_step_end merged-sha-unavailable "$pr"; break
      elif mstate="$(pr_view "$pr" mergeable)"; for i in 1 2 3; do [[ "$mstate" == UNKNOWN ]] || break; sleep 2; mstate="$(pr_view "$pr" mergeable)"; done; [[ "$mstate" == CONFLICTING ]]; then
        # GitHub 合并失败后 mergeable 常短暂为 UNKNOWN：以前当成"squash 失败"每拍空试（#3885/#3860 又空转 10+ 小时）
        # 冲突不会自己消失：以前每拍空试 merge（#3885/#3860 空转数小时），现在直接派修复合 main。
        merge_conflict_to_repair "$id" "$pr" "conflicts with main" "PR 与最新 main 冲突，GitHub 拒绝合并。git merge --no-edit origin/main，按两边意图解决冲突（迁移编号顺延到 main 之后），只运行静态检查并 push，由 PR CI 验证。" "$head"; pass_step_end conflict-repair "$pr"
      else
        pstate="$(gh pr view "$pr" --json state --jq .state 2>/dev/null || true)"; [[ "$pstate" == MERGED ]] && { set_unit "$id" "$(hist pr-merged "merged by another pass after our read") | .stage=\"merged\""; say "unit=$id PR#$pr already merged; left the merge lane"; pass_step_end left-lane "$pr"; continue; }
        source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/redact-secrets.sh" 2>/dev/null \
          && merge_error="$(set -o pipefail; redact_secret_text "$merge_error" | tr '\t' ' ' | sed -E 's/(bearer[[:space:]]+)[^[:space:]]+/\1[REDACTED]/Ig; s/gh[pousr]_[[:alnum:]_]+|github_pat_[[:alnum:]_]+/[REDACTED]/g')" || merge_error='[redaction failed]'
        say "merge skipped PR#$pr (synchronous squash merge failed: $(merge_lane_refusal_summary "$merge_error"))"; merge_lane_pin_update "$pr" "$approved" "$pin_status"; pass_step_end skipped-merge-failed "$pr"
      fi
    else
      say "merge skipped PR#$pr (pre-merge main SHA unavailable)"; pass_step_end skipped-main-sha "$pr"
    fi
  done <<<"$cands"
  merge_census_watch "$MERGE_CENSUS_MISSED"
  detail_elapsed=$((SECONDS - detail_started))
  (( detail_elapsed < 2 )) || say "merge detail candidate_pass=${detail_elapsed}s"
  (( detail_elapsed < 2 || ${#PASS_STEP_COUNT[@]} == 0 )) || say "merge detail pass_steps $(pass_steps_line)"
  (( detail_elapsed < 2 || ${#PASS_STEP_COUNT[@]} == 0 )) || say "merge detail pass_slowest pr=$PASS_SLOW_PR secs=$PASS_SLOW_SECS outcome=$PASS_SLOW_OUTCOME"
  detail_started=$SECONDS
  retry_blocked_units
  detail_elapsed=$((SECONDS - detail_started))
  (( detail_elapsed < 2 )) || say "merge detail blocked_pr_recheck=${detail_elapsed}s"
  for candidate_ref in "${merge_head_refs[@]}"; do
    git -C "$ROOT" update-ref -d "$candidate_ref" 2>/dev/null || :
  done
}
