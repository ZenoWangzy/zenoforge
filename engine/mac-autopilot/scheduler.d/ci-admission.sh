mark_product_paths() { # 就绪单元第一次见到时查一次 PR 文件，记 .product_paths（true/false）
  local id pr i files product updates='{}' query_timeout limit remote repo_path owner repo_name owner_json repo_json query raw
  local -a ids=() prs=()
  query_timeout="${CI_PRODUCT_PATH_LOOKUP_TIMEOUT_SECONDS:-10}"
  [[ "$query_timeout" =~ ^[1-9][0-9]*$ ]] || query_timeout=10
  limit="${PRODUCT_PATHS_PER_TICK:-20}"
  [[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=20
  while IFS=$'\t' read -r id pr; do
    [[ -n "$id" && "$pr" =~ ^[0-9]+$ ]] || continue
    ids+=("$id")
    prs+=("$pr")
  done < <(jqf -r '.units[] | select(.stage == "ready-to-merge" and (.pr // null) != null and .product_paths == null) | [.id, .pr] | @tsv' "$UNITS" | head -"$limit")
  (( ${#ids[@]} > 0 )) || return 0

  # Files are the path-classification read missing from the regular PR census.
  # Query every bounded candidate in one GraphQL request instead of one `gh pr view`
  # per PR; this still classifies non-product exemptions when product runner slots are full.
  repo_path="${GH_REPO:-}"
  if [[ "$repo_path" != */* ]]; then
    remote="$(git -C "$ROOT" config --get remote.origin.url 2>/dev/null)" || return 0
    remote="${remote%.git}"
    remote="${remote/:/\/}"
    remote="${remote%/}"
    repo_name="${remote##*/}"
    owner="${remote%/*}"
    owner="${owner##*/}"
    repo_path="$owner/$repo_name"
  fi
  owner="${repo_path%%/*}"
  repo_name="${repo_path#*/}"
  [[ -n "$owner" && -n "$repo_name" && "$repo_name" != */* ]] || return 0
  owner_json="$(jqf -Rn --arg value "$owner" '$value')" || return 0
  repo_json="$(jqf -Rn --arg value "$repo_name" '$value')" || return 0
  query="query { repository(owner:$owner_json, name:$repo_json) {"
  for pr in "${prs[@]}"; do
    query+=" pr_$pr: pullRequest(number:$pr) { files(first:100) { nodes { path } } }"
  done
  query+=" } }"
  raw="$(cd "$ROOT" && AUTOPI_GH_TIMEOUT_SECONDS="$query_timeout" gh_graphql_cached api graphql -f query="$query" 2>/dev/null)" || return 0
  jqf -e '.data.repository | type == "object"' <<<"$raw" >/dev/null 2>&1 || return 0

  for i in "${!ids[@]}"; do
    id="${ids[$i]}"; pr="${prs[$i]}"
    files="$(jqf -r --arg alias "pr_$pr" '.data.repository[$alias].files.nodes[]?.path // empty' <<<"$raw")"
    [[ -n "$files" ]] || continue
    if grep -vqE "$NONPRODUCT_PATHS_RE" <<<"$files"; then product=true; else product=false; fi
    updates="$(jqf --arg id "$id" --argjson product "$product" '. + {($id):$product}' <<<"$updates")"
  done
  [[ "$updates" == '{}' ]] || units_update --slurpfile paths <(printf '%s' "$updates") \
    '.units |= map(.id as $id | if .stage == "ready-to-merge" and .product_paths == null and $paths[0][$id] != null then .product_paths=$paths[0][$id] else . end)'
}
# 本机预检（precheck.sh）：等名额的单元先在本机跑 PR 自己改动的测试，PASS/SKIP 才给 CI 名额，FAIL 直接返工。
# 10-22：批准后 CI 红 14/14 是 PR 自己改动的测试文件；12 小时 CI 判红 69 次、合并 12 次，每次红白等名额 + 45–60 分钟。
# 一次只跑一个（独立 clone wt-precheck，内存守卫在脚本里），已在跑 CI 的单元不受影响。
precheck_harvest() {
  local id pid head out first fails
  while IFS=$'\t' read -r id pid head; do
    scheduler_lock_yield_between_units || return 1
    [[ "${SCHEDULER_LOCK_YIELDED:-false}" != true \
      || ( "$(unit_field "$id" '.precheck_pid // empty')" == "$pid" \
        && "$(unit_field "$id" '.precheck_head // empty')" == "$head" ) ]] || continue
    alive "$pid" && continue
    out="$SUP/precheck-$id.out"; first="$(head -1 "$out" 2>/dev/null)"
    case "$first" in
      "PRECHECK: FAIL"*)
        fails="$(sed -n '2,12p' "$out" 2>/dev/null)"
        set_unit "$id" "$(hist precheck-red "${first#PRECHECK: }") | del(.precheck_pid) | del(.ci_wip_wait) | .approved_sha=null | .repair_hint=$(js "批准后本机预检（未占 CI 名额）：PR 自己改动的测试失败。${fails} 完整输出 ${out}。根据预检输出定位根因；不在本机或测试 runner 运行测试，只做静态检查、补回归测试并 push，由 PR CI 验证。") | .stage=\"repair-pending\""
        say "precheck red unit=$id head=${head:0:9} -> repair-pending without spending a CI slot" ;;
      *)
        set_unit "$id" "$(hist precheck "${first:-PRECHECK: SKIP no output}") | del(.precheck_pid) | .precheck_sha=$(js "$head")"
        say "precheck unit=$id head=${head:0:9}: ${first:-PRECHECK: SKIP no output}" ;;
    esac
  done < <(jqf -r '.units[] | select(.precheck_pid != null) | [.id, .precheck_pid, (.precheck_head // "")] | @tsv' "$UNITS")
  scheduler_lock_yield_between_units || return 1
}
precheck_launch() { # id pr head
  local dir pid pid_file
  local -a launcher=()
  dir="$(ensure_clone precheck)" || return 1
  command -v setsid >/dev/null 2>&1 && launcher=(setsid)
  pid_file="$(mktemp "$A/.worker-start.XXXXXX")" || return 1
  rm -f -- "$pid_file"
  # precheck.sh builds and runs PR-controlled tests: same TasksMax scope as the other workers; WORKER_SCOPE_PID is what harvest polls.
  worker_scope_launch "$pid_file" "$dir" "$SUP/precheck-$1.out" "${launcher[@]}" -- bash "$HERE/precheck.sh" "$dir" "$2" "$3" || {
    rm -f -- "$pid_file"; return 1;
  }
  pid="$WORKER_SCOPE_PID"
  rm -f -- "$pid_file"
  set_unit "$1" ".precheck_pid=$pid | .precheck_head=$(js "$3")"
  say "precheck pid=$pid unit=$1 PR#$2 head=${3:0:9}"
}
# 占到名额之前先同步落后 main 的 head；门控草稿的 update-branch 若干净沿用批准，可在本拍继续领取名额。
# 每个 head 只试一次；真冲突转 repair，不消耗 CI 运行，名额让给下一个就绪单元。mergeability 或 head 数据未知不做任何转移。
# 返回 0 = 已请求 update-branch 或处理冲突（除携带批准的门控草稿外调用方延后），1 = 照常占名额。
SLOT_SYNC_CARRIED_HEAD=""
SLOT_SYNC_BUDGET=0 # set to the pass's free slots by ci_assign_wip: a fixed 2 left gated units in ready-to-merge with 6 slots free
SLOT_SYNC_SPENT=0 # 本拍 update-branch 名额同步预算计数（SLOT_SYNC_MAX）：每条 MERGEABLE 链 5-7 个串行 gh 调用，是 wip_assignment 的大头
# 干净（MERGEABLE）且落后 main 的 head 只在这几种情形才值得 update-branch；其余原样占名额，不新增 head、不重跑 CI：
# 排队首位且合并基点早于 ci.slot_sync_max_base_age_hours（默认 6）；或 main 自合并基点以来的改动碰到 PR 改的任一路径。
# 冲突不在这里判，slot_sync 的 CONFLICTING 分支先处理。2026-11-08 VectA 24h：43 次名额同步里 29 次是纯 main 合并的重复 head，
# 浪费 340 CI 分钟。数据全取本地 git（pr_behind_main 已取到 head），不加 gh 调用；读不出来就按旧行为同步。
# shortcut: 路径重叠只比文件名，不看语义依赖（main 改了 PR 没改的文件而 PR 依赖它）；该缺口由 merge-tree sweep、PR CI 与合并后 main CI 兜底。
slot_sync_needs_refresh() { # head next → 0 = update-branch
  local base base_ts max_hours main_files pr_files
  base="$(git -C "$ROOT" merge-base refs/remotes/origin/main "$1" 2>/dev/null)" || return 0
  [[ "$base" =~ $SHA_RE ]] || return 0
  if [[ "${2:-0}" == 1 ]]; then
    max_hours="$(jqf -r '.ci.slot_sync_max_base_age_hours // 6' <<<"$CFG" 2>/dev/null)"
    [[ "$max_hours" =~ ^[0-9]+$ ]] || max_hours=6
    base_ts="$(git -C "$ROOT" log -1 --format=%ct "$base" 2>/dev/null)"
    [[ "$base_ts" =~ ^[0-9]+$ ]] || return 0
    (( $(date +%s) - base_ts > max_hours * 3600 )) && return 0
  fi
  main_files="$(git -C "$ROOT" diff --name-only --no-renames "$base" refs/remotes/origin/main 2>/dev/null)" || return 0
  pr_files="$(git -C "$ROOT" diff --name-only --no-renames "$base" "$1" 2>/dev/null)" || return 0
  [[ -n "$(comm -12 <(sort -u <<<"$main_files") <(sort -u <<<"$pr_files") | grep -v '^$')" ]]
}
slot_sync() { # id head gated next
  local pr state updated_head
  SLOT_SYNC_CARRIED_HEAD=""
  pr="$(unit_field "$1" .pr)"; [[ "$pr" =~ ^[0-9]+$ && "$2" =~ $SHA_RE ]] || return 1
  [[ "$(unit_field "$1" '.slot_sync_sha // empty')" != "$2" ]] || return 1
  pr_behind_main "$pr" "$2" || return 1
  state="$(tick_pr_mergeable "$pr")"
  case "$state" in
    MERGEABLE)
      slot_sync_needs_refresh "$2" "${4:-0}" || return 1
      if (( SLOT_SYNC_SPENT++ >= ${SLOT_SYNC_MAX:-$SLOT_SYNC_BUDGET} )); then
        return 2 # 本拍 update-branch 预算用完：调用方延后该单元（不占名额），下一拍再同步
      fi
      set_unit "$1" ".slot_sync_sha=$(js "$2")" || :
      ci_update_branch "$pr" "$2" || return 1
      set_unit "$1" "$(hist slot-sync "PR#$pr behind main; update-branch at $2 before the CI slot")"
      say "slot sync PR#$pr: behind main, update-branch requested before CI starts"
      if [[ "${3:-0}" == 1 ]]; then
        updated_head="$(pr_view "$pr" headRefOid)"
        if [[ "$updated_head" =~ $SHA_RE && "$updated_head" != "$2" ]] && approval_carries "$pr" "$2" "$updated_head"; then
          set_unit "$1" "$(hist approval-carried "clean main merge $updated_head on approved $2") | .approved_sha=$(js "$updated_head")" || return 0
          say "approval carried PR#$pr $2 -> $updated_head (clean update-branch merge)"
          post_approved_status "$1" "$updated_head"
          SLOT_SYNC_CARRIED_HEAD="$updated_head"
        fi
      fi
      return 0 ;;
    CONFLICTING)
      set_unit "$1" ".slot_sync_sha=$(js "$2")" || :
      merge_conflict_to_repair "$1" "$pr" "conflicts with main before its CI slot" "PR 与最新 main 冲突，占 CI 名额前发现。git merge --no-edit origin/main，按两边意图解决冲突，只运行静态检查并 push，由 PR CI 验证。" "$2"
      return 0 ;;
  esac
  return 1
}

CI_PRIORITY_QUEUE='[]'
CI_PRIORITY_AUTHORS='[]'
CI_PRIORITY_QUEUE_READY=false
ci_priority_queue_refresh() {
  local state authors runs run author jobs labels
  CI_PRIORITY_QUEUE='[]'; CI_PRIORITY_AUTHORS='[]'; CI_PRIORITY_QUEUE_READY=false
  state="$(hand_priority_state_file)" || return 1
  authors="$(jqf -ce 'if type == "object" and ((.teammate_pr_authors // []) | type == "array") and all((.teammate_pr_authors // [])[]; type == "string") then (.teammate_pr_authors // [] | map(ascii_downcase)) else error("invalid teammate_pr_authors") end' "$state")" || return 1
  CI_PRIORITY_AUTHORS="$authors"
  if jqf -e 'length == 0' <<<"$authors" >/dev/null; then CI_PRIORITY_QUEUE_READY=true; return 0; fi
  tick_prs >/dev/null || return 1
  runs="$(unfinished_runs)" || return 1
  [[ "${TICK_UNFINISHED_ALL_OK:-false}" == true || ( -n "${GH_TICK_CACHE_DIR:-}" && -f "$GH_TICK_CACHE_DIR/actions-runs-all.ok" ) ]] || return 1
  while IFS= read -r run; do
    [[ -n "$run" ]] || continue
    author="$(ci_priority_run_author "$run" "$runs")" || return 1
    if ! jqf -e --arg author "$author" --argjson authors "$authors" '$authors | index($author | ascii_downcase) != null' >/dev/null; then continue; fi
    jobs="$(ci_jobs_data "$run")" || return 1
    labels="$(ci_priority_job_labels "$jobs" true)" || return 1
    jqf -e 'length > 0' <<<"$labels" >/dev/null || continue
    CI_PRIORITY_QUEUE="$(jqf -c --arg run "$run" --argjson labels "$labels" '. + [{run_id:$run,labels:$labels}]' <<<"$CI_PRIORITY_QUEUE")" || return 1
  done < <(jqf -r '.[] | select(.status == "queued") | .databaseId | tostring' <<<"$runs")
  CI_PRIORITY_QUEUE_READY=true
}
ci_priority_run_author() {
  jqf -r --arg run "$1" --argjson prs "${TICK_PRS:-[]}" '
    first(.[] | select((.databaseId | tostring) == $run)) as $row
    | if $row == null then "" else
        ([ $row.pullRequests[]? as $number | $prs[] | select((.number | tostring) == ($number | tostring)) | .author.login ][0]
          // $row.actor // "")
      end
  ' <<<"$2"
}
ci_priority_job_labels() {
  jqf -c --arg queued "$2" '[.[]
    | select(($queued != "true" or .status == "queued") and any(.labels[]?; ascii_downcase == "self-hosted"))
    | .labels[]? | ascii_downcase] | unique' <<<"$1"
}
ci_priority_labels_intersect() {
  jqf -e --argjson left "$1" --argjson right "$2" '
    def generic($label): $label == "self-hosted" or $label == "linux" or $label == "windows"
      or $label == "x64" or $label == "x86" or $label == "x86_64" or $label == "amd64"
      or $label == "arm64" or $label == "aarch64" or ($label | startswith("macos"));
    def specific($labels): [$labels[] | select(generic(.) | not)];
    def os($labels): [$labels[] | select(. == "linux" or . == "windows" or startswith("macos"))];
    def arch($labels): [$labels[] | select(. == "x64" or . == "x86" or . == "x86_64" or . == "amd64" or . == "arm64" or . == "aarch64")];
    def common($a; $b): any($a[]; . as $label | $b | index($label) != null);
    (specific($left)) as $left_specific | (specific($right)) as $right_specific
    | if ($left_specific | length) > 0 and ($right_specific | length) > 0 then common($left_specific; $right_specific)
      else
        ((os($left) | length) == 0 or (os($right) | length) == 0 or common(os($left); os($right)))
        and ((arch($left) | length) == 0 or (arch($right) | length) == 0 or common(arch($left); arch($right)))
      end
  ' >/dev/null
}
ci_priority_teammate_for_labels() {
  local run labels
  while IFS= read -r run; do
    [[ -n "$run" ]] || continue
    labels="$(jqf -c --arg run "$run" '[.[] | select(.run_id == $run)][0].labels // []' <<<"$CI_PRIORITY_QUEUE")" || return 1
    if ci_priority_labels_intersect "$1" "$labels"; then printf '%s\n' "$run"; return 0; fi
  done < <(jqf -r '.[].run_id' <<<"$CI_PRIORITY_QUEUE")
  return 1
}
ci_priority_pending_teammate() {
  jqf -r --arg unit "$1" --arg run "$2" '
    first(.units[] | select(.id == $unit) | .ci_runner_yields[]? | select(.run_id == $run))
    | .teammate_run_id // empty
  ' "$UNITS"
}
ci_priority_unit_pending_teammate() {
  jqf -r --arg unit "$1" '
    first(.units[] | select(.id == $unit) | .ci_runner_yields[]?)
    | .teammate_run_id // empty
  ' "$UNITS"
}
ci_priority_record_yield() {
  local entry run_json
  run_json="$(js "$2")" || return 1
  entry="$(jqf -cn --arg run "$2" --arg teammate "$3" --argjson labels "$4" \
    '{run_id:$run,teammate_run_id:$teammate,labels:$labels,resumed:false}')" || return 1
  set_unit "$1" ".ci_runner_yields = ((.ci_runner_yields // []) | if any(.[]; .run_id == $run_json) then . else . + [$entry] end)"
}
ci_priority_clear_yield() {
  local run_json
  run_json="$(js "$2")" || return 1
  set_unit "$1" ".ci_runner_yields = ((.ci_runner_yields // []) | map(select(.run_id != $run_json)))"
}
ci_priority_mark_yield_resumed() {
  local run_json
  run_json="$(js "$2")" || return 1
  set_unit "$1" ".ci_runner_yields = ((.ci_runner_yields // []) | map(if .run_id == $run_json then .resumed = true else . end))"
}
ci_priority_run_detail() {
  gh run view "$1" --json status,conclusion,headSha --jq '[.status, (.conclusion // ""), (.headSha // "")]' 2>/dev/null
}
ci_priority_resume_yields() {
  [[ "$CI_PRIORITY_QUEUE_READY" == true ]] || return 1
  local unit run teammate labels resumed detail status conclusion head
  while IFS=$'\t' read -r unit run teammate labels resumed; do
    [[ -n "$unit" && "$run" =~ ^[0-9]+$ ]] || continue
    if ci_priority_teammate_for_labels "$labels" >/dev/null; then continue; fi
    detail="$(ci_priority_run_detail "$run")" || { say "CI-PRIORITY resume deferred teammate_run=$teammate factory_run=$run: run status unavailable"; continue; }
    status="$(jqf -r '.[0] // empty' <<<"$detail")"
    conclusion="$(jqf -r '.[1] // empty' <<<"$detail")"
    head="$(jqf -r '.[2] // empty' <<<"$detail")"
    if [[ "$resumed" == true ]]; then
      ci_priority_clear_yield "$unit" "$run" || say "CI-PRIORITY state clear failed teammate_run=$teammate factory_run=$run"
    elif [[ "$status" == completed && "$conclusion" == cancelled ]]; then
      if gh run rerun "$run" --failed >/dev/null 2>&1; then
        [[ "$head" =~ $SHA_RE ]] && gh_commit_check_runs_invalidate "$head"
        ci_priority_mark_yield_resumed "$unit" "$run" \
          && say "CI-PRIORITY resume teammate_run=$teammate factory_run=$run" \
          || say "CI-PRIORITY resume state write failed teammate_run=$teammate factory_run=$run"
      else
        say "CI-PRIORITY resume failed teammate_run=$teammate factory_run=$run"
      fi
    elif [[ "$status" == queued ]]; then
      say "CI-PRIORITY resume deferred teammate_run=$teammate factory_run=$run: cancellation still resolving"
    elif [[ "$status" == in_progress || "$status" == completed ]]; then
      ci_priority_clear_yield "$unit" "$run" || say "CI-PRIORITY state clear failed teammate_run=$teammate factory_run=$run"
    fi
  done < <(jqf -r '.units[] | .id as $unit | .ci_runner_yields[]? | [$unit,.run_id,.teammate_run_id,(.labels | tojson),(.resumed // false | tostring)] | @tsv' "$UNITS")
}
ci_runner_priority_sync() {
  local runs run branch unit author jobs labels teammate detail status
  ci_priority_queue_refresh || return 1
  if jqf -e 'length == 0' <<<"$CI_PRIORITY_AUTHORS" >/dev/null \
    || jqf -e 'length == 0' <<<"$CI_PRIORITY_QUEUE" >/dev/null; then
    ci_priority_resume_yields
    return $?
  fi
  runs="$(unfinished_runs)" || return 1
  while IFS=$'\t' read -r run branch; do
    [[ "$run" =~ ^[0-9]+$ && -n "$branch" ]] || continue
    unit="$(jqf -r --arg branch "$branch" 'first(.units[] | select(.branch == $branch) | .id) // empty' "$UNITS")" || continue
    [[ -n "$unit" ]] || continue
    author="$(ci_priority_run_author "$run" "$runs")" || continue
    jqf -e --arg author "$author" --argjson authors "$CI_PRIORITY_AUTHORS" '$authors | index($author | ascii_downcase) != null' >/dev/null && continue
    jobs="$(ci_jobs_data "$run")" || { say "CI-PRIORITY inspect deferred factory_run=$run: job labels unavailable"; continue; }
    jqf -e 'any(.[]; .status == "in_progress")' <<<"$jobs" >/dev/null && continue
    labels="$(ci_priority_job_labels "$jobs" true)" || continue
    jqf -e 'length > 0' <<<"$labels" >/dev/null || continue
    teammate="$(ci_priority_teammate_for_labels "$labels")" || continue
    detail="$(ci_priority_run_detail "$run")" || { say "CI-PRIORITY yield deferred teammate_run=$teammate factory_run=$run: run status unavailable"; continue; }
    status="$(jqf -r '.[0] // empty' <<<"$detail")"
    [[ "$status" == queued ]] || continue
    ci_priority_record_yield "$unit" "$run" "$teammate" "$labels" || { say "CI-PRIORITY yield deferred teammate_run=$teammate factory_run=$run: ledger write failed"; continue; }
    if ci_cancel_run_once "$run" "ci teammate priority run=$teammate"; then
      say "CI-PRIORITY yield teammate_run=$teammate factory_run=$run labels=$labels"
    else
      say "CI-PRIORITY yield failed teammate_run=$teammate factory_run=$run"
    fi
  done < <(jqf -r '.[] | select(.status == "queued") | [.databaseId | tostring,.headBranch] | @tsv' <<<"$runs")
  ci_priority_resume_yields
}
ci_runner_priority_hold_cancelled_run() {
  local teammate jobs labels
  if teammate="$(ci_priority_pending_teammate "$1" "$2")" && [[ -n "$teammate" ]]; then
    say "CI-PRIORITY hold teammate_run=$teammate factory_run=$2"
    return 0
  fi
  if [[ "$CI_PRIORITY_QUEUE_READY" != true ]]; then
    ci_priority_queue_refresh || { say "CI-PRIORITY rerun deferred factory_run=$2: queue snapshot unavailable"; return 2; }
  fi
  jobs="$(ci_jobs_data "$2")" || { say "CI-PRIORITY rerun deferred factory_run=$2: job labels unavailable"; return 2; }
  labels="$(ci_priority_job_labels "$jobs" false)" || return 2
  jqf -e 'length > 0' <<<"$labels" >/dev/null || return 1
  teammate="$(ci_priority_teammate_for_labels "$labels")" || return 1
  ci_priority_record_yield "$1" "$2" "$teammate" "$labels" || return 2
  say "CI-PRIORITY yield teammate_run=$teammate factory_run=$2 labels=$labels"
  return 0
}
ci_priority_runs_held() {
  local run priority_rc
  for run in $2; do
    priority_rc=0; ci_runner_priority_hold_cancelled_run "$1" "$run" || priority_rc=$?
    (( priority_rc == 1 )) || return 0
  done
  return 1
}

ci_assign_wip() {
  local wip k=0 id br head r st jobs n=0 started=0 gated_started=0 pre_id="" precheck_on gated gdraft ghead synced_pr cancelled_runs cancelled_runs_json sync_rc priority_rc deferred=0 stopped=0
  local detail_started detail_elapsed
  local -a jobs_to_load=()
  SLOT_SYNC_SPENT=0
  precheck_on="$(jqf -r 'if .precheck == false then 0 else 1 end' <<<"$CFG")"
  detail_started=$SECONDS
  mark_product_paths
  detail_elapsed=$((SECONDS - detail_started))
  (( detail_elapsed < 2 )) || say "ci admission detail product_path_lookup=${detail_elapsed}s"
  # The refill and the tick harvest prechecks under the scheduler lock; the station would race them on the same unit's stage.
  (( precheck_on )) && ! ci_in_station && precheck_harvest
  wip="$(ci_pr_free_slots)" || { say "ci wip: PR runner capacity unavailable; admission skipped"; return 0; }
  SLOT_SYNC_BUDGET=$wip
  local -A wait_of=() gwait_of=()
  GATED_SLOT=()
  if jqf -e 'any(.units[]; .stage == "ready-to-merge" and (.pr // null) != null)' "$UNITS" >/dev/null; then
    if [[ "$GATED_CENSUS_LOADED" != true ]]; then
      gated_load || say "ci wip: gated PR listing unavailable; no draft/ready flips this pass"
    fi
  else
    GATED_OF=()
  fi
  if [[ "$GATED_CENSUS_LOADED" == true ]]; then
    # 普查已读就跑豁免分类：热修/非产品单元不占产品名额、直接 ready。条件不能是 GATED_OF 非空——
    # 没有任何带标签 PR 时（只剩未标签热修 draft）豁免类也要照常处理（2026-11-03 饿死事故的形态之一）。
    gated_ready_exempt
  fi
  while IFS=$'\t' read -r id br head; do
    [[ -n "$id" ]] || continue
    if declare -F aged_pr_any_reservation >/dev/null 2>&1 && aged_pr_any_reservation && aged_pr_reserved "$(unit_field "$id" '.pr // empty')" "$(unit_field "$id" '.issue // empty')"; then continue; fi
    tick_prs_prime
    gated=0; gdraft=false
    if [[ -n "${GATED_OF[$br]:-}" ]]; then
      gated=1; read -r _ gdraft ghead <<<"${GATED_OF[$br]}"
      [[ "$ghead" == "$head" ]] || continue
      if [[ "$gdraft" == false && "$(unit_field "$id" '.ci_ready_sha // empty')" == "$head" && -n "$(unit_field "$id" '.ci_ready_at // empty')" ]]; then
        continue
      fi
    elif [[ "$(unit_field "$id" '.ci_wip_wait // empty')" != "$head" ]]; then
      continue
    fi
    if (( stopped )) || ci_pass_stop; then
      (( stopped )) || say "ci station: pass bound reached before unit=$id; the next pass takes the rest"
      stopped=1; deferred=$((deferred + 1)); continue
    fi
    k=$((k + 1))
    if (( k <= wip )); then
      if [[ "$gated:$gdraft" != "1:false" ]]; then
        sync_rc=0
        slot_sync "$id" "$head" "$gated" "$(( k == 1 ))" || sync_rc=$?
        if (( sync_rc == 2 )); then
          k=$((k - 1)); deferred=$((deferred + 1)); continue # 本拍同步预算用完：名额让给已同步单元，下一拍再试
        elif (( sync_rc == 0 )); then
          if (( gated )) && [[ -n "$SLOT_SYNC_CARRIED_HEAD" ]]; then
            head="$SLOT_SYNC_CARRIED_HEAD"
            read -r synced_pr _ <<<"${GATED_OF[$br]}"
            GATED_OF["$br"]="$synced_pr true $head"
          else
            k=$((k - 1)); continue
          fi
        fi
      fi
      if (( precheck_on )) && [[ "$gated:$gdraft" != "1:false" ]] && [[ "$(unit_field "$id" '.precheck_sha // empty')" != "$head" ]]; then
        # 没有本机预检结论的不占名额：排给预检，名额留给下一个已预检的单元（已 ready 在跑的门控 PR 不再预检）
        [[ -n "$pre_id" || -n "$(unit_field "$id" '.precheck_pid // empty')" ]] || pre_id="$id"
        k=$((k - 1)); if (( gated )); then gwait_of["$br"]="$id:$head"; else wait_of["$br"]="$id:$head"; fi
        continue
      fi
      if (( gated )); then gated_ready "$id" "$br" "$head"; gated_started=$((gated_started + 1)); continue; fi
      cancelled_runs_json="$(gh_run_list_cached --commit "$head")" \
        && cancelled_runs="$(jqf -r '.[] | select(.conclusion=="cancelled") | .databaseId' <<<"$cancelled_runs_json")" \
        || { say "ci wip unit=$id: could not list cancelled runs for head $head; admission deferred"; k=$((k-1)); deferred=$((deferred + 1)); continue; }
      for r in $cancelled_runs; do
        priority_rc=0; ci_runner_priority_hold_cancelled_run "$id" "$r" || priority_rc=$?
        (( priority_rc == 1 )) || continue
        if gh run rerun "$r" --failed >/dev/null 2>&1; then gh_commit_check_runs_invalidate "$head"; fi
      done
      set_unit "$id" "$(hist ci-wip-start "slot $k/$wip") | del(.ci_wip_wait) | del(.ci_cancel_reruns)"
      started=$((started + 1))
    else
      if (( gated )); then gwait_of["$br"]="$id:$head"; else wait_of["$br"]="$id:$head"; fi
      # 名额满时也提前预检排队中的下一个：名额一空出就有已预检的单元可上
      if (( precheck_on )) && [[ -z "$pre_id" && "$(unit_field "$id" '.precheck_sha // empty')" != "$head" && -z "$(unit_field "$id" '.precheck_pid // empty')" ]]; then
        pre_id="$id"
      fi
    fi
  # 同一优先级按 ready_since 先后；critical 与可解锁依赖只在 readiness 相同时作 tie-break。
  done < <(jqf -r --slurpfile hotfix <(printf '%s' "${CI_HOTFIX_BRANCHES:-[]}") '[.units[] | select(.stage == "blocked-external") | .blocked_on | numbers] as $deps
      | [.units[] | select(.stage == "ready-to-merge" and (.hold_handoff_waiting // false) == false and (.pr // null) != null and (.lane // "") != "direct-main"
      and (.hotpatch // false) != true and (.branch // "") != ""
      and ((.branch as $br | $hotfix[0] | index($br)) == null)
      and .product_paths != false)]
      | sort_by([(if .main_red == true then 0 elif .ci_priority == true then 1 else 2 end),
                 '"$(ready_since_epoch)"', (if .critical == true then 0 else 1 end),
                 (if (.issue as $i | $deps | index($i)) or (.branch as $b | any($deps[]; $b == "agent/issue-\(.)")) then 0 else 1 end)])
      | .[] | [.id, .branch, (.approved_sha // "")] | @tsv' "$UNITS")
  while IFS=$'\t' read -r r st br; do
    [[ "$st" != queued && -n "${wait_of[$br]:-}" ]] && jobs_to_load+=("$r")
  done < <(unfinished_runs | jqf -r '.[] | select(.event == "pull_request") | [.databaseId, .status, .headBranch] | @tsv' 2>/dev/null)
  ci_jobs_prefetch "${jobs_to_load[@]}" || :
  if (( ${#wait_of[@]} > 0 )); then
    while IFS=$'\t' read -r r st br; do
      [[ -n "$r" && -n "${wait_of[$br]:-}" ]] || continue
      if [[ "$st" != queued ]]; then
        jobs="$(ci_jobs_status "$r")" || continue
        jqf -e 'all(.[]; . != "in_progress")' <<<"$jobs" >/dev/null 2>&1 || continue
      fi
      ci_cancel_run_once "$r" "ci wip" && n=$((n + 1))
    done < <(unfinished_runs | jqf -r '.[] | select(.event == "pull_request") | [.databaseId, .status, .headBranch] | @tsv' 2>/dev/null)
    for br in "${!wait_of[@]}"; do
      id="${wait_of[$br]%%:*}"; head="${wait_of[$br]#*:}"
      [[ "$(unit_field "$id" '.ci_wip_wait // empty')" == "$head" ]] || set_unit "$id" ".ci_wip_wait=$(js "$head")"
    done
  fi
  for br in "${!gwait_of[@]}"; do
    id="${gwait_of[$br]%%:*}"; head="${gwait_of[$br]#*:}"
    gated_wait "$id" "$br" "$head"
    [[ "$(unit_field "$id" '.ci_wip_wait // empty')" == "$head" ]] || set_unit "$id" ".ci_wip_wait=$(js "$head")"
  done
  if (( ${#GATED_OF[@]} > 0 )); then
    gated_demote_unapproved
  fi
  if [[ -n "$pre_id" ]] && ! jqf -e 'any(.units[]; .precheck_pid != null)' "$UNITS" >/dev/null; then
    precheck_launch "$pre_id" "$(unit_field "$pre_id" .pr)" "$(unit_field "$pre_id" '.approved_sha // empty')" || say "precheck clone unavailable for $pre_id"
  fi
  # Every pass, idle ones too: grant delay cannot be read from a log that only speaks when something moved.
  say "ci wip: $wip free PR runner slot(s); $(( ${#wait_of[@]} + ${#gwait_of[@]} )) ready unit(s) wait for a CI slot (cancelled $n queued run(s)); started $started; gated ready $gated_started; deferred $deferred"
  return 0
}

# 复发护栏（2026-11-03 草稿饿死事故）：设计上，ready-to-merge 单元的 draft PR 在有空闲名额的
# 第一个准入拍就必须被翻转（豁免类立即翻，门控类占到名额翻）。累计 CI_SLOT_STARVE_SLOW_TICKS
# （默认 3）个有空闲名额的慢拍仍未翻转 → 每拍 say 一行，并按单元一次性写 alerts/slo.md。
# 名额为 0 属于正常排队，不计时也不告警。
ci_slot_starve_watch() {
  local wip prs_file rows_file tmpdir id pr since ticks threshold
  threshold="${CI_SLOT_STARVE_SLOW_TICKS:-3}"
  [[ "$threshold" =~ ^[1-9][0-9]*$ ]] || threshold=3
  wip="$(ci_pr_free_slots)" || return 0
  (( wip > 0 )) || return 0
  tmpdir="$(mktemp -d)" || return 0
  prs_file="$tmpdir/prs.json"
  rows_file="$tmpdir/starved-drafts.tsv"
  tick_prs > "$prs_file" || { rm -rf -- "$tmpdir"; return 0; }
  jqf -r --slurpfile prs "$prs_file" '.units[]
      | select(.stage == "ready-to-merge" and (.pr // null) != null and (.hold_handoff_waiting // false) == false
          and (.lane // "") != "direct-main" and (.approved_sha // "") != "")
      | . as $u | ($prs[0][] | select(.number == $u.pr) | select(.isDraft == true)) | [$u.id, ($u.pr | tostring), ($u.ci_slot_wait_since // "")] | @tsv' "$UNITS" > "$rows_file" \
    || { rm -rf -- "$tmpdir"; return 0; }
  while IFS=$'\t' read -r id pr since; do
    [[ -n "$id" ]] || continue
    if [[ -z "$since" ]]; then
      ticks=1
      set_unit "$id" ".ci_slot_wait_since=$(js "$STAMP") | .ci_slot_wait_ticks=1" || :
    else
      ticks="$(unit_field "$id" '.ci_slot_wait_ticks // 1')"
      [[ "$ticks" =~ ^[0-9]+$ ]] || ticks=1
      ticks=$((ticks + 1))
      set_unit "$id" ".ci_slot_wait_ticks=$ticks" || :
    fi
    (( ticks >= threshold )) || continue
    say "ci slot starvation unit=$id PR#$pr: still draft with $wip free slot(s) after $ticks slow tick(s); admission cannot ready it"
    if [[ "$(unit_field "$id" '.ci_slot_starve_alerted // empty')" != true ]]; then
      echo "[$STAMP] CI-SLOT-STARVE unit=$id PR#$pr free_slots=$wip waited_ticks=$ticks" >> "$A/alerts/slo.md" \
        && set_unit "$id" '.ci_slot_starve_alerted=true' || :
    fi
  done < "$rows_file"
  rm -rf -- "$tmpdir"
  return 0
}

# 2026-11-08 #5937 (unit issue-5306): to_supervisor cancelled the PR's runs the moment the PR opened (cancel_unit_runs,
# "parked for the supervisor"). Every rerun owner (ci_assign_wip, ci_cancelled) only looks at ready-to-merge units, and this
# unit went supervisor-review -> repair -> parked on an unchanged head, so nothing reran CI for ~3 h until head did it by hand.
# Rerunning here would spend CI on a head no stage will merge, so this raises one alert per head instead. Review stages are
# not scanned (their cancelled CI is deliberate, ci_defer_unapproved) and neither is ready-to-merge (its owners rerun).
# A negative lookup is remembered for 30 min per head:stage so a pass costs one gh call per unit at most that often.
ci_cancel_stale_watch() {
  local rows id pr head stage draft runs age chk now note minutes="${CI_CANCEL_STALE_MIN:-30}"
  [[ "$minutes" =~ ^[1-9][0-9]*$ ]] || minutes=30
  # A pass with no watched unit makes no PR census: tick_prs is a gh call whenever the tick cache is empty.
  [[ -n "$(jqf -r '.units[] | select(.stage | IN("supervisor-review", "parked", "needs-human")) | select((.pr | type) == "number" and (.hotpatch // false) != true) | .id' "$UNITS" 2>/dev/null | head -n 1)" ]] || return 0
  now="$(date -u +%s)"
  rows="$(tick_prs | jqf -r --slurpfile units "$UNITS" '. as $prs | $units[0].units[]
      | select((.stage | IN("supervisor-review", "parked", "needs-human")) and (.pr | type) == "number" and (.hotpatch // false) != true)
      | . as $u | ($prs[] | select(.number == $u.pr and (.headRefOid // "") != "")) | [$u.id, ($u.pr | tostring), .headRefOid, $u.stage, ((.isDraft // false) | tostring)] | @tsv')" || return 0
  while IFS=$'\t' read -r id pr head stage draft; do
    [[ -n "$id" && "$(unit_field "$id" '.ci_cancel_stale_alerted // empty')" != "$head" ]] || continue
    # A draft head has its gates skipped by design: say so, so the alert does not read as a stuck ready-to-merge PR.
    note="nothing readmits it"; [[ "$draft" == true ]] && note="draft, gates skipped"
    chk="$(unit_field "$id" '.ci_cancel_stale_chk // empty')"
    [[ "$chk" != "$head:$stage:"* ]] || (( now - ${chk##*:} >= minutes * 60 )) || continue
    runs="$(gh_run_list_cached --commit "$head")" || { say "ci cancel watch unit=$id: could not list runs for head $head"; continue; }
    age="$(jqf -r --argjson now "$now" '[.[] | select(.event == "pull_request" and .conclusion != "skipped")] as $r
      | if ($r | length) > 0 and all($r[]; .conclusion == "cancelled") then (($now - ([$r[] | .updatedAt | fromdateiso8601] | max)) / 60 | floor) else -1 end' <<<"$runs" 2>/dev/null)" || continue
    if [[ ! "$age" =~ ^[0-9]+$ ]]; then
      set_unit "$id" ".ci_cancel_stale_chk=$(js "$head:$stage:$now")" || :
    elif (( age >= minutes )); then
      say "ci cancelled stale unit=$id PR#$pr head=${head:0:9} stage=$stage: every PR run cancelled for ${age} min, $note"
      echo "[$STAMP] CI-CANCELLED-STALE unit=$id PR#$pr head=$head stage=$stage cancelled_for=${age}m ($note)" >> "$A/alerts/gate.md" \
        && set_unit "$id" ".ci_cancel_stale_alerted=$(js "$head")" || :
    fi
  done <<<"$rows"
  return 0
}

# Sole CI admission decision point for a scheduler tick. Gate-managed hotfixes are readied first; then
# review deferral and WIP slots apply, both exempting hotfix branches. The shared cancel set makes the
# first selected action authoritative for the rest of this pass.
ci_admission() { if [[ -z "${AGED_PR_ADMISSION_FD:-}" ]] && declare -F aged_pr_admission_run >/dev/null 2>&1; then aged_pr_admission_run ci_admission "$@"; return $?; fi
  local CI_HOTFIX_BRANCHES
  local detail_started detail_elapsed teammate_run
  local -A CI_ADMISSION_CANCELLED=()
  tick_prs_prime
  detail_started=$SECONDS
  CI_HOTFIX_BRANCHES="$(ci_hotfix_branches)" || { say "ci admission paused: open PR census unavailable for hotfix classification"; return 0; }
  detail_elapsed=$((SECONDS - detail_started))
  (( detail_elapsed < 2 )) || say "ci admission detail hotfix_classification=${detail_elapsed}s"
  if ! ci_runner_priority_sync; then
    say "CI-PRIORITY admission held: queued-run snapshot unavailable"
    return 0
  fi
  if jqf -e 'length > 0' <<<"$CI_PRIORITY_QUEUE" >/dev/null; then
    teammate_run="$(jqf -r '.[0].run_id' <<<"$CI_PRIORITY_QUEUE")"
    say "CI-PRIORITY admission held teammate_run=$teammate_run"
    return 0
  fi
  detail_started=$SECONDS
  ci_ready_hotfix_gated
  if declare -F aged_pr_admission_yield_requested >/dev/null 2>&1 && aged_pr_admission_yield_requested; then return 0; fi
  detail_elapsed=$((SECONDS - detail_started))
  (( detail_elapsed < 2 )) || say "ci admission detail gated_ready=${detail_elapsed}s"
  detail_started=$SECONDS
  ci_defer_unapproved
  if declare -F aged_pr_admission_yield_requested >/dev/null 2>&1 && aged_pr_admission_yield_requested; then return 0; fi
  detail_elapsed=$((SECONDS - detail_started))
  (( detail_elapsed < 2 )) || say "ci admission detail defer_unapproved=${detail_elapsed}s"
  detail_started=$SECONDS
  ci_assign_wip
  detail_elapsed=$((SECONDS - detail_started))
  (( detail_elapsed < 2 )) || say "ci admission detail wip_assignment=${detail_elapsed}s"
  ci_slot_starve_watch
  ci_cancel_stale_watch
}

# ---------- CI admission station (scheduler.sh --ci-admission) ----------
# The full tick took 1329-1668 s and the refill is nearly out of budget, so slots waited on both. The station runs
# ci_admission alone, on loop.sh's short cadence, under its own lock. It never holds SCHED_LOCK across a pass: every
# ledger write goes through set_unit/units_update, which take that lock per write, as ci_admission already does while
# the tick yields it. The tick keeps running ci_admission itself unless a station pass started recently.
ci_in_station() { [[ -n "${CI_STATION_DEADLINE:-}" ]]; }
ci_pass_stop() { # 0 = stop before the next unit: PAUSE appeared, or the station's own time bound is spent
  if declare -F aged_pr_admission_yield_requested >/dev/null 2>&1 && aged_pr_admission_yield_requested; then return 0; fi
  ci_in_station || return 1
  if [[ -e "$PAUSE_FILE" ]]; then say "ci station stopped: paused by $PAUSE_FILE"; return 0; fi
  (( SECONDS >= CI_STATION_DEADLINE ))
}
ci_station_fresh() { # 0 = a station pass started within the freshness window, so the tick skips ci_admission
  local at; at="$(cat "$A/.ci-station-epoch" 2>/dev/null)"
  [[ "$at" =~ ^[0-9]+$ ]] && (( $(date +%s) - at < ${AUTOPI_CI_STATION_FRESH_SECONDS:-900} ))
}
ci_station_tick() {
  # Own ETag cache: gh_api_cached writes body and etag as two files, and the tick and refill share the default dir.
  # The starvation watch counts passes; 3 slow ticks was about an hour, so keep that span at 120 s passes.
  local old limit gh_calls rest_used CI_STATION_DEADLINE="" GH_ETAG_DIR="$A/.gh-etag-ci" CI_SLOT_STARVE_SLOW_TICKS="${CI_SLOT_STARVE_SLOW_TICKS:-30}"
  cd "$ROOT" || { echo "scheduler: root $ROOT unavailable" >&2; return 1; }
  if ! mkdir "$CI_STATION_LOCK" 2>/dev/null; then
    old="$(cat "$CI_STATION_LOCK/pid" 2>/dev/null || true)"
    if [[ "$old" =~ ^[0-9]+$ ]] && kill -0 "$old" 2>/dev/null; then return 0; fi # a pass is still running
    rm -rf -- "$CI_STATION_LOCK"
    mkdir "$CI_STATION_LOCK" 2>/dev/null || return 0
  fi
  echo "$$" > "$CI_STATION_LOCK/pid"
  # set_unit installs its own EXIT trap, so release explicitly; a killed pass leaves a dead pid that the next pass clears.
  date +%s > "$A/.ci-station-epoch" # also while paused: the tick must not start a second admitter
  if [[ -e "$PAUSE_FILE" ]]; then
    say "ci station paused by $PAUSE_FILE: no admission"
  elif ! state_schema_ok; then
    say "state schema invalid; ci station stopped before external actions"
  else
    limit="${AUTOPI_CI_ADMISSION_LIMIT_SECONDS:-240}"
    [[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=240
    CI_STATION_DEADLINE=$((SECONDS + limit))
    tick_gh_calls_begin
    git -C "$ROOT" fetch -q origin main 2>/dev/null || :
    MAIN_HEAD="$(git -C "$ROOT" rev-parse -q --verify refs/remotes/origin/main 2>/dev/null)"
    # Same order as the refill: the supervisor-owned marking comes before any acting phase.
    mark_supervisor_owned_units
    release_session_pr_units
    if supervisor_marking_deferred; then
      say "ci station held: supervisor-owned marking deferred"
    else
      ci_admission
      merge_tree_sweep # after admission, own time bound: a conflict found when main moves starts its repair now, not at review or merge
    fi
    gh_calls="$(tick_gh_calls_summary)"
    rest_used="$(tick_rest_usage_summary)"
    say "ci station done secs=$SECONDS $gh_calls limit=${limit}s ended=$(date -u +%H:%M:%SZ) $rest_used"
    rm -f -- "$GH_TICK_CALLS_FILE" "$TICK_INTAKE_READS_FILE" "$TICK_INTAKE_READS_FILE.lock" "$TICK_INTAKE_READS_FILE.reached" 2>/dev/null || :
  fi
  [[ "$(cat "$CI_STATION_LOCK/pid" 2>/dev/null)" != "$$" ]] || rm -rf -- "$CI_STATION_LOCK"
}
