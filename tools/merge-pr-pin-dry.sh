merge_pr_pin_update_branch() {
  merge_pr_refuse "$1" "$3; pin-dry-update-branch:$2" || :
  return 73
}

merge_pr_pin_dry_ok() (
  local pr="$1" head_sha="$2" raw paths path root ref fetched scope output tools_dir home target live repo main_sha current_main
  local -a files=()
  repo="$(gh_key_cache_repo)" && raw="$(gh_pr_files_cached "$repo" "$pr" "$head_sha")" \
    && paths="$(jq -rs 'add // [] | [.[] | (.filename, .previous_filename // empty)] | unique | join("\n")' <<<"$raw")" || {
      merge_pr_refuse "$pr" 'could not read PR files for the pin dry run'
      return 1
    }
  while IFS= read -r path; do
    case "$path" in engine/*|tools/pin-vecta.sh) files+=("$path") ;; esac
  done <<<"$paths"
  ((${#files[@]})) || return 0
  root="$(merge_pr_root)" || { merge_pr_refuse "$pr" 'cannot find the engine checkout for the pin dry run'; return 1; }
  ref="refs/zf-pin-dry/$pr-$BASHPID-$RANDOM"
  trap 'git -C "$root" update-ref -d "$ref" >/dev/null 2>&1 || :' EXIT
  if ! git -C "$root" fetch -q --no-tags origin +refs/heads/main:refs/remotes/origin/main "+refs/pull/$pr/head:$ref"; then
    merge_pr_refuse "$pr" 'could not fetch main and the PR head for the pin dry run'
    return 1
  fi
  fetched="$(git -C "$root" rev-parse --verify "$ref^{commit}")" || return 1
  if [[ "$fetched" != "$head_sha" ]]; then
    merge_pr_refuse "$pr" 'PR head changed before the pin dry run' 'retry with the current PR head'
    return 1
  fi
  tools_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
  if ! scope="$(python3 "$tools_dir/zf-pin-scope.py" "$root" "$head_sha" "${files[@]}")"; then
    merge_pr_refuse "$pr" 'could not determine whether the PR changes engine-owned resolved config'
    return 1
  fi
  case "$scope" in
    no) return 0 ;;
    yes) ;;
    *) merge_pr_refuse "$pr" 'pin dry run scope returned an invalid result'; return 1 ;;
  esac
  main_sha="$(git -C "$root" rev-parse --verify 'origin/main^{commit}')" || return 1
  if ! git -C "$root" merge-base --is-ancestor "$main_sha" "$head_sha"; then
    merge_pr_pin_update_branch "$pr" "$head_sha" 'PR head is behind current engine main; its next pin may include unchecked changes' || return $?
  fi
  home="${AGENT_HOME:-${ZF_HOME:-$HOME/.vecta-agent}}"
  target="$home/checkout"
  live="$home/engine-live"
  if ! output="$(bash "$tools_dir/zf-pin-dry.sh" "$root" "$head_sha" "$pr" "$target" "$live" 2>&1)"; then
    merge_pr_refuse "$pr" "$output"
    return 1
  fi
  if ! current_main="$(git -C "$root" ls-remote --exit-code origin refs/heads/main)" \
    || [[ "${current_main%%$'\t'*}" != "$main_sha" ]]; then
    merge_pr_pin_update_branch "$pr" "$head_sha" 'engine main changed during the pin dry run' || return $?
  fi
  printf '%s\n' "$output" >&2
)
