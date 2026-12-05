feature_map_maintenance_target() { # VectA repo root -> project verification skill, or empty
  local root="${1:-${ROOT:-}}" config_file skill_dir skill
  config_file="$(sched_config_file night.json 2>/dev/null || true)"
  [[ -n "$config_file" && -f "$config_file" ]] || return 1
  skill_dir="$(jq -r '.feature_map.skill_dir // ""' "$config_file" 2>/dev/null)" || return 1
  [[ -n "$skill_dir" ]] || return 1
  skill="$root/$skill_dir/SKILL.md"
  [[ -f "$skill" && -f "$root/$skill_dir/features/README.md" \
    && -f "$root/.zenoforge/state/feature-map.json" ]] || return 1
  printf '%s\n' "$skill"
}

feature_map_drift_report() {
  local LC_ALL=C
  local root="${1:-${ROOT:-}}" map="${1:-${ROOT:-}}/.zenoforge/state/feature-map.json"
  local target features_dir readme item previous="" selector_outliers
  local missing_json extra_json duplicate_json selector_json
  local -a indexed=() feature_files=() missing=() extra=() duplicate=()
  local -A indexed_set=()
  [[ -f "$map" && -r "$map" ]] || return 1
  target="$(feature_map_maintenance_target "$root")" || return 1
  features_dir="${target%/SKILL.md}/features"
  readme="$features_dir/README.md"
  [[ -d "$features_dir" && -r "$readme" ]] || return 1
  while IFS= read -r item; do
    [[ -n "$item" ]] && indexed+=("$item")
  done < <(grep -oE '\]\((\./)?[A-Za-z0-9._-]+\.md\)' "$readme" 2>/dev/null \
    | sed -E 's/^\]\(\.\///; s/^\]\(//; s/\)$//' | LC_ALL=C sort)
  while IFS= read -r item; do
    [[ -n "$item" ]] && feature_files+=("$item")
  done < <(
    for item in "$features_dir"/*.md; do
      [[ -f "$item" && "${item##*/}" != README.md ]] || continue
      printf '%s\n' "${item##*/}"
    done | LC_ALL=C sort
  )
  for item in "${indexed[@]}"; do
    indexed_set["$item"]=1
    if [[ "$item" == "$previous" ]]; then
      duplicate+=("features/$item")
      continue
    fi
    previous="$item"
    [[ -f "$features_dir/$item" ]] || missing+=("features/$item")
  done
  for item in "${feature_files[@]}"; do
    [[ -n "${indexed_set[$item]:-}" ]] || extra+=("features/$item")
  done
  selector_outliers="$(feature_map_selector_drift "$root")" || return 1
  selector_json="$(printf '%s\n' "$selector_outliers" \
    | jq -Rsc 'split("\n") | map(select(length > 0))')" || return 1
  missing_json="$(printf '%s\n' "${missing[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')" || return 1
  extra_json="$(printf '%s\n' "${extra[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')" || return 1
  duplicate_json="$(printf '%s\n' "${duplicate[@]}" | jq -Rsc 'split("\n") | map(select(length > 0)) | unique')" || return 1
  jq -cn --argjson missing "$missing_json" --argjson extra "$extra_json" \
    --argjson duplicate "$duplicate_json" --argjson selector_outlier "$selector_json" \
    '{missing: $missing, extra: $extra, duplicate: $duplicate, selector_outlier: $selector_outlier}'
}

feature_map_selector_drift() { # VectA repo root -> selector outliers among features sharing a route
  local LC_ALL=C map="${1:-${ROOT:-}}/.zenoforge/state/feature-map.json"
  [[ -f "$map" ]] || return 0
  jq -r '
    if (.features | type) != "object" then error("invalid feature map")
    else
      [ .features | to_entries[]
        | {feature: .key, path: (.value.path // ""), selector: (.value.selector // "<missing>")} ]
      | sort_by([.path, .feature])
      | group_by(.path)
      | map(
          . as $group
          | ($group | group_by(.selector)
             | map({selector: .[0].selector, count: length})
             | sort_by([-.count, .selector]) | .[0].selector) as $expected
          | $group[]
          | select(.selector != $expected)
          | "feature-map selector drift path=\(.path) feature=\(.feature) selector=\(.selector) expected=\($expected)"
        )[]
    end
  ' "$map" 2>/dev/null
}

feature_map_maintenance_worker_active() {
  local dir="${WORKER_SCRATCH_ROOT:-${HOME:-/tmp}/.zenoforge/scratch}/luna/feature-map-maintain" pid
  [[ -f "$dir/rc" ]] && return 1
  pid="$(cat "$dir/wrapper.pid" 2>/dev/null || true)"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null
}

feature_map_maintenance_rotate_log() {
  local log="$1" max_bytes="${ZF_FEATURE_MAP_MAINTAIN_LOG_MAX_BYTES:-1048576}" size
  [[ -f "$log" ]] || return 0
  [[ "$max_bytes" =~ ^[1-9][0-9]*$ ]] || max_bytes=1048576
  size="$(wc -c < "$log" 2>/dev/null)" || return 1
  size="${size//[[:space:]]/}"
  [[ "$size" =~ ^[0-9]+$ ]] || return 1
  (( 10#$size > 10#$max_bytes )) || return 0
  mv -f -- "$log" "$log.1"
}

feature_map_maintenance_schedule() {
  local root="${ROOT:-}" runtime="${A:-}" engine_root="${ENGINE_ROOT:-}" target skill_dir prompt worker
  local lock_fd now interval=604800 last drift prompt_run prompt_template
  [[ -n "$root" && -d "$runtime" && "${1:-full}" == full ]] || return 0
  [[ -z "${PAUSE_FILE:-}" || ! -e "$PAUSE_FILE" ]] || return 0
  target="$(feature_map_maintenance_target "$root")" || return 0
  skill_dir="${target#"$root"}"
  skill_dir="${skill_dir#/}"
  skill_dir="${skill_dir%/SKILL.md}"
  if [[ -z "$engine_root" ]]; then
    engine_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
  fi
  prompt="$engine_root/engine/mac-autopilot/feature-map-maintain.prompt.md"
  worker="$engine_root/engine/bin/worker"
  [[ -r "$prompt" && -x "$worker" ]] || { say 'feature-map-maintain skipped: engine prompt or worker unavailable'; return 0; }
  now="${NOW_EPOCH:-$(date +%s)}"
  [[ "$now" =~ ^[0-9]+$ ]] || now="$(date +%s)"
  last="$(cat "$runtime/.feature-map-maintain.last" 2>/dev/null || true)"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  (( now - last >= interval )) || return 0
  feature_map_maintenance_worker_active && return 0
  exec {lock_fd}>"$runtime/.feature-map-maintain.lock" || return 0
  flock -n "$lock_fd" || { exec {lock_fd}>&-; return 0; }
  last="$(cat "$runtime/.feature-map-maintain.last" 2>/dev/null || true)"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  if (( now - last < interval )) || feature_map_maintenance_worker_active; then
    flock -u "$lock_fd" || :
    exec {lock_fd}>&-
    return 0
  fi
  drift="$(feature_map_drift_report "$root")" || drift='feature-map selector scan failed: unreadable or invalid map'
  if [[ "$drift" == '{"missing":[],"extra":[],"duplicate":[],"selector_outlier":[]}' ]]; then
    say 'feature-map selector check: clean'
  else
    say "feature-map drift report: $drift"
  fi
  prompt_run="$runtime/feature-map-maintain.prompt.md"
  prompt_template="$(cat -- "$prompt")" || {
    say 'feature-map-maintain skipped: could not read the run prompt'
    flock -u "$lock_fd" || :
    exec {lock_fd}>&-
    return 0
  }
  {
    printf '%s\n' "${prompt_template//\{\{FEATURE_MAP_SKILL_DIR\}\}/$skill_dir}"
    printf '\n## Selector preflight output\n'
    printf 'feature-map drift report: %s\n' "$drift"
  } > "$prompt_run" || {
    say 'feature-map-maintain skipped: could not write the run prompt'
    flock -u "$lock_fd" || :
    exec {lock_fd}>&-
    return 0
  }
  if ! feature_map_maintenance_rotate_log "$runtime/feature-map-maintain.log"; then
    say 'feature-map-maintain skipped: could not rotate completed worker log'
    flock -u "$lock_fd" || :
    exec {lock_fd}>&-
    return 0
  fi
  printf '%s\n' "$now" > "$runtime/.feature-map-maintain.last.tmp" \
    && mv -f -- "$runtime/.feature-map-maintain.last.tmp" "$runtime/.feature-map-maintain.last" || {
      rm -f -- "$runtime/.feature-map-maintain.last.tmp"
      say 'feature-map-maintain skipped: could not record schedule time'
      flock -u "$lock_fd" || :
      exec {lock_fd}>&-
      return 0
    }
  setsid timeout -k 30 3600 env WORKER_STALL_MINUTES=60 \
    bash "$worker" feature-map-maintain "$root" "$prompt_run" >> "$runtime/feature-map-maintain.log" 2>&1 < /dev/null &
  say "feature-map-maintain scheduled interval=${interval}s target=${target#"$root"/} pid=$!"
  flock -u "$lock_fd" || :
  exec {lock_fd}>&-
}
