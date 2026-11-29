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

release_station_candidate() {
  local repo_dir="$1" deployed="$2" commits sha status
  [[ "$deployed" =~ ^[0-9a-f]{40}$ ]] || return 2
  git -C "$repo_dir" merge-base --is-ancestor "$deployed" refs/remotes/origin/main || return 2
  commits="$(git -C "$repo_dir" rev-list --first-parent "$deployed..refs/remotes/origin/main")" || return 2
  while IFS= read -r sha; do
    [[ -n "$sha" ]] || continue
    if ci_main_postsubmit_green_for_sha "$sha"; then
      printf '%s\n' "$sha"
      return 0
    else
      status=$?
      [[ "$status" == 1 ]] || return 2
    fi
  done <<< "$commits"
}

release_station_write_record() {
  local record="$1" sha="$2" started="$3" run_id="$4" tmp="$1.$BASHPID"
  jq -n --arg sha "$sha" --arg started "$started" --arg run_id "$run_id" \
    '{sha:$sha,started_at:$started,run_id:$run_id}' > "$tmp" && mv -f "$tmp" "$record"
}

release_station_step() {
  local runs record="$AGENT_HOME/release-station-dispatch.json" previous_sha="" started="" run_id=""
  local run candidate deployed dispatch_output active_units
  release_batch_hold_active && return 0
  active_units="$(stage_unit_count release)" || return 1
  [[ "$active_units" =~ ^[0-9]+$ ]] || return 1
  (( active_units == 0 )) || return 0
  runs="$(gh run list -R "$RELEASE_STATION_INFRA_REPO" --workflow "$RELEASE_STATION_WORKFLOW" \
    --limit 100 --json status,databaseId,createdAt)" || return 1
  jq -e 'type == "array" and all(.[]; (.status | type == "string"))' <<< "$runs" >/dev/null || return 1
  jq -e 'any(.[]; .status != "completed")' <<< "$runs" >/dev/null && return 0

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
