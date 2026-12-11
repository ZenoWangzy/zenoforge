merge_pr_pin_update_branch() {
  merge_pr_refuse "$1" "$3; pin-dry-update-branch:$2" || :
  return 73
}

merge_pr_pin_dry_tools_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

merge_pr_pin_dry_ok() (
  local pr="$1" head_sha="$2" raw paths path root ref fetched output home live_engine_link live_artifact pr_repo main_sha current_main ls_remote_status
  local -a files=()
  pr_repo="$(gh_key_cache_repo)" && raw="$(gh_pr_files_cached "$pr_repo" "$pr" "$head_sha")" \
    && paths="$(jq -rs 'add // [] | [.[] | (.filename, .previous_filename // empty)] | unique | join("\n")' <<<"$raw")" || {
      merge_pr_refuse "$pr" 'could not read PR files for the engine artifact preflight'
      return 1
    }
  root="$(merge_pr_root)" || { merge_pr_refuse "$pr" 'cannot find the engine repository for artifact preflight'; return 1; }
  land_script_dir="$root/engine"
  if [[ ! -r "$land_script_dir/land-direct-main-policy.sh" ]] || ! source "$land_script_dir/land-direct-main-policy.sh"; then
    merge_pr_refuse "$pr" 'engine artifact admission policy is missing'
    return 1
  fi
  while IFS= read -r path; do
    land_engine_pin_sensitive_path "$path" && files+=("$path")
  done <<<"$paths"
  ((${#files[@]})) || return 0
  ref="refs/zf-pin-dry/$pr-$BASHPID-$RANDOM"
  trap 'git -C "$root" update-ref -d "$ref" >/dev/null 2>&1 || :' EXIT
  if ! git -C "$root" fetch -q --no-tags origin +refs/heads/main:refs/remotes/origin/main "+refs/pull/$pr/head:$ref"; then
    merge_pr_refuse "$pr" 'could not fetch engine main and the PR head for artifact preflight'
    return 1
  fi
  fetched="$(git -C "$root" rev-parse --verify "$ref^{commit}")" || return 1
  if [[ "$fetched" != "$head_sha" ]]; then
    merge_pr_refuse "$pr" 'PR head changed before the engine artifact preflight' 'retry with the current PR head'
    return 1
  fi
  main_sha="$(git -C "$root" rev-parse --verify 'origin/main^{commit}')" || return 1
  if ! git -C "$root" merge-base --is-ancestor "$main_sha" "$head_sha"; then
    merge_pr_pin_update_branch "$pr" "$head_sha" 'PR head is behind current engine main; its artifact preflight must include current main' || return $?
  fi
  home="${AGENT_HOME:-${ZF_HOME:-$HOME/.vecta-agent}}"
  live_engine_link="${ZF_ENGINE_LIVE:-$home/engine-live}"
  if ! live_artifact="$(land_engine_live_artifact "$live_engine_link")"; then
    merge_pr_refuse "$pr" "selected sha=$head_sha: live engine artifact is unavailable"
    return 1
  fi
  if ! output="$(bash "$merge_pr_pin_dry_tools_dir/zf-pin-dry.sh" "$root" "$head_sha" "$live_artifact" 2>&1)"; then
    merge_pr_refuse "$pr" "$output"
    return 1
  fi
  if current_main="$(git -C "$root" ls-remote --exit-code origin refs/heads/main)"; then
    if [[ "${current_main%%$'\t'*}" != "$main_sha" ]]; then
      merge_pr_pin_update_branch "$pr" "$head_sha" 'engine main changed during the artifact preflight' || return $?
    fi
  else
    ls_remote_status=$?
    merge_pr_refuse "$pr" "could not verify engine main during the artifact preflight (git ls-remote exited $ls_remote_status)"
    return 1
  fi
  printf '%s\n' "$output" >&2
)
