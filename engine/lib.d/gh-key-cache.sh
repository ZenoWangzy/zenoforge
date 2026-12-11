gh_key_cache_root() {
  if [[ -n "${GH_KEY_CACHE_DIR:-}" ]]; then
    printf '%s\n' "$GH_KEY_CACHE_DIR"
  elif [[ -n "${AGENT_HOME:-}" ]]; then
    printf '%s/state/gh-key-cache\n' "${AGENT_HOME%/}"
  else
    return 1
  fi
}

gh_key_cache_repo() {
  local repo="${GH_KEY_CACHE_REPO:-${REPO:-${GH_REPO:-${ZF_REPO:-}}}}" root="${ROOT:-${REPO_DIR:-$PWD}}" remote
  if [[ -z "$repo" ]]; then
    remote="$(git -C "$root" remote get-url origin 2>/dev/null || true)"
    repo="$(sed -E 's#^(git@[^:]+:|[a-z+]+://([^/@]+@)?[^/]+/)##; s#\.git$##' <<<"$remote")"
  fi
  printf '%s\n' "${repo:-$root}"
}

gh_key_cache_file() {
  local key="$1" repo root digest
  repo="$(gh_key_cache_repo)" || return 1
  root="$(gh_key_cache_root)" || return 1
  digest="$(printf '%s\0%s' "$repo" "$key" | sha256sum)" || return 1
  digest="${digest%% *}"
  [[ "$digest" =~ ^[[:xdigit:]]{64}$ ]] || return 1
  printf '%s/%s.json\n' "${root%/}" "$digest"
}

gh_key_cache_json_valid() {
  jq -e . >/dev/null 2>&1
}

gh_key_cache_array_valid() {
  jq -e 'type == "array"' >/dev/null 2>&1
}

gh_key_cache_pages_valid() {
  jq -se 'length > 0 and all(.[]; type == "array")' >/dev/null 2>&1
}

gh_pr_files_fetch() {
  gh api --paginate "repos/{owner}/{repo}/pulls/$2/files?per_page=100"
}

gh_pr_files_cached() {
  gh_key_cache_get "pr-files:$1:$2:$3" forever gh_key_cache_pages_valid gh_pr_files_fetch "$@"
}

gh_pr_files_fetch_for_repo() {
  gh api --paginate "repos/$1/pulls/$2/files?per_page=100"
}

gh_pr_files_cached_for_repo() {
  local repo="$1" pr="$2" sha="$3"
  GH_KEY_CACHE_REPO="$repo" gh_key_cache_get "pr-files:$repo:$pr:$sha" forever gh_key_cache_pages_valid gh_pr_files_fetch_for_repo "$repo" "$pr"
}

gh_pr_commits_fetch() {
  gh api --paginate "repos/{owner}/{repo}/pulls/$2/commits?per_page=100"
}

gh_pr_commits_cached() {
  gh_key_cache_get "pr-commits:$1:$2:$3" forever gh_key_cache_pages_valid gh_pr_commits_fetch "$@"
}

gh_issue_subissues_fetch() {
  local repo="$1" issue="$2" pages
  pages="$(gh api "repos/$repo/issues/$issue/sub_issues?per_page=100")" || return 1
  if jq -e 'type == "array" and length == 100' <<<"$pages" >/dev/null 2>&1; then
    pages="$(gh api "repos/$repo/issues/$issue/sub_issues?per_page=100" --paginate)" || return 1
  fi
  jq -cs 'add // []' <<<"$pages"
}

gh_issue_subissues_cached() {
  local repo="$1" issue="$2"
  gh_key_cache_get "sub-issues:$repo:$issue" 600 gh_key_cache_array_valid gh_issue_subissues_fetch "$repo" "$issue"
}

gh_issue_subissues_invalidate() {
  local repo="$1" issue="$2"
  gh_key_cache_invalidate "sub-issues:$repo:$issue"
  if declare -p NATIVE_PARENT_SUBISSUES_CACHE >/dev/null 2>&1; then unset 'NATIVE_PARENT_SUBISSUES_CACHE[$issue]'; fi
  if declare -p DEP_NATIVE_KIDS >/dev/null 2>&1; then unset 'DEP_NATIVE_KIDS[$issue]'; fi
}

gh_issue_blocked_by_fetch() {
  local repo="$1" issue="$2" dependencies
  dependencies="$(gh api "repos/$repo/issues/$issue/dependencies/blocked_by?per_page=100")" || return 1
  if jq -e 'type == "array" and length == 100' <<<"$dependencies" >/dev/null 2>&1; then
    dependencies="$(gh api --paginate "repos/$repo/issues/$issue/dependencies/blocked_by?per_page=100")" || return 1
  fi
  jq -cs 'add // []' <<<"$dependencies"
}

gh_issue_blocked_by_cached() {
  local repo="$1" issue="$2"
  gh_key_cache_get "blocked-by:$repo:$issue" 600 gh_key_cache_array_valid gh_issue_blocked_by_fetch "$repo" "$issue"
}

gh_issue_state_fetch() {
  gh api "repos/$1/issues/$2" --jq .state
}

gh_issue_state_valid() {
  local state
  state="$(cat)"
  [[ "$state" == open || "$state" == closed ]]
}

gh_issue_state_cached() {
  local repo="$1" issue="$2"
  gh_key_cache_get "issue-state:$repo:$issue" 300 gh_issue_state_valid gh_issue_state_fetch "$repo" "$issue"
}

gh_issue_state_invalidate() {
  gh_key_cache_invalidate "issue-state:$1:$2"
}

gh_runner_pages_fetch() {
  gh api --paginate "repos/$1/actions/runners?per_page=100"
}

gh_runner_pages_valid() {
  jq -se 'length > 0 and all(.[]; type == "object" and (.runners | type == "array"))' >/dev/null 2>&1
}

gh_runners_cached() {
  local repo="${1:-}" endpoint_repo
  if [[ -n "$repo" ]]; then endpoint_repo="$repo"; else repo="$(gh_key_cache_repo)"; endpoint_repo='{owner}/{repo}'; fi
  GH_KEY_CACHE_REPO="$repo" gh_key_cache_get "runners:$repo" 300 gh_runner_pages_valid gh_runner_pages_fetch "$endpoint_repo"
}

gh_commit_check_runs_fetch() {
  local sha="$1" endpoint_repo="${2:-}" first count rows row_count page=1 extra page_rows
  [[ -n "$endpoint_repo" ]] || endpoint_repo='{owner}/{repo}'
  first="$(gh api "repos/$endpoint_repo/commits/$sha/check-runs?per_page=100" 2>/dev/null)" || return 1
  jq -e 'type == "object" and (.check_runs | type == "array")' <<<"$first" >/dev/null 2>&1 || return 1
  count="$(jq -er '.total_count | numbers' <<<"$first" 2>/dev/null)" || { printf '%s' "$first"; return 0; }
  rows="$(jq -c '.check_runs' <<<"$first")" || return 1
  row_count="$(jq -er 'length' <<<"$rows")" || return 1
  while (( row_count < count )); do
    (( page < 50 )) || return 1
    page=$((page + 1))
    extra="$(gh api "repos/$endpoint_repo/commits/$sha/check-runs?per_page=100&page=$page" 2>/dev/null)" || return 1
    page_rows="$(jq -ce 'select(type == "object" and (.check_runs | type == "array")) | .check_runs' <<<"$extra")" || return 1
    rows="$(printf '%s\n%s\n' "$rows" "$page_rows" | jq -cs 'add')" || return 1
    row_count="$(jq -er 'length' <<<"$rows")" || return 1
  done
  printf '%s' "$rows" | jq -c --argjson total "$count" '{total_count:$total,check_runs:.}'
}

gh_commit_check_runs_complete() {
  jq -e 'type == "object" and (.check_runs | type == "array")
    and ((.total_count // (.check_runs | length)) <= (.check_runs | length))
    and all(.check_runs[]; ((.status // "") | ascii_downcase) == "completed")' >/dev/null 2>&1
}

gh_commit_check_runs_pending() {
  jq -e 'type == "object" and (.check_runs | type == "array")
    and ((.total_count // (.check_runs | length)) <= (.check_runs | length))
    and any(.check_runs[]; ((.status // "") | ascii_downcase) != "completed")' >/dev/null 2>&1
}

gh_commit_check_runs_pending_cache_fetch() {
  local sha="$1" repo="$2" endpoint_repo="${3:-}" ttl="${GH_CHECK_RUNS_PENDING_TTL:-30}"
  [[ -n "$endpoint_repo" ]] || endpoint_repo='{owner}/{repo}'
  GH_KEY_CACHE_REPO="$repo" gh_key_cache_get "check-runs-pending:$repo:$sha" "$ttl" gh_commit_check_runs_pending gh_commit_check_runs_fetch "$sha" "$endpoint_repo"
}

gh_actions_runs_for_sha_fetch() {
  gh api --paginate "repos/{owner}/{repo}/actions/runs?head_sha=$1&per_page=100"
}

gh_actions_runs_pages_valid() {
  jq -se 'length > 0 and all(.[]; type == "object" and (.workflow_runs | type == "array"))' >/dev/null 2>&1
}

gh_actions_runs_for_sha_cached() {
  local sha="$1" repo
  repo="$(gh_key_cache_repo)" || { gh_actions_runs_for_sha_fetch "$sha"; return $?; }
  gh_key_cache_get "workflow-runs:$repo:$sha" 15 gh_actions_runs_pages_valid gh_actions_runs_for_sha_fetch "$sha"
}

gh_workflow_runs_page_fetch() {
  gh api "$1"
}

gh_workflow_runs_page_valid() {
  jq -e 'type == "object" and (.workflow_runs | type == "array")' >/dev/null 2>&1
}

gh_workflow_runs_page_cached_for_repo() {
  local repo="$1" key="$2" endpoint="$3" ttl="${4:-15}"
  GH_KEY_CACHE_REPO="$repo" gh_key_cache_get "workflow-runs-page:$repo:$key" "$ttl" gh_workflow_runs_page_valid gh_workflow_runs_page_fetch "$endpoint"
}

gh_workflow_runs_slurped_fetch() {
  gh api "$1" --paginate --slurp
}

gh_workflow_runs_slurped_valid() {
  jq -e 'type == "array" and length > 0 and all(.[]; type == "object" and (.workflow_runs | type == "array"))' >/dev/null 2>&1
}

gh_workflow_runs_slurped_cached_for_repo() {
  local repo="$1" key="$2" endpoint="$3" ttl="${4:-15}"
  GH_KEY_CACHE_REPO="$repo" gh_key_cache_get "workflow-runs-pages:$repo:$key" "$ttl" gh_workflow_runs_slurped_valid gh_workflow_runs_slurped_fetch "$endpoint"
}

gh_run_view_fetch_for_repo() {
  local fields="${4:-headSha,attempt,status,conclusion,jobs}"
  if [[ "$3" == latest ]]; then
    gh run view "$2" --repo "$1" --json "$fields"
  else
    gh run view "$2" --repo "$1" --attempt "$3" --json "$fields"
  fi
}

gh_run_view_valid() {
  jq -e 'type == "object" and (.headSha | type == "string") and (.attempt | numbers) and (.jobs | type == "array")' >/dev/null 2>&1
}

gh_run_view_complete() {
  jq -e 'type == "object" and (.headSha | type == "string") and (.attempt | numbers)
    and ((.status // "") | ascii_downcase == "completed") and (.jobs | type == "array")
    and all(.jobs[]; ((.status // "") | ascii_downcase) == "completed")' >/dev/null 2>&1
}

gh_run_view_jobs_valid() {
  jq -e 'type == "object" and (.jobs | type == "array")' >/dev/null 2>&1
}

gh_run_view_jobs_complete() {
  jq -e 'type == "object" and (.jobs | type == "array")
    and all(.jobs[]; ((.status // "") | ascii_downcase) == "completed")' >/dev/null 2>&1
}

gh_run_view_conclusion_valid() {
  jq -e 'type == "object" and (.conclusion | type == "string")' >/dev/null 2>&1
}

gh_run_view_cached_for_repo() {
  local repo="$1" run_id="$2" attempt="$3" completed="${4:-false}" fields="${5:-headSha,attempt,status,conclusion,jobs}"
  local ttl=15 predicate=gh_run_view_valid key="workflow-run:$repo:$run_id:$attempt"
  case "$fields" in
    jobs)
      key+=:jobs
      predicate=gh_run_view_jobs_valid
      if [[ "$completed" == true && "$attempt" != latest ]]; then ttl=forever; predicate=gh_run_view_jobs_complete; fi
      ;;
    conclusion)
      key+=:conclusion
      predicate=gh_run_view_conclusion_valid
      if [[ "$completed" == true && "$attempt" != latest ]]; then ttl=forever; fi
      ;;
    headSha,attempt,status,conclusion,jobs)
      if [[ "$completed" == true && "$attempt" != latest ]]; then ttl=forever; predicate=gh_run_view_complete; fi
      ;;
    *) return 64 ;;
  esac
  GH_KEY_CACHE_REPO="$repo" gh_key_cache_get "$key" "$ttl" "$predicate" gh_run_view_fetch_for_repo "$repo" "$run_id" "$attempt" "$fields"
}

gh_dashboard_run_status_fetch_for_repo() {
  if [[ -n "$1" ]]; then
    gh run view "$2" --repo "$1" --json status
  else
    gh run view "$2" --json status
  fi
}

gh_dashboard_run_status_valid() {
  jq -e 'type == "object" and (.status | type == "string" and length > 0)' >/dev/null 2>&1
}

gh_dashboard_run_status_cached_for_repo() {
  local repo="$1" run_id="$2" updated_at="$3" cache_repo
  [[ "$run_id" =~ ^[1-9][0-9]*$ && -n "$updated_at" ]] || return 64
  cache_repo="$repo"
  [[ -n "$cache_repo" ]] || cache_repo="$(gh_key_cache_repo)" || return 1
  GH_KEY_CACHE_REPO="$cache_repo" gh_key_cache_get "dashboard-run-status:$cache_repo:$run_id:$updated_at" 300 gh_dashboard_run_status_valid gh_dashboard_run_status_fetch_for_repo "$repo" "$run_id"
}

gh_commit_check_runs_persisted() {
  local sha="$1" repo="${2:-}"
  if [[ -n "$repo" ]]; then
    GH_KEY_CACHE_REPO="$repo" gh_key_cache_get "check-runs:$repo:$sha" 600 gh_commit_check_runs_complete gh_commit_check_runs_pending_cache_fetch "$sha" "$repo" "$repo"
    return $?
  fi
  repo="$(gh_key_cache_repo)" || { gh_commit_check_runs_fetch "$sha"; return $?; }
  GH_KEY_CACHE_REPO="$repo" gh_key_cache_get "check-runs:$repo:$sha" 600 gh_commit_check_runs_complete gh_commit_check_runs_pending_cache_fetch "$sha" "$repo"
}

gh_commit_check_runs_invalidate() {
  local sha="$1" repo
  [[ "$sha" =~ ^[0-9a-f]{40,64}$ ]] || return 0
  repo="$(gh_key_cache_repo)" || return 0
  gh_key_cache_invalidate "check-runs:$repo:$sha"
  gh_key_cache_invalidate "check-runs-pending:$repo:$sha"
  [[ -z "${GH_TICK_CACHE_DIR:-}" ]] || rm -f -- "$GH_TICK_CACHE_DIR/check-runs-$sha.json"
  if declare -p TICK_PR_CHECK_RUNS >/dev/null 2>&1; then unset "TICK_PR_CHECK_RUNS[$sha]"; fi
  if declare -p CI_MAIN_RED_CHECKS_CACHE >/dev/null 2>&1; then unset "CI_MAIN_RED_CHECKS_CACHE[$sha]"; fi
}

gh_key_cache_invalidate() {
  local cache="$1" file lock_file generation lock_fd
  file="$(gh_key_cache_file "$cache")" || return 0
  mkdir -p -- "${file%/*}" 2>/dev/null || return 0
  lock_file="$file.lock"
  gh_key_cache_lock_acquire "$lock_file" || return 0
  lock_fd="$GH_KEY_CACHE_LOCK_FD"
  generation="$(gh_key_cache_generation_token "$file.generation")" || generation=""
  [[ -z "$generation" ]] || printf '%s\n' "$generation" >"$file.generation" || :
  rm -f -- "$file"
  gh_key_cache_lock_release "$lock_fd"
}

gh_issue_blocked_by_invalidate() {
  local repo="$1" issue="$2"
  gh_key_cache_invalidate "blocked-by:$repo:$issue"
  if declare -p OPEN_BLOCKER_SNAPSHOT_STATE >/dev/null 2>&1; then
    unset 'OPEN_BLOCKER_SNAPSHOT_STATE[$issue]' 'OPEN_BLOCKER_SNAPSHOT_IDS[$issue]'
  fi
  if declare -F supervisor_hold_invalidate_open_blocker >/dev/null 2>&1; then
    supervisor_hold_invalidate_open_blocker "$issue"
  fi
}

gh_key_cache_epoch() {
  if [[ "${NOW_EPOCH:-}" =~ ^[0-9]+$ ]]; then printf '%s\n' "$NOW_EPOCH"; else date +%s; fi
}

gh_key_cache_lock_is_current() {
  [[ -e "$1" && "$1" -ef "/dev/fd/$2" ]]
}

gh_key_cache_lock_acquire() {
  local lock_file="$1" lock_fd
  while :; do
    exec {lock_fd}>>"$lock_file" || return 1
    flock -x "$lock_fd" || { exec {lock_fd}>&-; return 1; }
    if gh_key_cache_lock_is_current "$lock_file" "$lock_fd"; then
      GH_KEY_CACHE_LOCK_FD="$lock_fd"
      return 0
    fi
    flock -u "$lock_fd" || :
    exec {lock_fd}>&-
  done
}

gh_key_cache_lock_try_acquire() {
  local lock_file="$1" lock_fd
  while :; do
    exec {lock_fd}>>"$lock_file" || return 1
    if ! flock -n -x "$lock_fd"; then exec {lock_fd}>&-; return 1; fi
    if gh_key_cache_lock_is_current "$lock_file" "$lock_fd"; then
      GH_KEY_CACHE_LOCK_FD="$lock_fd"
      return 0
    fi
    flock -u "$lock_fd" || :
    exec {lock_fd}>&-
  done
}

gh_key_cache_lock_release() {
  local lock_fd="$1"
  flock -u "$lock_fd" || :
  exec {lock_fd}>&-
}

gh_key_cache_entry_read_header() {
  local header
  header="$(head -n1 "$1" 2>/dev/null)" || return 1
  [[ "$header" =~ ^([0-9]+)([[:space:]]+(forever|[0-9]+))?$ ]] || return 1
  GH_KEY_CACHE_FETCHED="${BASH_REMATCH[1]}"
  GH_KEY_CACHE_TTL="${BASH_REMATCH[3]:-}"
}

gh_key_cache_entry_write() {
  local file="$1" fetched="$2" ttl="$3" data="$4" tmp
  tmp="$(mktemp "$file.XXXXXX" 2>/dev/null)" || return 1
  if { printf '%s %s\n' "$fetched" "$ttl" && printf '%s' "$data"; } >"$tmp" && mv -f -- "$tmp" "$file"; then return 0; fi
  rm -f -- "$tmp"
  return 1
}

gh_key_cache_generation_token() {
  local temporary suffix
  temporary="$(mktemp "$1.XXXXXX" 2>/dev/null)" || return 1
  suffix="${temporary##*.}"
  rm -f -- "$temporary" || return 1
  printf '%s:%s\n' "$$" "$suffix"
}

gh_key_cache_generation_value() {
  local generation_file="$1" mode="${2:-check}" generation
  generation="$(cat "$generation_file" 2>/dev/null || true)"
  if [[ ! "$generation" =~ ^[[:alnum:]_.:-]+$ ]]; then
    generation="$(gh_key_cache_generation_token "$generation_file")" || return 1
    if [[ "$mode" == create ]]; then printf '%s\n' "$generation" >"$generation_file" || return 1; fi
  fi
  printf '%s\n' "$generation"
}

gh_key_cache_entry_expired() {
  local file="$1" now="$2" forever_max_age="$3" legacy_max_age=600 fetched ttl age
  gh_key_cache_entry_read_header "$file" || return 0
  fetched="$GH_KEY_CACHE_FETCHED"
  ttl="$GH_KEY_CACHE_TTL"
  [[ "$now" =~ ^[0-9]+$ && "$fetched" =~ ^[0-9]+$ && "$now" -ge "$fetched" ]] || return 1
  age=$((now - fetched))
  if [[ "$ttl" =~ ^[0-9]+$ ]]; then (( age >= ttl )); elif [[ "$ttl" == forever ]]; then (( age >= forever_max_age )); else (( age >= legacy_max_age )); fi
}

gh_key_cache_prune() {
  local root="$1" now="$2" file forever_max_age=2592000 lock_fd
  [[ -d "$root" ]] || return 0
  while IFS= read -r -d '' file; do
    if gh_key_cache_entry_expired "$file" "$now" "$forever_max_age" && gh_key_cache_lock_try_acquire "$file.lock"; then
      lock_fd="$GH_KEY_CACHE_LOCK_FD"
      if [[ -f "$file" ]] && gh_key_cache_entry_expired "$file" "$now" "$forever_max_age"; then
        if rm -f -- "$file" "$file.generation"; then rm -f -- "$file.lock"; fi
      fi
      gh_key_cache_lock_release "$lock_fd"
    fi
  done < <(find "$root" -maxdepth 1 -type f -name '*.json' -print0 2>/dev/null)
}

gh_key_cache_maybe_prune() {
  local root="$1" now="$2" last prune_fd
  mkdir -p -- "$root" 2>/dev/null || return 0
  last="$(cat "$root/.prune.at" 2>/dev/null || true)"
  if [[ "$last" =~ ^[0-9]+$ ]] && (( now >= last && now - last < 86400 )); then return 0; fi
  exec {prune_fd}>>"$root/.prune.lock" || return 0
  if ! flock -n -x "$prune_fd"; then exec {prune_fd}>&-; return 0; fi
  last="$(cat "$root/.prune.at" 2>/dev/null || true)"
  if [[ "$last" =~ ^[0-9]+$ ]] && (( now >= last && now - last < 86400 )); then
    flock -u "$prune_fd" || :
    exec {prune_fd}>&-
    return 0
  fi
  gh_key_cache_prune "$root" "$now" || :
  printf '%s\n' "$now" >"$root/.prune.at.tmp.$$" && mv -f -- "$root/.prune.at.tmp.$$" "$root/.prune.at" || rm -f -- "$root/.prune.at.tmp.$$"
  flock -u "$prune_fd" || :
  exec {prune_fd}>&-
}

gh_key_cache_get() {
  local key="$1" ttl="$2" predicate="$3" fetch="$4" file lock_file generation_file lock_fd now fetched generation current_generation data cached_data cached=0 rc=0 header_ttl
  shift 4
  [[ "$ttl" == forever || "$ttl" =~ ^[0-9]+$ ]] || return 64
  file="$(gh_key_cache_file "$key")" || { "$fetch" "$@"; return $?; }
  now="$(gh_key_cache_epoch)"
  gh_key_cache_maybe_prune "${file%/*}" "$now" || :
  mkdir -p -- "${file%/*}" 2>/dev/null || { "$fetch" "$@"; return $?; }
  lock_file="$file.lock"
  generation_file="$file.generation"
  gh_key_cache_lock_acquire "$lock_file" || { "$fetch" "$@"; return $?; }
  lock_fd="$GH_KEY_CACHE_LOCK_FD"
  now="$(gh_key_cache_epoch)"
  if [[ -s "$file" ]]; then
    if ! gh_key_cache_entry_read_header "$file"; then GH_KEY_CACHE_FETCHED="" GH_KEY_CACHE_TTL=""; fi
    fetched="$GH_KEY_CACHE_FETCHED"
    header_ttl="$GH_KEY_CACHE_TTL"
    if [[ "$fetched" =~ ^[0-9]+$ ]] && [[ "$ttl" == forever || ( "$now" =~ ^[0-9]+$ && "$now" -ge "$fetched" && $((now - fetched)) -lt "$ttl" ) ]]; then
      data="$(tail -n +2 "$file")"
      if printf '%s' "$data" | "$predicate"; then
        if [[ -z "$header_ttl" ]]; then gh_key_cache_entry_write "$file" "$fetched" "$ttl" "$data" || :; fi
        gh_key_cache_lock_release "$lock_fd"
        printf '%s' "$data"
        return 0
      fi
    fi
  fi
  generation="$(gh_key_cache_generation_value "$generation_file" create)" || generation=""
  gh_key_cache_lock_release "$lock_fd"
  data="$("$fetch" "$@")" || rc=$?
  (( rc == 0 )) || return "$rc"
  if printf '%s' "$data" | "$predicate"; then
    gh_key_cache_lock_acquire "$lock_file" || { printf '%s' "$data"; return 0; }
    lock_fd="$GH_KEY_CACHE_LOCK_FD"
    current_generation="$(gh_key_cache_generation_value "$generation_file")" || current_generation=""
    if [[ "$current_generation" == "$generation" && -s "$file" ]]; then
      gh_key_cache_entry_read_header "$file" || GH_KEY_CACHE_FETCHED=""
      fetched="$GH_KEY_CACHE_FETCHED"
      now="$(gh_key_cache_epoch)"
      if [[ "$fetched" =~ ^[0-9]+$ ]] && [[ "$ttl" == forever || ( "$now" =~ ^[0-9]+$ && "$now" -ge "$fetched" && $((now - fetched)) -lt "$ttl" ) ]]; then
        cached_data="$(tail -n +2 "$file")"
        if printf '%s' "$cached_data" | "$predicate"; then data="$cached_data"; cached=1; fi
      fi
    fi
    if [[ -n "$generation" && "$current_generation" == "$generation" ]] && (( cached == 0 )); then
      gh_key_cache_entry_write "$file" "$(gh_key_cache_epoch)" "$ttl" "$data" || :
    fi
    gh_key_cache_lock_release "$lock_fd"
  fi
  printf '%s' "$data"
}
