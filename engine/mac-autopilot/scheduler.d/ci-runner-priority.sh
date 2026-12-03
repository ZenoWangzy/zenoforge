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
  local row number author
  row="$(jqf -c --arg run "$1" 'first(.[] | select((.databaseId | tostring) == $run)) // {}' <<<"$2")" || return 1
  number="$(jqf -r '.pullRequests[0] // empty' <<<"$row")"
  if [[ -n "$number" ]]; then
    author="$(jqf -r --arg number "$number" 'first(.[] | select((.number | tostring) == $number) | .author.login) // empty' <<<"${TICK_PRS:-[]}")" || return 1
    [[ -n "$author" ]] || author="$(gh_api_cached "pr-author-$number" "repos/{owner}/{repo}/pulls/$number" --jq .user.login)" || return 1
    printf '%s\n' "$author"
    return 0
  fi
  author="$(jqf -r --arg branch "$(jqf -r '.headBranch // empty' <<<"$row")" '[.[] | select(.headRefName == $branch) | .author.login][0] // empty' <<<"${TICK_PRS:-[]}")" || return 1
  [[ -n "$author" ]] || author="$(jqf -r '.actor // empty' <<<"$row")"
  printf '%s\n' "$author"
}
ci_priority_job_labels() {
  jqf -c --arg queued "$2" '[.[]
    | select(($queued != "true" or .status == "queued") and any(.labels[]?; ascii_downcase == "self-hosted"))
    | [.labels[]? | ascii_downcase] | unique]' <<<"$1"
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
    def compatible($a; $b):
      (specific($a)) as $a_specific | (specific($b)) as $b_specific
      | ((os($a) | length) == 0 or (os($b) | length) == 0 or common(os($a); os($b)))
        and ((arch($a) | length) == 0 or (arch($b) | length) == 0 or common(arch($a); arch($b)))
        and (($a_specific | length) == 0 or ($b_specific | length) == 0 or common($a_specific; $b_specific));
    any($left[]; . as $a | any($right[]; compatible($a; .)))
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
ci_priority_gated_ready_teammate() {
  local unit="$1" head="$2" pending runs run jobs labels prefix label teammate
  pending="$(ci_priority_unit_pending_teammate "$unit")" || return 2
  [[ -z "$pending" ]] || { printf '%s\n' "$pending"; return 0; }
  [[ "$CI_PRIORITY_QUEUE_READY" == true ]] || ci_priority_queue_refresh || return 2
  jqf -e 'length == 0' <<<"$CI_PRIORITY_AUTHORS" >/dev/null && return 1
  runs="$(unfinished_runs)" || return 2
  jqf -e 'type == "array"' <<<"$runs" >/dev/null || return 2
  while IFS= read -r run; do
    [[ -n "$run" ]] || continue
    jobs="$(ci_jobs_data "$run")" || return 2
    labels="$(ci_priority_job_labels "$jobs" false)" || return 2
    jqf -e 'length > 0' <<<"$labels" >/dev/null || continue
    if teammate="$(ci_priority_teammate_for_labels "$labels")"; then printf '%s\n' "$teammate"; return 0; fi
  done < <(jqf -r --arg head "$head" '.[] | select(.headSha == $head) | .databaseId' <<<"$runs")
  prefix="${ZF_CI_RUNNER_PREFIX-cihost-ci}"
  for label in "$prefix" "$prefix-light" "$prefix-priority" "$prefix-testcontainers" "${CI_TARGET_SUITES_LANE:-}"; do
    [[ -n "$label" ]] || continue
    labels="$(jqf -cn --arg label "$label" '[["self-hosted",$label]]')" || return 2
    if teammate="$(ci_priority_teammate_for_labels "$labels")"; then printf '%s\n' "$teammate"; return 0; fi
  done
  return 1
}
ci_priority_gated_ready_hold() {
  local teammate rc=0
  teammate="$(ci_priority_gated_ready_teammate "$1" "$2")" || rc=$?
  if (( rc == 0 )); then say "CI-PRIORITY hold teammate_run=$teammate factory_unit=$1: readiness deferred"; return 0; fi
  (( rc == 1 )) && return 1
  say "CI-PRIORITY readiness deferred factory_unit=$1: runner label snapshot unavailable"
  return 0
}
ci_priority_record_yield() {
  local entry run_json
  run_json="$(js "$2")" || return 1
  entry="$(jqf -cn --arg run "$2" --arg teammate "$3" --argjson labels "$4" \
    '{run_id:$run,teammate_run_id:$teammate,labels:$labels,resumed:false}')" || return 1
  set_unit "$1" ".ci_runner_yields = ((.ci_runner_yields // []) | if any(.[]; .run_id == $run_json) then map(if .run_id == $run_json then $entry else . end) else . + [$entry] end)"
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
      if [[ "$status" == queued || "$status" == waiting || "$status" == pending ]]; then
        say "CI-PRIORITY resume deferred teammate_run=$teammate factory_run=$run: factory retry remains queued"
      else
        ci_priority_clear_yield "$unit" "$run" || say "CI-PRIORITY state clear failed teammate_run=$teammate factory_run=$run"
      fi
    elif [[ "$status" == completed && "$conclusion" == cancelled ]]; then
      if gh run rerun "$run" --failed >/dev/null 2>&1; then
        [[ "$head" =~ $SHA_RE ]] && gh_commit_check_runs_invalidate "$head"
        ci_priority_mark_yield_resumed "$unit" "$run" \
          && say "CI-PRIORITY resume teammate_run=$teammate factory_run=$run" \
          || say "CI-PRIORITY resume state write failed teammate_run=$teammate factory_run=$run"
      else
        say "CI-PRIORITY resume failed teammate_run=$teammate factory_run=$run"
      fi
    elif [[ "$status" == queued || "$status" == waiting || "$status" == pending ]]; then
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
  jqf -e 'length == 0' <<<"$CI_PRIORITY_QUEUE" >/dev/null && return 1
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
