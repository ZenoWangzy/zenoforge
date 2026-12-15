merge_pr_pin_update_branch() {
  merge_pr_refuse "$1" "$3; pin-dry-update-branch:$2" || :
  return 73
}

merge_pr_pin_dry_tools_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

merge_pr_override_target() { printf '%s\n' "${ZF_OVERRIDE_TARGET:-${AGENT_HOME:-${ZF_HOME:-$HOME/.vecta-agent}}/checkout}"; }

merge_pr_override_conflict() {
  local pr="$1" root="$2" head_sha="$3" main_sha="$4" output reason target pin_status
  target="$(merge_pr_override_target)"
  if [[ ! -d "$target" ]]; then
    merge_pr_refuse "$pr" "host alert: override target checkout $target is missing" 'restore the checkout (or set ZF_OVERRIDE_TARGET); every engine PR is blocked until then, so do not retry this PR'
    return 1
  fi
  if output="$(ZF_LOCAL_CLONE="$root" ZF_OVERRIDE_CHANGE_BASE="$main_sha" \
      ZF_OVERRIDE_CHANGE_CONTEXT="PR #$pr" \
      bash "$merge_pr_pin_dry_tools_dir/pin-vecta.sh" "$head_sha" "$(merge_pr_override_target)" --override-check 2>&1)"; then
    pin_status=0
  else
    pin_status=$?
  fi
  grep '^pin-vecta: alert: stale override base ' <<<"$output" >&2 || true
  if ((pin_status == 0)); then return 0; fi
  reason="$(grep -m1 '^pin-vecta: refusing pin: override ' <<<"$output" || true)"
  if grep -Eq '^pin-vecta: build.json (is absent|has no build hook)' <<<"$output"; then
    merge_pr_refuse "$pr" "host alert: override target checkout $target has no usable build.json: $(tail -n 1 <<<"$output")" 'repair the checkout; every engine PR is blocked until then, so do not retry this PR'
  elif [[ -n "$reason" ]]; then
    merge_pr_refuse "$pr" "$reason" 'update the target copy, re-base its overrides.tsv row, or stop registering the copy as an override'
  else
    merge_pr_refuse "$pr" "could not run the override check: $(tail -n 1 <<<"$output")" 'retry; if it repeats, check the target checkout and pin-vecta'
  fi
  return 1
}

merge_pr_base_dropped_refusal() {
  local base_sha="$1" root="$2" live_base="$3" live_artifact="$4" work="$5" cache out reason base_dir
  cache="${TMPDIR:-/tmp}/zf-pin-dry-base-$base_sha"
  if [[ ! -f "$cache" ]]; then
    base_dir="$(mktemp -d "$work.base.XXXXXXXX")" || return 1
    git -C "$root" archive --format=tar "$base_sha" engine | tar -x -C "$base_dir" || { rm -rf -- "$base_dir"; return 1; }
    if out="$(python3 -I "$live_artifact/engine/publish-preflight/dropped-file-refs-check.py" "$live_base" "$base_dir" 2>&1)"; then
      reason=''
    else
      reason="$(grep -m1 '^dropped-file-refs-check: ' <<<"$out" || tail -n 1 <<<"$out")"
      reason="${reason:-dropped-file-refs-check: check failed without a diagnostic}"
    fi
    rm -rf -- "$base_dir"
    printf '%s\n' "$reason" > "$cache.tmp.$BASHPID" && mv -f "$cache.tmp.$BASHPID" "$cache" || return 1
  fi
  cat "$cache"
}

merge_pr_dropped_gate() {
  local pr="$1" live_artifact="$2" live_base="$3" tree="$4" root="$5" main_sha="$6" work="$7" dropped_output dropped_reason base_reason
  if dropped_output="$(python3 -I "$live_artifact/engine/publish-preflight/dropped-file-refs-check.py" "$live_base" "$tree" 2>&1)"; then
    printf '%s\n' "$dropped_output" >&2
    return 0
  fi
  dropped_reason="$(grep -m1 '^dropped-file-refs-check: ' <<<"$dropped_output" || tail -n 1 <<<"$dropped_output")"
  [[ -n "$dropped_reason" ]] || dropped_reason='dropped-file-refs-check: check failed without a diagnostic'
  if ! base_reason="$(merge_pr_base_dropped_refusal "$main_sha" "$root" "$live_base" "$live_artifact" "$work")"; then
    merge_pr_refuse "$pr" 'cannot run the dropped-file check on engine main for the gate baseline' 'retry; if it repeats, check the engine repository has origin/main'
    return 1
  fi
  if [[ -n "$base_reason" && "$base_reason" == "$dropped_reason" ]]; then
    printf 'alert: gate baseline fails on main: %s\n' "$base_reason" >&2
    merge_pr_refuse "$pr" "cannot judge this PR: the gate baseline fails on main too ($base_reason); PR refusal was: $dropped_reason" 'the gate baseline is broken on main, not in this PR: fix the gate or the host, then retry'
    return 1
  fi
  merge_pr_refuse "$pr" "$dropped_reason" 'restore the dropped engine file or remove the remaining reference, then push and retry'
  return 1
}

merge_pr_pin_dry_ok() (
  local pr="$1" head_sha="$2" head_root root ref fetched output home live_engine_link live_artifact main_sha current_main ls_remote_status artifact_root candidate_artifact target_config_output target_config_reason live_sha live_base
  root="$(merge_pr_root)" || { merge_pr_refuse "$pr" 'cannot find the engine repository for artifact preflight'; return 1; }
  land_script_dir="$root/engine"
  if [[ ! -r "$land_script_dir/land-direct-main-policy.sh" ]] || ! source "$land_script_dir/land-direct-main-policy.sh"; then
    merge_pr_refuse "$pr" 'engine artifact admission policy is missing'
    return 1
  fi
  ref="refs/zf-pin-dry/$pr-$BASHPID-$RANDOM"
  artifact_root=''
  head_root=''
  live_base=''
  cleanup_merge_pr_pin_dry() {
    git -C "$root" update-ref -d "$ref" >/dev/null 2>&1 || :
    if [[ -n "$artifact_root" ]]; then
      chmod -R u+w -- "$artifact_root" >/dev/null 2>&1 || :
      rm -r -- "$artifact_root" >/dev/null 2>&1 || :
    fi
    [[ -z "$head_root" ]] || rm -rf -- "$head_root" >/dev/null 2>&1 || :
    [[ -z "$live_base" ]] || rm -rf -- "$live_base" >/dev/null 2>&1 || :
  }
  trap cleanup_merge_pr_pin_dry EXIT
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
  merge_pr_override_conflict "$pr" "$root" "$head_sha" "$main_sha" || return 1
  artifact_root="$(mktemp -d "${TMPDIR:-/tmp}/zf-merge-pin-dry.XXXXXXXX")" || {
    merge_pr_refuse "$pr" 'could not create an engine artifact workspace'
    return 1
  }
  head_root="$(mktemp -d "${TMPDIR:-/tmp}/zf-merge-pin-head.XXXXXXXX")" || head_root=''
  if [[ -z "$head_root" ]] || ! git -C "$root" archive --format=tar "$head_sha" engine | tar -x -C "$head_root"; then
    merge_pr_refuse "$pr" "could not read engine $head_sha from git for the target configuration check" 'retry; if it repeats, check the engine repository has the PR head'
    return 1
  fi
  if ! target_config_output="$(env -i PATH="$PATH" ZF_CONFIG_ROOT="$(merge_pr_override_target)/.zenoforge" node "$head_root/engine/ci-target-config.mjs" --check-required "$home/engine.env" "$live_artifact/engine/deploy.env" 2>&1)"; then
    target_config_reason="$(grep -m1 '^Missing target configuration:' <<<"$target_config_output" || tail -n 1 <<<"$target_config_output")"
    [[ -n "$target_config_reason" ]] || target_config_reason='required target configuration check returned no output'
    merge_pr_refuse "$pr" "pin-build: required target configuration preflight failed: $target_config_reason" 'add the missing value to the live target configuration, then push and retry'
    return 1
  fi
  live_sha="$(sed -n 's/^engine_sha=//p' "$live_artifact/BUILD-INFO" 2>/dev/null | head -n 1)"
  [[ -n "$live_sha" ]] || live_sha="$(sed -n 's/^zenoforge_sha=//p' "$live_artifact/BUILD-INFO" 2>/dev/null | head -n 1)"
  if [[ ! "$live_sha" =~ ^[0-9a-f]{40}$ ]]; then
    merge_pr_refuse "$pr" "selected sha=$head_sha: live engine artifact BUILD-INFO records no engine SHA" 'check the live engine artifact BUILD-INFO'
    return 1
  fi
  live_base="$(mktemp -d "$artifact_root.live.XXXXXXXX")" || live_base=''
  if [[ -z "$live_base" ]] || ! git -C "$root" archive --format=tar "$live_sha" engine | tar -x -C "$live_base"; then
    merge_pr_refuse "$pr" "could not read live engine $live_sha from git for the dropped-file check" 'retry; if it repeats, check the engine repository has the live commit'
    return 1
  fi
  merge_pr_dropped_gate "$pr" "$live_artifact" "$live_base" "$head_root" "$root" "$main_sha" "$artifact_root" || return 1
  if ! output="$(bash "$merge_pr_pin_dry_tools_dir/zf-pin-dry.sh" "$root" "$head_sha" "$live_artifact" --keep-artifact-in "$artifact_root" 2>&1)"; then
    local pin_refusal
    pin_refusal="$(grep -m1 '^zf-pin-dry: selected sha=.* refused:' <<<"$output" || tail -n 1 <<<"$output")"
    [[ -n "$pin_refusal" ]] || pin_refusal="zf-pin-dry: selected sha=$head_sha refused: artifact preflight returned no output"
    merge_pr_refuse "$pr" "$pin_refusal"
    return 1
  fi
  candidate_artifact="$artifact_root/$head_sha"
  if [[ ! -d "$candidate_artifact" ]]; then
    merge_pr_refuse "$pr" "zf-pin-dry: selected sha=$head_sha refused: candidate engine artifact was not retained for compatibility checks"
    return 1
  fi
  if ! target_config_output="$(env -i PATH="$PATH" ZF_CONFIG_ROOT="$(merge_pr_override_target)/.zenoforge" node "$candidate_artifact/engine/ci-target-config.mjs" --check-required "$home/engine.env" "$live_artifact/engine/deploy.env" 2>&1)"; then
    target_config_reason="$(grep -m1 '^Missing target configuration:' <<<"$target_config_output" || tail -n 1 <<<"$target_config_output")"
    [[ -n "$target_config_reason" ]] || target_config_reason='required target configuration check returned no output'
    merge_pr_refuse "$pr" "pin-build: required target configuration preflight failed: $target_config_reason" 'host side: the live target configuration on this host lacks a required key or cannot be read; fix it on the host, the worker must not change code'
    return 1
  fi
  merge_pr_dropped_gate "$pr" "$live_artifact" "$live_base" "$candidate_artifact" "$root" "$main_sha" "$artifact_root" || return 1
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
  printf '%s\n' "$target_config_output" >&2
)
