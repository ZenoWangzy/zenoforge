declare -F slow_call_yield >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/lock-free-calls.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/aged-pr-reservations.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/aged-pr-actions.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/aged-pr-dependencies.sh"

# ---------- 4b. 环节 SLO 护栏：每个等待环节有预算，超了写 alerts/slo.md（每单元每次停留只报一次） ----------
handoff_pr_waiting() { # PR issue: unresolved handoffs retain every associated PR
  local pr_number="$1" n="${2:-0}" state_file episode read_status related_issues
  jqf -e --argjson pr "$pr_number" 'index($pr) != null' <<<"${HANDOFF_WAIT_PRS:-[]}" >/dev/null && return 0
  related_issues="$(jqf -r --argjson pr "$pr_number" '
    [.[] | select(.number == $pr) | (.body // "")
      | [match("(?i)\\b(?:fix(?:es)?|closes|resolves)[[:space:]:]+#(?<id>[0-9]+)"; "g") | .captures[0].string] as $fixes
      | [match("(?im)^[[:space:]]*[-*]?[[:space:]]*refs[[:space:]:]+#(?<id>[0-9]+)"; "g") | .captures[0].string] as $refs
      | (if ($fixes | length) > 0 then $fixes else $refs end)[] | tonumber] | unique | .[]' <<<"${HANDOFF_PR_CENSUS:-[]}")" || return 0
  for n in "$n" $related_issues; do
    jqf -e --argjson pr "$pr_number" --argjson n "$n" 'any(.units[]; .hold_handoff_waiting == true and (.pr == $pr or .issue == $n or ((.hold_handoff_wait_issues // []) | index($n)) != null))' "$UNITS" >/dev/null && return 0
    (( n > 0 )) || continue
    state_file="$ZF_ISSUE_STATE_DIR/$n.json"
    if episode="$(jqf_optional_file "$state_file" -r 'select(.state == "ready-for-agent") | .scheduler_handoff.episode // empty' 2>/dev/null)"; then :
    else
      read_status=$?
      (( read_status == 64 )) || return "$read_status"
      episode=""
    fi
    [[ -n "$episode" ]] || continue
    ! units_history_index | jqf -e --argjson n "$n" --arg episode "$episode" 'any(.units[]; .issue == $n and .hold_handoff_episode == $episode)' >/dev/null && return 0
  done
  return 1
}
orphan_issue_states() { # issue numbers... → {number:{number,state,assignees,labels}} from one targeted GraphQL census
  (( $# > 0 )) || { printf '{}\n'; return 0; }
  local query="" number
  for number in "$@"; do
    [[ "$number" =~ ^[0-9]+$ ]] || continue
    query+=" i$number: issue(number: $number) { number state assignees(first: 100) { nodes { login } } labels(first: 100) { nodes { name } } }"
  done
  [[ -n "$query" ]] || { printf '{}\n'; return 0; }
  gh_graphql_cached api graphql -F owner='{owner}' -F name='{repo}' \
    -f query="query(\$owner: String!, \$name: String!) { repository(owner: \$owner, name: \$name) {$query} }" \
    --jq '.data.repository | to_entries | map(select(.value != null) | {key:(.key[1:]),value:{number:.value.number,state:.value.state,assignees:[.value.assignees.nodes[]?.login],labels:[.value.labels.nodes[]?.name]}}) | from_entries' 2>/dev/null
}
# Row 898：孤儿处理的 GitHub 调用让开台账锁（decide 在锁内、调用在 slow_call_yield 窗口、写回前重校验）。
orphan_census_collect() { # issue numbers… → ORPHAN_CENSUS（失败为空）；台账锁外运行
  ORPHAN_CENSUS="$(orphan_issue_states "$@")" || ORPHAN_CENSUS=""
  return 0
}
orphan_pr_census_collect() { ORPHAN_PRS="$(tick_prs)" || ORPHAN_PRS=""; }
orphan_pr_close() { # pr comment → ORPHAN_ACTION_OK；台账锁外运行
  ORPHAN_ACTION_OK=false
  gh pr close "$1" --comment "Autopilot: $2" >/dev/null 2>&1 && ORPHAN_ACTION_OK=true
  return 0
}
orphan_pr_ready() { # pr → 无返回值；台账锁外运行
  gh pr ready "$1" >/dev/null 2>&1 || :
  return 0
}
orphan_gated_flag() { # pr → ORPHAN_ACTION_OK（gated_flag_pr 的加标签）；台账锁外运行
  ORPHAN_ACTION_OK=false
  gated_flag_pr "$1" && ORPHAN_ACTION_OK=true
  return 0
}
reconcile_orphan_prs() {
  local last prs agent_prs states_by_number orphan_issue_numbers blocked rows n prn branch draft title issue_state issue_labels gated reg=0 max="${ORPHAN_REGISTER_MAX:-3}" agent_left=0 foreign=0 now
  local -a issue_numbers=()
  last="$(cat "$A/orphan-check.epoch" 2>/dev/null)"
  [[ "$last" =~ ^[0-9]+$ ]] && (( NOW_EPOCH - last < ${ORPHAN_CHECK_SECONDS:-1800} )) && return 0
  echo "$NOW_EPOCH" > "$A/orphan-check.epoch"
  tick_prs_prime
  prs="$(tick_prs)" || return 0
  # Same rule as release_session_pr_units: a PR without the gated label is a session's, so never adopt or close it here.
  agent_prs="$prs"
  [[ "$(jqf -r '.factory_prs_only // false' <<<"$CFG")" != true ]] \
    || agent_prs="$(jqf -c --arg l "$GATED_LABEL" 'map(select(any(.labels[]?; .name == $l)))' <<<"$prs")"
  blocked="$(jqf -c '[.units[] | select(.stage=="blocked-external" and .blocked_on != null) | .blocked_on]' "$UNITS")"
  orphan_issue_numbers="$(jqf -c --slurpfile u <(units_history_index) '
      ($u[0].units | map(.pr) | map(select(. != null))) as $known
      | [.[] | select(.number as $n | $known | index($n) | not)
          | (try (.headRefName | capture("^agent/(auto-)?issue-(?<n>[0-9]+)$").n | tonumber) catch null)
          | select(. != null)] | unique' <<<"$agent_prs")" || return 0
  mapfile -t issue_numbers < <(jqf -r '.[]' <<<"$orphan_issue_numbers")
  if (( ${#issue_numbers[@]} > 0 )); then
    # Row 898: 孤儿 issue 的 GraphQL 普查在锁外跑（一次让锁窗口），失败照旧跳过本轮。
    slow_call_yield reconcile_orphan_prs orphan_census_collect "${issue_numbers[@]}" || return 1
    states_by_number="$ORPHAN_CENSUS"
    [[ -n "$states_by_number" ]] || return 0
  else
    states_by_number='{}'
  fi
  rows="$(jqf -r --slurpfile u <(units_history_index) --slurpfile b <(printf '%s' "$blocked") --slurpfile states <(printf '%s' "$states_by_number") '
      ($u[0].units | map(.pr) | map(select(. != null))) as $known
      | map(select(.number as $n | $known | index($n) | not))
      | map(((.headRefName | capture("^agent/(auto-)?issue-(?<n>[0-9]+)$").n | tonumber)? // null) as $i
          | . + {issue:$i})
      | map(.issue as $i | . + {blocks: ($i != null and ($b[0] | index($i)) != null), issue_state: (if $i != null then ($states[0][($i | tostring)].state // "UNKNOWN") else "UNKNOWN" end),
          issue_labels: (if $i != null then ($states[0][($i | tostring)].labels // []) else [] end)})
      | sort_by([(if .blocks then 0 else 1 end), .number]) | .[]
      | "\(.number)\t\(.headRefName)\t\(.isDraft)\t\(.issue // "")\t\(.title | gsub("\t"; " "))\t\(.issue_state)\t\(.issue_labels | tojson)"' <<<"$agent_prs")"
  now="$(date -u +%FT%TZ)"
  # 生产热修的源 PR 先收（任意分支），它们挡着所有 Example 发布（release_train.sh 写 release-blockers.json）。
  for prn in $(jqf_optional_file "$A/release-blockers.json" -r '.blockers[]?' 2>/dev/null); do
    [[ "$prn" =~ ^[0-9]+$ ]] || continue
    scheduler_lock_yield_between_units || return 1
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]]; then
      if [[ -n "${TICK_PRS:-}" ]]; then prs="$TICK_PRS"; else
        slow_call_yield reconcile_orphan_prs orphan_pr_census_collect || return 1
        [[ -n "$ORPHAN_PRS" ]] || continue
        prs="$ORPHAN_PRS"; TICK_PRS="$prs"; tick_prs_helper_cache_invalidate
      fi
      jqf_optional_file "$A/release-blockers.json" -e --argjson p "$prn" 'any(.blockers[]?; . == $p)' >/dev/null 2>&1 || continue
    fi
    if [[ -n "${HANDOFF_PR_CENSUS:-}" && "${HANDOFF_CENSUS_PARTIAL:-0}" == 1 ]]; then
      handoff_include_pr "$prn" || continue
      register_new_issues 1 reuse
    fi
    handoff_pr_waiting "$prn" 0 && continue
    jqf -e --argjson p "$prn" 'any(.units[]; .pr == $p)' <(units_history_index) >/dev/null && continue
    jqf -e --argjson p "$prn" 'any(.[]; .number == $p)' <<<"$prs" >/dev/null || continue
    jqf -c --argjson prn "$prn" --arg b "$(jqf -r --argjson p "$prn" '.[] | select(.number == $p) | .headRefName' <<<"$prs")" \
      --arg t "$(jqf -r --argjson p "$prn" '.[] | select(.number == $p) | .title' <<<"$prs")" --arg now "$now" --arg h "$HOTPATCH_HINT" \
      --argjson owned "$(hotfix_lane_supervisor_owned && echo true || echo false)" \
      '.units += [({id:("pr-"+($prn|tostring)), title:$t, stage:"review-pending", pr:$prn, branch:$b, critical:true, hotpatch:true, repair_hint:$h,
        note:"release blocker: production hot patch not on main; forward-port and merge first",
        history:[{stage:"orphan-registered", result:"release blocker (carried production hot patch)", at:$now}]}
        + (if $owned then {supervisor_owned:true} else {} end))]' "$UNITS" | write_state "$UNITS"
    say "release-blocker PR#$prn registered (carried production hot patch)"
  done
  while IFS=$'\t' read -r prn branch draft n title issue_state issue_labels; do
    [[ "$prn" =~ ^[0-9]+$ ]] || continue
    scheduler_lock_yield_between_units || return 1
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]]; then
      if [[ -n "${TICK_PRS:-}" ]]; then prs="$TICK_PRS"; else
        slow_call_yield reconcile_orphan_prs orphan_pr_census_collect || return 1
        [[ -n "$ORPHAN_PRS" ]] || continue
        prs="$ORPHAN_PRS"; TICK_PRS="$prs"; tick_prs_helper_cache_invalidate
      fi
      jqf -e --argjson p "$prn" --arg branch "$branch" --arg draft "$draft" \
        'any(.[]; .number==$p and .headRefName==$branch and ((.isDraft // false) | tostring)==$draft)' <<<"$prs" >/dev/null || continue
      if [[ "$n" =~ ^[0-9]+$ ]]; then
        slow_call_yield reconcile_orphan_prs orphan_census_collect "$n" || return 1
        states_by_number="$ORPHAN_CENSUS"
        [[ -n "$states_by_number" ]] || continue
        issue_state="$(jqf -r --arg n "$n" '.[$n].state // "UNKNOWN"' <<<"$states_by_number")"
        issue_labels="$(jqf -c --arg n "$n" '.[$n].labels // []' <<<"$states_by_number")"
      fi
    fi
    jqf -e --argjson p "$prn" 'any(.units[]; .pr == $p)' <(units_history_index) >/dev/null && continue
    if [[ ! "$n" =~ ^[0-9]+$ ]]; then foreign=$((foreign + 1)); continue; fi
    handoff_pr_waiting "$prn" "$n" && { agent_left=$((agent_left + 1)); continue; }
    if [[ "$issue_state" == CLOSED ]]; then
      tick_prs_changed
      slow_call_yield reconcile_orphan_prs orphan_pr_close "$prn" "issue #$n is closed; this PR outside the pipeline ledger is superseded." || return 1
      [[ "$ORPHAN_ACTION_OK" == true ]] && say "orphan PR#$prn closed: issue #$n is closed"
      continue
    fi
    if jqf -e --argjson n "$n" 'any(.units[]; .issue == $n)' <(units_history_index) >/dev/null; then
      # 台账单元自己没有 PR 又没结束时，这个孤儿 PR 可能就是唯一的实现：不关，也不再收一个单元，留给 supervisor。
      if ! jqf -e --argjson n "$n" 'any(.units[]; .issue == $n and (.pr != null or (.stage | test("^(merged|landed|closed|done)$"))))' <(units_history_index) >/dev/null; then
        agent_left=$((agent_left + 1)); say "orphan PR#$prn kept: issue #$n has a ledger unit without its own PR"; continue
      fi
      tick_prs_changed
      slow_call_yield reconcile_orphan_prs orphan_pr_close "$prn" "issue #$n is handled by $(jqf -r --argjson n "$n" '[.units[] | select(.issue == $n)][0].id' <(units_history_index)) in the pipeline ledger; this older PR is superseded." || return 1
      [[ "$ORPHAN_ACTION_OK" == true ]] && say "orphan PR#$prn closed: issue #$n already has a ledger unit"
      continue
    fi
    if (( reg >= max )); then agent_left=$((agent_left + 1)); continue; fi
    # 收编不 ready：draft 的 agent/issue-* 孤儿只加门控标签，批准且占到名额后才由名额门 ready；非 draft 孤儿保持旧路径直到第一次 repair。
    # 不符合门控条件的 draft（如 agent/auto-issue-*）沿用旧行为，ready 后走旧路径。
    gated=0
    if [[ "$draft" == true ]]; then
      if [[ "$branch" =~ $GATED_BRANCH_RE ]]; then
        slow_call_yield reconcile_orphan_prs orphan_gated_flag "$prn" || return 1
        [[ "$ORPHAN_ACTION_OK" == true ]] && gated=1
      else
        tick_prs_changed
        slow_call_yield reconcile_orphan_prs orphan_pr_ready "$prn" || return 1
      fi
    fi
    # Row 898: 加标签/ready 的窗口里可能有别的写收编了这个 PR，登记前重查一次，变了就跳过并记一行。
    if jqf -e --argjson p "$prn" 'any(.units[]; .pr == $p)' <(units_history_index) >/dev/null; then
      say "orphan skip PR#$prn: a ledger unit took the PR while the ledger lock was released"
      continue
    fi
    jqf -c --argjson prn "$prn" --argjson n "$n" --arg b "$branch" --arg t "$title" --arg now "$now" --argjson labels "${issue_labels:-[]}" \
      '.units += [{id:("pr-"+($prn|tostring)), title:$t, stage:"review-pending", pr:$prn, issue:$n, branch:$b, labels:$labels,
        critical:([.units[] | select(.stage=="blocked-external" and .blocked_on == $n)] | length > 0),
        history:[{stage:"orphan-registered", result:"open PR outside the ledger", at:$now}]}]' "$UNITS" | write_state "$UNITS"
    (( gated )) && set_unit "pr-$prn" '.gated=true'
    reg=$((reg + 1))
    say "orphan PR#$prn registered for review (issue #$n)"
  done <<<"$rows"
  scheduler_lock_yield_between_units || return 1
  echo "agent=$agent_left foreign=$foreign" > "$A/orphan-prs.count"
}
aged_pr_intent_issue() { # branch → issue number（agent/issue-N / agent/auto-issue-N），无则空
  [[ "$1" =~ ^agent/(auto-)?issue-([0-9]+)$ ]] && printf '%s' "${BASH_REMATCH[2]}"
  return 0
}
aged_pr_ticket_body() { # prn branch age behind issue intent_title intent_body
  local prn="$1" branch="$2" age="$3" behind="$4" issue="$5" title="$6" body="$7" origin_line
  origin_line="此票由旧 PR 生命周期 sweep 按 #4360 重开。
- 原 PR：#${prn}（分支 ${branch}，超龄关闭：年龄 $((age / 86400)) 天、落后 main ${behind} 个提交）"
  if [[ -n "$issue" ]]; then
    origin_line="$origin_line
- 原 ticket：#${issue}"
  fi
  printf '%s\n' "$origin_line" "
## 原意图摘要
${title}

${body:0:2000}

## 说明
旧 PR 经三分类判定为「仍需要」，未合入的改动按原意图在当前 main 上重做；原 PR 已关闭，理由见其 PR 评论。"
}
aged_pr_close_write() {
  local prn="$1" branch="$2" age="$3" behind="$4" class="$5" reason="$6" m="${7:-}" comment
  comment="Autopilot 旧 PR 生命周期（#4360）：关闭此 PR。
- 分类：${class}
- 理由：${reason}
- 触发：年龄 $((age / 86400)) 天、落后 main ${behind} 个提交（阈值 7 天 / 300 提交）"
  tick_prs_changed
  if ! gh pr close "$prn" --comment "$comment" >/dev/null 2>&1; then
    say "aged PR#$prn: close failed; retry next round"
    return 1
  fi
  say "aged PR#$prn ($branch): ${class} — ${reason}${m:+; reopened as #${m}}"
  return 0
}
aged_pr_close() {
  local unit_id
  aged_pr_close_write "$@" || return 1
  unit_id="$(jqf -r --argjson p "$1" '[.units[] | select(.pr == $p) | .id] | first // empty' "$UNITS")"
  [[ -z "$unit_id" ]] || set_unit "$unit_id" "$(hist aged-triage "${5}: ${6}") | .stage=\"closed\""
}
aged_pr_row_revalidate() { # 锁释放过之后（yield 或分类让锁）重取：PR 行未变、live_prs 重读；1 = 这一行跳过
  jqf -e --argjson p "$prn" --arg branch "$branch" --arg head "$head" --arg created "$created" \
    'any(.[]; .number==$p and .baseRefName=="main" and .headRefName==$branch and .headRefOid==$head and .createdAt==$created)' \
    <<<"$pr_json" >/dev/null || return 1
  live_prs="$(jqf -c --argjson cut "$((NOW_EPOCH - AGED_PR_AGE_SECONDS))" '[.units[]
      | select(.pr != null and (.stage | IN("merged","closed") | not))
      | select(((.supervisor_owned // false) == true) or (([.history[]?.at // empty | try fromdateiso8601 catch 0] | max // 0) > $cut)) | .pr]' <(units_history_doc))"
  return 0
}
aged_pr_classify() {
  local rc mt plus total files f missing file_total issue_json
  action="" close_class="" close_reason=""
  # 原 ticket 已关闭：意图已有结局，这个 PR 不再承载活的东西。
  if [[ -n "$n" ]]; then
    issue_json="$(gh issue view "$n" --json state,title,body 2>/dev/null)" || { say "aged PR#$prn: issue #$n unreadable; retry next round"; return 0; }
    if [[ "$(jqf -r .state <<<"$issue_json")" == CLOSED ]]; then
      action=close close_class="已在 main" close_reason="原 ticket #$n 已关闭，此 PR 不再承载活的意图"
      return 0
    fi
  fi
  if ! git -C "$ROOT" rev-parse -q --verify "$head^{commit}" >/dev/null 2>&1; then
    say "aged PR#$prn: head $head not fetchable; retry next round"; return 0
  fi
  plus="$(git -C "$ROOT" cherry "$main_ref" "$head" 2>/dev/null | grep -c '^+' || true)"
  total="$(git -C "$ROOT" cherry "$main_ref" "$head" 2>/dev/null | grep -c '^[-+]' || true)"
  if [[ "$plus" == 0 && "$total" -gt 0 ]]; then
    action=close close_class="已在 main" close_reason="$total 个提交的 patch-id 全部与 main 等价"
    return 0
  fi
  rc=0
  mt="$(git -C "$ROOT" merge-tree --write-tree "$main_ref" "$head" 2>/dev/null)" || rc=$?
  if [[ $rc -eq 0 ]]; then
    if [[ "$(head -1 <<<"$mt")" == "$(git -C "$ROOT" rev-parse -q --verify "$main_ref^{tree}" 2>/dev/null)" ]]; then
      action=close close_class="已在 main" close_reason="改动与 main 合并后的树与 main 完全一致，改动已经存在"
      return 0
    fi
  else
    files="$(git -C "$ROOT" diff --name-only "$(git -C "$ROOT" merge-base "$main_ref" "$head" 2>/dev/null)" "$head" 2>/dev/null)"
    file_total="$(grep -c . <<<"$files" || true)"
    missing=0
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      git -C "$ROOT" cat-file -e "$main_ref:$f" 2>/dev/null || missing=$((missing + 1))
    done <<<"$files"
    if (( file_total > 0 && missing == file_total )); then
      action=close close_class="已过时" close_reason="改动的 $file_total 个文件在 main 上已全部删除"
      return 0
    fi
    # 冲突只说明 main 动了，不说明意图过时：落到下方「仍需要」按原意图重开。
  fi
  # 仍需要：按原意图在新 main 上开新 ticket，旧 PR 关闭。
  if [[ -n "$n" ]]; then
    intent_title="$(jqf -r .title <<<"$issue_json")"; intent_body="$(jqf -r .body <<<"$issue_json")"
  else
    # 轻量 census 不带 body：标题取 census 行，正文按需单读这一条（tick_pr_body，进程内缓存）。
    # 读不到、空、字面 "null" 都不开票、留到下一轮：绝不把 "null" 当意图写进新 ticket（row 893 round 2）。
    intent_title="$(jqf -r --argjson pr "$prn" '[.[] | select(.number == $pr) | .title] | first // empty' <<<"$pr_json")"
    # 本 shell 直接调，缓存才落得下来；$(...) 里的写入回不到进程缓存
    tick_pr_body "$prn" >/dev/null 2>&1 && intent_body="${TICK_PR_BODY[$prn]}" || intent_body=""
    if [[ -z "$intent_body" || "$intent_body" == null ]]; then
      say "aged PR#$prn: pr view failed; retry next round"; return 0
    fi
  fi
  action=reopen
  return 0
}
aged_pr_collect() {
  tick_prs_prime
  pr_json="${TICK_PRS:-}"
  [[ -n "$pr_json" ]] || return 1
  git -C "$ROOT" fetch -q origin $(jqf -r 'map(select(.baseRefName == "main" and (.headRefName | test("^(agent|hand)/"))) | .headRefName) | unique | .[]' <<<"$pr_json") 2>/dev/null || true
}
aged_pr_candidate_behind() {
  behind=""
  if git -C "$ROOT" rev-parse -q --verify "$head^{commit}" >/dev/null 2>&1; then
    behind="$(git -C "$ROOT" rev-list --count "$head..$main_ref" 2>/dev/null)"
  fi
}
aged_pr_classify_candidate() {
  aged_pr_classify
  tick_prs_changed
  tick_prs_prime
  pr_json="${TICK_PRS:-}"
  [[ -n "$pr_json" ]]
}
aged_pr_lifecycle() {
  local last pr_json rows prn branch head created created_epoch age behind n intent_title intent_body
  local action close_class close_reason
  local live_prs done_n=0 left=0 reserve_status retry_reservation=false max="${AGED_PR_MAX:-6}" main_ref="refs/remotes/origin/main"
  [[ "${HANDOFF_CENSUS_PARTIAL:-0}" != 1 ]] || { say "aged PR lifecycle deferred: handoff PR census unavailable"; return 0; }
  aged_pr_recover
  last="$(cat "$A/aged-pr-check.epoch" 2>/dev/null || true)"
  [[ "$last" =~ ^[0-9]+$ ]] && (( NOW_EPOCH - last < ${AGED_PR_CHECK_SECONDS:-3600} )) && return 0
  echo "$NOW_EPOCH" > "$A/aged-pr-check.epoch"
  slow_call_yield aged_pr_lifecycle aged_pr_collect || return 0
  aged_pr_reconcile_refiles || return 1
  rows="$(jqf -r 'map(select(.baseRefName == "main" and (.headRefName | test("^(agent|hand)/"))))
      | sort_by(.createdAt) | .[]
      | [.number, .headRefName, .headRefOid, .createdAt] | @tsv' <<<"$pr_json")"
  # 超龄指无人推进：台账单元在年龄窗口内还有历史记录的 PR 是在途工作，不分类（10-29 同一拍关掉了刚复审 READY 的 #4004 和刚交付全绿的 #4022）。
  # supervisor-owned 热修单元同样视为在途：推进者是热修 supervisor 会话，台账里没有它的节拍，不能据此分类关 PR。
  live_prs="$(jqf -c --argjson cut "$((NOW_EPOCH - AGED_PR_AGE_SECONDS))" '[.units[]
      | select(.pr != null and (.stage | IN("merged","closed") | not))
      | select(((.supervisor_owned // false) == true) or (([.history[]?.at // empty | try fromdateiso8601 catch 0] | max // 0) > $cut)) | .pr]' <(units_history_doc))"
  while IFS=$'\t' read -r prn branch head created; do
    scheduler_lock_yield_between_units || return 1
    [[ "$prn" =~ ^[0-9]+$ && "$head" =~ $SHA_RE ]] || continue
    jq -e --argjson p "$prn" 'index($p) != null' <<<"$live_prs" >/dev/null && continue
    n="$(aged_pr_intent_issue "$branch")"
    if [[ -z "$n" ]]; then n="$(jqf -r --argjson pr "$prn" '[.units[] | select(.pr == $pr) | .issue | select(type == "number" and . > 0)] | unique | if length == 1 then .[0] elif length == 0 then empty else "ambiguous" end' <(units_history_index))" || continue; fi
    [[ "$n" != ambiguous ]] || continue
    handoff_pr_waiting "$prn" "${n:-0}" && continue
    created_epoch="$(ap_iso_epoch "$created")"
    [[ "$created_epoch" =~ ^[0-9]+$ && "$created_epoch" -gt 0 ]] || continue
    age=$(( NOW_EPOCH - created_epoch ))
    slow_call_yield aged_pr_lifecycle aged_pr_candidate_behind || continue
    if (( age <= AGED_PR_AGE_SECONDS )) && [[ "${behind:-0}" -le $AGED_PR_BEHIND_COMMITS ]]; then continue; fi
    if (( done_n >= max )); then left=$((left + 1)); continue; fi
    intent_title=""; intent_body=""
    slow_call_yield aged_pr_lifecycle aged_pr_classify_candidate || continue
    aged_pr_row_revalidate || continue
    jq -e --argjson p "$prn" 'index($p) != null' <<<"$live_prs" >/dev/null && continue
    handoff_pr_waiting "$prn" "${n:-0}" && continue
    [[ "$action" == close || "$action" == reopen ]] || continue
    reserve_status=0; aged_pr_reserve || reserve_status=$?
    if (( reserve_status != 0 )); then [[ "$reserve_status" != 75 ]] || retry_reservation=true; continue; fi
    aged_pr_resume "$A/.aged-pr-reservations/pr-$prn.json" || continue
    done_n=$((done_n + 1))
  done <<<"$rows"
  scheduler_lock_yield_between_units || return 1
  (( done_n > 0 || left > 0 )) && say "aged PR lifecycle: classified=$done_n deferred=$left"
  echo "classified=$done_n deferred=$left" > "$A/aged-prs.count"
  [[ "$retry_reservation" != true ]] || command unlink "$A/aged-pr-check.epoch" 2>/dev/null || :
  return 0
}
