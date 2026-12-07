aged_pr_has_worker() {
  local pr="$1" issue="${2:-0}"
  [[ -s "$WORKERS" && -s "$UNITS" ]] || return 2
  jqf -e --argjson pr "$pr" --argjson issue "$issue" --slurpfile units "$UNITS" '
    any($units[0].units[]; (.pr == $pr or ($issue > 0 and .issue == $issue)) and
      (.self_check_pid != null or .precheck_pid != null or .advisor_pid != null)) or
    any(.workers[]?; .harvested != true and (. as $worker |
      (($issue > 0) and (($worker.issue // "" | tostring) == ($issue | tostring))) or
      any($units[0].units[]; .id == $worker.unit and (.pr == $pr or (($issue > 0) and .issue == $issue)))))' "$WORKERS" >/dev/null
}

aged_pr_save() {
  local file="$1" key="$2" value="$3" tmp="$1.$BASHPID.tmp"
  jqf -c --arg key "$key" --argjson value "$value" '.[$key] = $value' "$file" > "$tmp" && mv -- "$tmp" "$file"
}

aged_pr_reserve() {
  local fd turn_fd file="$A/.aged-pr-reservations/pr-$prn.json" issue="${n:-0}" tmp worker_status=0 gate_status=0 own_lock=false lock_started
  local wait_seconds="${AGED_PR_ADMISSION_WAIT_SECONDS:-10}"
  [[ "$wait_seconds" =~ ^[1-9][0-9]*$ ]] || wait_seconds=10
  mkdir -p -- "${file%/*}" || return 1
  if [[ "${SCHED_LOCK_HELD:-false}" != true ]]; then acquire_scheduler_lock_wait || return 1; own_lock=true; fi
  release_scheduler_lock
  exec {turn_fd}>"$A/.aged-pr-admission-turnstile" || gate_status=1
  if (( gate_status == 0 )); then aged_pr_wait_for_exclusive "$turn_fd" || gate_status=75; fi
  if (( gate_status == 0 )); then exec {fd}>"$A/.aged-pr-admission.lock" || gate_status=1; fi
  if (( gate_status == 0 )); then aged_pr_wait_for_exclusive "$fd" || gate_status=75; fi
  if (( gate_status == 0 )); then
    AUTOPI_GH_TIMEOUT_SECONDS=8 aged_pr_read_remote "$prn" || gate_status=1
    if (( gate_status == 0 )); then jqf -e --arg head "$head" '.state == "OPEN" and .headRefOid == $head and .baseRefName == "main"' <<<"$AGED_PR_REMOTE" >/dev/null || gate_status=1; fi
  fi
  if (( gate_status != 0 )); then
    [[ -z "${fd:-}" ]] || exec {fd}>&-; fd=""
    [[ -z "${turn_fd:-}" ]] || exec {turn_fd}>&-; turn_fd=""
  fi
  lock_started=$SECONDS
  phase_mark lock_wait
  if ! acquire_scheduler_lock_wait "$wait_seconds"; then
    TICK_LOCK_WAIT=$((TICK_LOCK_WAIT + SECONDS - lock_started))
    [[ -z "${fd:-}" ]] || exec {fd}>&-
    [[ -z "${turn_fd:-}" ]] || exec {turn_fd}>&-
    reacquire_scheduler_lock_timed || return 1
    phase_mark aged_pr_lifecycle
    [[ "$own_lock" != true ]] || release_scheduler_lock
    return 75
  fi
  TICK_LOCK_WAIT=$((TICK_LOCK_WAIT + SECONDS - lock_started))
  phase_mark aged_pr_lifecycle
  if (( gate_status == 0 )); then aged_pr_row_revalidate || gate_status=1; fi
  if (( gate_status == 0 )) && jqf -e --argjson pr "$prn" 'index($pr) != null' <<<"$live_prs" >/dev/null; then gate_status=1; fi
  if (( gate_status == 0 )) && handoff_pr_waiting "$prn" "$issue"; then gate_status=1; fi
  if (( gate_status == 0 )) && aged_pr_reserved "$prn" "$issue"; then gate_status=1; fi
  if (( gate_status == 0 )); then
    aged_pr_has_worker "$prn" "$issue" || worker_status=$?
    if [[ "$worker_status" != 1 ]]; then if [[ "$worker_status" == 0 ]]; then gate_status=75; else gate_status=1; fi; fi
  fi
  tmp="$file.$BASHPID.tmp"
  if (( gate_status == 0 )) && { ! jqf -cn --argjson pr "$prn" --argjson issue "$issue" --arg branch "$branch" --arg head "$head" \
    --arg created "$created" --argjson age "$age" --arg behind "${behind:-?}" --arg action "$action" \
    --arg class "$close_class" --arg reason "$close_reason" --arg title "$intent_title" --arg body "$intent_body" \
    --arg since "$(date -u -d "@$((NOW_EPOCH - 60))" +%FT%TZ)" \
    '{pr:$pr,issue:$issue,branch:$branch,head:$head,created:$created,age:$age,behind:$behind,action:$action,class:$class,reason:$reason,title:$title,body:$body,since:$since,replacement:null,pr_closed:false,issue_closed:false,unit_closed:false}' > "$tmp" \
    || ! mv -- "$tmp" "$file"; }; then gate_status=1; fi
  [[ -z "${fd:-}" ]] || exec {fd}>&-
  [[ -z "${turn_fd:-}" ]] || exec {turn_fd}>&-
  [[ "$own_lock" != true ]] || release_scheduler_lock
  return "$gate_status"
}

aged_pr_find_or_create() {
  local rows prefix="重做（旧 PR #${prn}）：" url number labels prio="" created_at
  local -a prio_args=()
  AGED_PR_REPLACEMENT=""
  if [[ "${AGED_PR_ISSUE_SEARCH_BATCH:-false}" == true ]]; then
    [[ "${AGED_PR_ISSUE_SEARCH_READY:-false}" == true ]] || return 1
    [[ "$reserved_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
    rows="$AGED_PR_ISSUE_SEARCH_ROWS"
  else
    rows="$(gh api --paginate "repos/{owner}/{repo}/issues?state=all&sort=created&direction=desc&per_page=100&since=$reserved_at" 2>/dev/null)" || return 1
    rows="$(jqf -s -c '[.[][]]' <<<"$rows")" || return 1
  fi
  number="$(jqf -r --arg prefix "$prefix" --arg since "$reserved_at" \
    '[.[] | select((.updated_at // "") >= $since and .pull_request == null and (.state | ascii_upcase) == "OPEN" and (.title | startswith($prefix)))] | sort_by(.number) | .[0].number // empty' <<<"$rows")" || return 1
  if [[ "$number" =~ ^[1-9][0-9]*$ ]]; then AGED_PR_REPLACEMENT="$number"; return 0; fi
  labels="$(gh label list --limit 1000 --json name --jq '.[].name' 2>/dev/null)" || return 1
  if ! grep -Fxq on-hold <<<"$labels"; then gh label create on-hold --color ededed --description 'Issue work is paused' >/dev/null 2>&1 || return 1; fi
  [[ -z "$n" ]] || prio="$(gh issue view "$n" --json labels 2>/dev/null | jqf -r '[.labels[].name | select(startswith("priority:"))][0] // empty')" || prio=""
  [[ -z "$prio" ]] || prio_args=(--label "$prio")
  url="$(scheduler_auto_filed_issue_create --title "${prefix}${intent_title}" \
    --body "$(aged_pr_ticket_body "$prn" "$branch" "$age" "$behind" "$n" "$intent_title" "$intent_body")" --label on-hold "${prio_args[@]}" 2>/dev/null)" || return 1
  number="${url##*/}"
  [[ "$number" =~ ^[1-9][0-9]*$ ]] || return 1
  if [[ "${AGED_PR_ISSUE_SEARCH_BATCH:-false}" == true ]]; then
    created_at="$(date -u +%FT%TZ)" || return 1
    AGED_PR_ISSUE_SEARCH_ROWS="$(jqf -c --argjson number "$number" --arg title "${prefix}${intent_title}" --arg updated_at "$created_at" \
      '. + [{number:$number,pull_request:null,state:"OPEN",title:$title,updated_at:$updated_at}]' <<<"$AGED_PR_ISSUE_SEARCH_ROWS")" || return 1
  fi
  AGED_PR_REPLACEMENT="$number"
}

aged_pr_issue_search_snapshot() {
  local rows
  rows="$(gh api --paginate "repos/{owner}/{repo}/issues?state=all&sort=created&direction=desc&per_page=100&since=$1" 2>/dev/null)" || return 1
  AGED_PR_ISSUE_SEARCH_ROWS="$(jqf -s -c '[.[][]]' <<<"$rows")" || return 1
  AGED_PR_ISSUE_SEARCH_READY=true
}

aged_pr_read_remote() {
  tick_prs_changed
  AGED_PR_REMOTE="$(gh pr view "$1" --json state,headRefOid,baseRefName 2>/dev/null)"
}

aged_pr_close_remote_issue() {
  local issue="$1" replacement="$2" pr="$3" state
  state="$(gh issue view "$issue" --json state --jq .state 2>/dev/null)" || return 1
  [[ "$state" != CLOSED ]] || return 0
  [[ "$state" == OPEN ]] || return 1
  gh issue close "$issue" --comment "Autopilot 旧 PR 生命周期（#4360）：此票的意图已按当前 main 重开为 #${replacement}（原 PR #${pr} 超龄关闭，新票带原意图摘要）。本票随之关闭，如有问题请 reopen。" >/dev/null 2>&1 || return 1
  (scheduler_scope_lib gh-key-cache && gh_issue_state_invalidate "${REPO:-${ZF_REPO:-}}" "$issue") || :
}

aged_pr_make_ready() {
  coord_with_ticket "issue-$1" -- scheduler_issue_complete_aged_release "$1" "$prn"
}

aged_pr_discard_replacement() {
  local state
  state="$(gh issue view "$1" --json state --jq .state 2>/dev/null)" || return 1
  [[ "$state" != CLOSED ]] || return 0
  [[ "$state" == OPEN ]] || return 1
  gh issue close "$1" --comment "Autopilot: the original PR changed before the replacement was activated." >/dev/null 2>&1
}

aged_pr_cancel() {
  local file="$1" replacement="$2"
  if [[ -n "$replacement" ]]; then
    slow_call_yield aged_pr_lifecycle aged_pr_discard_replacement "$replacement" || return 1
  fi
  command unlink "$file"
}

aged_pr_resume_locked() {
  local file="$1" record state replacement issue unit_id close_reason
  record="$(cat "$file")" || return 1
  local prn branch head created age behind n action close_class intent_title intent_body reserved_at worker_status
  prn="$(jqf -r .pr <<<"$record")"; branch="$(jqf -r .branch <<<"$record")"; head="$(jqf -r .head <<<"$record")"
  created="$(jqf -r .created <<<"$record")"; age="$(jqf -r .age <<<"$record")"; behind="$(jqf -r .behind <<<"$record")"
  issue="$(jqf -r .issue <<<"$record")"; n="$issue"; [[ "$n" != 0 ]] || n=""
  action="$(jqf -r .action <<<"$record")"; close_class="$(jqf -r .class <<<"$record")"; close_reason="$(jqf -r .reason <<<"$record")"
  intent_title="$(jqf -r .title <<<"$record")"; intent_body="$(jqf -r .body <<<"$record")"
  reserved_at="$(jqf -r .since <<<"$record")"
  replacement="$(jqf -r '.replacement // empty' <<<"$record")"
  if [[ "$action" == reopen && -z "$replacement" ]]; then
    slow_call_yield aged_pr_lifecycle aged_pr_find_or_create || { say "aged PR#$prn: new ticket create failed; retry next tick"; return 1; }
    replacement="$AGED_PR_REPLACEMENT"
    aged_pr_save "$file" replacement "$replacement" || return 1
  fi
  if [[ "$(jqf -r .pr_closed "$file")" != true ]]; then
    slow_call_yield aged_pr_lifecycle aged_pr_read_remote "$prn" || return 1
    state="$(jqf -r '.state // empty' <<<"$AGED_PR_REMOTE")"
    if [[ "$state" == OPEN ]]; then
      if ! jqf -e --arg head "$head" '.headRefOid == $head and .baseRefName == "main"' <<<"$AGED_PR_REMOTE" >/dev/null; then
        aged_pr_cancel "$file" "$replacement"; return $?
      fi
      worker_status=0; aged_pr_has_worker "$prn" "$issue" || worker_status=$?
      [[ "$worker_status" == 1 ]] || return 1
      handoff_pr_waiting "$prn" "$issue" && return 1
      if [[ "$action" == reopen ]]; then close_class="仍需要"; close_reason="原意图已按新 main 重开为 #${replacement}"; fi
      slow_call_yield aged_pr_lifecycle aged_pr_close_write "$prn" "$branch" "$age" "$behind" "$close_class" "$close_reason" "$replacement" || return 1
    elif [[ "$state" == MERGED ]]; then
      aged_pr_cancel "$file" "$replacement"; return $?
    elif [[ "$state" != CLOSED ]]; then
      return 1
    fi
    aged_pr_save "$file" pr_closed true || return 1
  fi
  if [[ "$(jqf -r .unit_closed "$file")" != true ]]; then
    unit_id="$(jqf -r --argjson pr "$prn" '[.units[] | select(.pr == $pr) | .id] | first // empty' "$UNITS")"
    if [[ -n "$unit_id" ]]; then
      if [[ "$action" == reopen ]]; then close_class="仍需要"; close_reason="原意图已按新 main 重开为 #${replacement}"; fi
      set_unit "$unit_id" "$(hist aged-triage "${close_class}: ${close_reason}") | .stage=\"closed\"" || return 1
    fi
    aged_pr_save "$file" unit_closed true || return 1
  fi
  if [[ "$action" == reopen ]]; then
    slow_call_yield aged_pr_lifecycle aged_pr_read_repoint_prs || return 1
    aged_pr_repoint_dependents "$prn" "$replacement" "$n" "$AGED_PR_REPOINT_PRS" || return 1
    if [[ "$issue" != 0 ]] && aged_pr_other_delivery "$prn" "$issue" "$AGED_PR_REPOINT_PRS"; then
      aged_pr_save "$file" issue_closed true || return 1
    fi
  fi
  if [[ "$action" == reopen && "$issue" != 0 && "$(jqf -r .issue_closed "$file")" != true ]]; then
    slow_call_yield aged_pr_lifecycle aged_pr_close_remote_issue "$issue" "$replacement" "$prn" || return 1
    aged_pr_save "$file" issue_closed true || return 1
  fi
  if [[ "$action" == reopen ]]; then
    slow_call_yield aged_pr_lifecycle aged_pr_make_ready "$replacement" || return 1
  fi
  command unlink "$file"
}

aged_pr_resume() {
  local file="$1" fd rc=0 lock="${1%.json}.lock"
  exec {fd}>"$lock" || return 1
  flock -x -n "$fd" || { exec {fd}>&-; return 1; }
  if [[ -e "$file" ]]; then aged_pr_resume_locked "$file" || rc=$?; fi
  if [[ ! -e "$file" ]]; then command unlink "$lock" 2>/dev/null || :; fi
  exec {fd}>&-
  return "$rc"
}
