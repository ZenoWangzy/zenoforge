release_station_configure() {
  local config="$ZF_CONFIG_ROOT/release.json" settings
  [[ -f "$config" ]] || return 1
  jq -e 'type == "object" and ((.release // {}) | type == "object")' "$config" >/dev/null || return 2
  jq -e '(.release // {}) | has("infraWorkflowRepository") or has("infraReleaseWorkflow") or has("deployHost")' "$config" >/dev/null || return 1
  settings="$(jq -er '
    .release | select(type == "object")
    | [.infraWorkflowRepository, (.infraReleaseWorkflow // ((.deployHost // "") + "-release.yml"))]
    | select(all(.[]; type == "string" and length > 0)) | @tsv' "$config")" || return 2
  IFS=$'\t' read -r RELEASE_STATION_INFRA_REPO RELEASE_STATION_WORKFLOW <<< "$settings"
  [[ "$RELEASE_STATION_INFRA_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ &&
     "$RELEASE_STATION_WORKFLOW" =~ ^[A-Za-z0-9_.-]+\.ya?ml$ &&
     "$RELEASE_STATION_WORKFLOW" != -release.yml ]] || return 2
}

release_station_priority_state_file() {
  if [[ -n "${HAND_PRIORITY_STATE:-}" ]]; then
    printf '%s\n' "$HAND_PRIORITY_STATE"
  elif declare -F hand_priority_state >/dev/null 2>&1; then
    hand_priority_state
  elif declare -F zf_factory_config_file >/dev/null 2>&1; then
    zf_factory_config_file state/hand-priority.json
  else
    return 1
  fi
}

release_station_teammate_run_from_json() {
  local runs="$1" target_repo="${REPO:-${ZF_REPO:-}}" priority_file authors active owner remote current_run="${GITHUB_RUN_ID:-}"
  local workflow_repo="${GITHUB_REPOSITORY:-}" release_repo="${RELEASE_STATION_INFRA_REPO:-}"
  [[ -n "$workflow_repo" && "${workflow_repo,,}" == "${release_repo,,}" ]] || current_run=""
  if [[ -z "$target_repo" && -n "${ZF_REPO_DIR:-}" ]]; then
    remote="$(git -C "$ZF_REPO_DIR" remote get-url origin 2>/dev/null)" || return 2
    target_repo="$(sed -E 's#^(git@[^:]+:|[a-z+]+://([^/@]+@)?[^/]+/)##; s#\.git$##' <<< "$remote")"
  fi
  [[ "$target_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 2
  owner="${target_repo%%/*}"
  priority_file="$(release_station_priority_state_file)" || return 2
  [[ -r "$priority_file" ]] || return 2
  authors="$(jq -ce 'if type == "object" and (.teammate_pr_authors | type == "array" and all(.[]; type == "string" and length > 0)) then .teammate_pr_authors else error("invalid teammate authors") end' "$priority_file")" || return 2
  jq -e 'type == "array" and all(.[]; (.status | type == "string") and (.databaseId | type == "number" and . > 0)
    and (((.status | IN("queued", "in_progress", "waiting", "requested", "pending")) | not)
      or ((.actor.login | type == "string") and (.actor.login | length > 0))))' <<< "$runs" >/dev/null || return 2
  active="$(jq -r --arg owner "$owner" --arg current "$current_run" --argjson authors "$authors" '
    [ .[] | select(.status | IN("queued", "in_progress", "waiting", "requested", "pending"))
      | select($current == "" or (.databaseId | tostring) != $current)
      | (.actor.login | ascii_downcase) as $actor
      | select($actor == ($owner | ascii_downcase) or any($authors[]; ascii_downcase == $actor))
      | {id:(.databaseId | tostring), status, createdAt:(.createdAt // "")} ]
    | sort_by([.createdAt, (.id | tonumber)]) | .[0] // empty
    | "\(.id)\t\(.status)"' <<< "$runs")" || return 2
  [[ -n "$active" ]] || return 1
  printf '%s\n' "$active"
}

release_station_workflow_runs() {
  gh api --jq '[.workflow_runs[] | {status, databaseId:.id, createdAt:.created_at, actor:{login:(.triggering_actor.login // .actor.login)}}]' \
    "repos/$RELEASE_STATION_INFRA_REPO/actions/workflows/$RELEASE_STATION_WORKFLOW/runs?per_page=100"
}

release_station_active_workflow_runs() {
  local status pages current='[]' page_runs
  for status in queued in_progress waiting requested pending; do
    pages="$(gh api --paginate --slurp "repos/$RELEASE_STATION_INFRA_REPO/actions/workflows/$RELEASE_STATION_WORKFLOW/runs?status=$status&per_page=100")" || return 2
    page_runs="$(jq -ce 'if type == "array" and all(.[]; type == "object" and (.workflow_runs | type == "array")) then
      [.[] | .workflow_runs[] | {status, databaseId:.id, createdAt:.created_at, actor:{login:(.triggering_actor.login // .actor.login)}}]
      else error("invalid workflow run pages") end' <<< "$pages")" || return 2
    current="$(jq -cn --argjson current "$current" --argjson page_runs "$page_runs" '$current + $page_runs')" || return 2
  done
  printf '%s\n' "$current"
}

release_station_active_teammate_run() {
  local runs
  runs="$(release_station_active_workflow_runs)" || return 2
  release_station_teammate_run_from_json "$runs"
}

release_station_teammate_gate() {
  local source="${1:-release-station}" teammate_run run_id run_status status
  if release_station_configure; then
    if teammate_run="$(release_station_active_teammate_run)"; then
      IFS=$'\t' read -r run_id run_status <<< "$teammate_run"
      printf '%s: skip run=%s teammate release status=%s\n' "$source" "$run_id" "$run_status" >&2
      return 75
    else
      status=$?
      [[ "$status" == 1 ]] && return 0
      printf '%s: could not read release workflow runs; refusing production release\n' "$source" >&2
      return 2
    fi
  else
    status=$?
    [[ "$status" == 1 ]] && return 0
    printf '%s: release workflow configuration is invalid; refusing production release\n' "$source" >&2
    return 2
  fi
}

release_station_verdict_cache_file() {
  [[ -n "${AGENT_HOME:-}" ]] || return 1
  printf '%s/release-station-postsubmit-cache.json\n' "$AGENT_HOME"
}

release_station_verdict_cache_load() {
  local file="$1" cache
  if [[ -r "$file" ]]; then
    cache="$(jq -c 'if type == "object" then with_entries(select((.key | test("^[0-9a-f]{40}$")) and (.value == "green" or .value == "red"))) else {} end' "$file" 2>/dev/null)" || cache='{}'
  else
    cache='{}'
  fi
  [[ -n "$cache" ]] || cache='{}'
  printf '%s\n' "$cache"
}

release_station_verdict_cache_write() {
  local file="$1" cache="$2" tmp
  [[ -n "$file" ]] || return 0
  mkdir -p -- "${file%/*}" || return 1
  tmp="$file.$BASHPID"
  printf '%s\n' "$cache" > "$tmp" || return 1
  mv -f -- "$tmp" "$file"
}

release_station_verdict_cache_add() {
  local cache="$1" sha="$2" verdict="$3"
  jq -c --arg sha "$sha" --arg verdict "$verdict" '. + {($sha):$verdict}' <<< "$cache"
}

release_station_postsubmit_verdict() {
  local sha="$1" history latest run_id jobs run_status run_conclusion job_status job_conclusion status
  local history_file jobs_file
  if declare -F ci_main_postsubmit_run_history_for_sha >/dev/null 2>&1 \
    && declare -F ci_main_postsubmit_job_for_run >/dev/null 2>&1; then
    history_file="$(mktemp "${TMPDIR:-/tmp}/zenoforge-release-station.XXXXXX")" || return 2
    if ci_main_postsubmit_run_history_for_sha "$sha" >"$history_file"; then
      history="$(<"$history_file")"
      rm -f -- "$history_file"
    else
      status=$?
      rm -f -- "$history_file"
      [[ "$status" == 1 ]] && return 3
      return 2
    fi
    latest="$(jq -c --arg sha "$sha" '
      (if type == "array" then . else .workflow_runs // [] end)
      | if type != "array" then error("invalid Postsubmit history") else . end
      | [.[] | select(.head_branch == "main" and .head_sha == $sha
        and (.event == "push" or .event == "workflow_dispatch")
        and .path == ".github/workflows/ci.yml")]
      | sort_by([.created_at // "", .id // 0, .run_attempt // 0])
      | last // empty' <<< "$history")" || return 2
    [[ -n "$latest" && "$latest" != null ]] || return 3
    run_status="$(jq -r '.status // empty' <<< "$latest")" || return 2
    [[ "$run_status" == completed ]] || return 3
    run_conclusion="$(jq -r '.conclusion // empty' <<< "$latest")" || return 2
    [[ -n "$run_conclusion" ]] || return 3
    if [[ "$run_conclusion" != success ]]; then
      printf '%s\n' red
      return 0
    fi
    run_id="$(jq -er '.id | select(type == "number" and . > 0)' <<< "$latest")" || return 2
    jobs_file="$(mktemp "${TMPDIR:-/tmp}/zenoforge-release-station.XXXXXX")" || return 2
    if ci_main_postsubmit_job_for_run "$run_id" >"$jobs_file"; then
      jobs="$(<"$jobs_file")"
      rm -f -- "$jobs_file"
    else
      status=$?
      rm -f -- "$jobs_file"
      [[ "$status" == 1 ]] && return 3
      return 2
    fi
    job_status="$(jq -r '.status // empty' <<< "$jobs")" || return 2
    [[ "$job_status" == completed ]] || return 3
    job_conclusion="$(jq -r '.conclusion // empty' <<< "$jobs")" || return 2
    [[ -n "$job_conclusion" ]] || return 3
    if [[ "$job_conclusion" == success ]]; then
      printf '%s\n' green
    else
      printf '%s\n' red
    fi
    return 0
  fi
  if ci_main_postsubmit_green_for_sha "$sha"; then
    printf '%s\n' green
    return 0
  else
    status=$?
    case "$status" in
      1) printf '%s\n' red; return 0 ;;
      3) return 3 ;;
      *) return 2 ;;
    esac
  fi
}

release_station_verdict_worker_count() {
  local workers="${ZF_RELEASE_STATION_VERDICT_WORKERS:-1}"
  if [[ "$workers" =~ ^0*([1-9][0-9]*)$ ]]; then
    workers="${BASH_REMATCH[1]}"
    if [[ "${#workers}" -gt 1 ]] || (( workers > 4 )); then workers=4; fi
  else
    workers=1
  fi
  printf '%s\n' "$workers"
}

release_station_candidate() {
  local repo_dir="$1" deployed="$2" commits sha status cache_file='' cache_json='{}' pruned_cache
  local workers index i verdict verdict_file
  local -A cached_verdicts=()
  local -a commit_list=() batch_shas=() batch_files=() batch_pids=() batch_statuses=() batch_verdicts=()
  [[ "$deployed" =~ ^[0-9a-f]{40}$ ]] || return 2
  git -C "$repo_dir" merge-base --is-ancestor "$deployed" refs/remotes/origin/main || return 2
  commits="$(git -C "$repo_dir" rev-list --first-parent "$deployed..refs/remotes/origin/main")" || return 2
  workers="$(release_station_verdict_worker_count)" || return 2
  if [[ -n "$commits" ]]; then mapfile -t commit_list <<< "$commits"; fi
  if cache_file="$(release_station_verdict_cache_file 2>/dev/null)"; then
    cache_json="$(release_station_verdict_cache_load "$cache_file")" || return 2
  fi
  pruned_cache='{}'
  while IFS=$'\t' read -r sha verdict; do
    [[ "$sha" =~ ^[0-9a-f]{40}$ && ( "$verdict" == green || "$verdict" == red ) ]] || continue
    grep -Fqx -- "$sha" <<< "$commits" || continue
    cached_verdicts["$sha"]="$verdict"
    pruned_cache="$(release_station_verdict_cache_add "$pruned_cache" "$sha" "$verdict")" || return 2
  done < <(jq -r 'to_entries[] | [.key,.value] | @tsv' <<< "$cache_json")
  cache_json="$pruned_cache"
  release_station_verdict_cache_write "$cache_file" "$cache_json" || return 2
  index=0
  while (( index < ${#commit_list[@]} )); do
    batch_shas=()
    batch_files=()
    batch_pids=()
    batch_statuses=()
    batch_verdicts=()
    while (( index < ${#commit_list[@]} && ${#batch_shas[@]} < workers )); do
      sha="${commit_list[$index]}"
      if [[ -n "${cached_verdicts[$sha]+present}" ]]; then
        if [[ "${cached_verdicts[$sha]}" == green ]]; then
          if ((${#batch_shas[@]} == 0)); then
            printf '%s\n' "$sha"
            return 0
          fi
          break
        fi
        index=$((index + 1))
        continue
      fi
      batch_shas+=("$sha")
      index=$((index + 1))
    done
    ((${#batch_shas[@]} > 0)) || continue
    for sha in "${batch_shas[@]}"; do
      verdict_file="$(mktemp "${TMPDIR:-/tmp}/zenoforge-release-station.XXXXXX")" || {
        for verdict_file in "${batch_files[@]}"; do rm -- "$verdict_file" 2>/dev/null || :; done
        return 2
      }
      batch_files+=("$verdict_file")
    done
    for i in "${!batch_shas[@]}"; do
      release_station_postsubmit_verdict "${batch_shas[$i]}" >"${batch_files[$i]}" &
      batch_pids+=("$!")
    done
    for i in "${!batch_pids[@]}"; do
      if wait "${batch_pids[$i]}"; then
        batch_statuses+=(0)
      else
        status=$?
        batch_statuses+=("$status")
      fi
      batch_verdicts+=("$(<"${batch_files[$i]}")")
      rm -- "${batch_files[$i]}" 2>/dev/null || :
    done
    for i in "${!batch_shas[@]}"; do
      [[ "${batch_statuses[$i]}" == 0 ]] || continue
      verdict="${batch_verdicts[$i]}"
      case "$verdict" in
        green|red) ;;
        *) batch_statuses[$i]=2; continue ;;
      esac
      sha="${batch_shas[$i]}"
      cache_json="$(release_station_verdict_cache_add "$cache_json" "$sha" "$verdict")" || return 2
      cached_verdicts["$sha"]="$verdict"
    done
    release_station_verdict_cache_write "$cache_file" "$cache_json" || return 2
    for i in "${!batch_shas[@]}"; do
      [[ "${batch_statuses[$i]}" == 0 ]] || return 2
      verdict="${batch_verdicts[$i]}"
      if [[ "$verdict" == green ]]; then
        printf '%s\n' "${batch_shas[$i]}"
        return 0
      fi
    done
  done
}

release_station_write_record() {
  local record="$1" sha="$2" started="$3" run_id="$4" tmp="$1.$BASHPID"
  jq -n --arg sha "$sha" --arg started "$started" --arg run_id "$run_id" \
    '{sha:$sha,started_at:$started,run_id:$run_id}' > "$tmp" && mv -f "$tmp" "$record"
}

release_station_step() {
  local runs record="$AGENT_HOME/release-station-dispatch.json" previous_sha="" started="" run_id=""
  local run candidate deployed dispatch_output active_units teammate_run teammate_run_id teammate_run_status status
  release_batch_hold_active && return 0
  active_units="$(stage_unit_count release)" || return 1
  [[ "$active_units" =~ ^[0-9]+$ ]] || return 1
  (( active_units == 0 )) || return 0
  runs="$(release_station_workflow_runs)" || return 1
  if release_station_teammate_gate; then :; else
    status=$?
    [[ "$status" == 75 ]] && return 0
    return 1
  fi

  if [[ -e "$record" ]]; then
    jq -e 'type == "object" and (.sha | type == "string" and test("^[0-9a-f]{40}$"))
      and (.started_at | type == "string" and length > 0) and (.run_id | type == "string")' "$record" >/dev/null || return 1
    previous_sha="$(jq -r '.sha' "$record")"
    started="$(jq -r '.started_at' "$record")"
    run_id="$(jq -r '.run_id' "$record")"
    if [[ -z "$run_id" ]]; then
      run_id="$(jq -r --arg started "$started" '[.[] | select(.createdAt >= $started and (.databaseId | type == "number"))] | sort_by(.createdAt) | .[0].databaseId // empty' <<< "$runs")"
      if [[ -z "$run_id" ]]; then
        printf 'release-station: dispatch for %s is not yet visible\n' "$previous_sha" >&2
        return 1
      fi
      release_station_write_record "$record" "$previous_sha" "$started" "$run_id" || return 1
    fi
    [[ "$run_id" =~ ^[0-9]+$ ]] || return 1
    run="$(gh run view "$run_id" -R "$RELEASE_STATION_INFRA_REPO" --json status,conclusion)" || return 1
    jq -e '.status == "completed"' <<< "$run" >/dev/null || return 0
  fi

  deployed="$(latest_production_deployment_sha)" || return 1
  candidate="$(release_station_candidate "$REPO_DIR" "$deployed")" || return 1
  [[ -n "$candidate" && "$candidate" != "$previous_sha" ]] || return 0
  deploy_is_blocked "$candidate" && return 0
  if [[ "${DRY_RUN:-0}" == 1 ]]; then
    printf 'release-station: would dispatch %s\n' "$candidate"
    return 0
  fi
  mkdir -p "$AGENT_HOME" || return 1
  started="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
  stage_dispatch_allowed release || return 0
  if ! release_station_write_record "$record" "$candidate" "$started" ""; then
    if declare -F quarantine_stage_canary_forget_stage >/dev/null; then quarantine_stage_canary_forget_stage release; fi
    return 1
  fi
  if dispatch_output="$(guarded_write gh workflow run "$RELEASE_STATION_WORKFLOW" -R "$RELEASE_STATION_INFRA_REPO" \
      --ref main -f "source_sha=$candidate" -f mode=release)"; then
    run_id="${dispatch_output##*/}"
    if [[ "$run_id" =~ ^[0-9]+$ ]]; then
      release_station_write_record "$record" "$candidate" "$started" "$run_id" || return 1
    fi
    if declare -F quarantine_mark_stage_dispatch_canaries >/dev/null; then quarantine_mark_stage_dispatch_canaries release || echo 'release-station: canary mark failed after dispatch' >&2; fi
    printf 'release-station: dispatched %s\n' "$candidate"
  else
    printf 'release-station: dispatch outcome unknown for %s; waiting for the workflow run\n' "$candidate" >&2
    return 1
  fi
}
