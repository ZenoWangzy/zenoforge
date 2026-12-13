refill_phase_cache_file() {
  local path="$1" metadata digest
  if [[ -f "$path" && -r "$path" && ! -L "$path" ]]; then
    metadata="$(stat -c '%i %s %y %z' -- "$path")" || return 1
    digest="$(refill_phase_cache_value "$path" "$metadata")" || return 1
    printf '%s\n' "$digest"
  elif [[ ! -e "$path" && ! -L "$path" ]]; then
    printf '%s\tmissing\n' "$path"
  else
    return 1
  fi
}

refill_phase_cache_value() {
  local digest
  digest="$(printf '%s\0%s' "$1" "$2" | sha256sum)" || return 1
  printf '%s\t%s\n' "$1" "${digest%% *}"
}

refill_phase_cache_directory() {
  local label="$1" path="$2" digest
  [[ -d "$path" && -x "$path" && ! -L "$path" ]] || return 1
  find -P "$path" -maxdepth 1 -type l -print -quit | grep -q . && return 1
  digest="$(
    set -o pipefail
    find -P "$path" -maxdepth 1 -type f -name '*.json' -printf '%f\0%i\0%s\0%T@\0%C@\0' \
      | sort -z \
      | sha256sum
  )" || return 1
  printf '%s\t%s\n' "$label" "${digest%% *}"
}

refill_phase_cache_matching_files() {
  local label="$1" path="$2" pattern="$3" digest
  [[ -d "$path" && -x "$path" && ! -L "$path" ]] || return 1
  find -P "$path" -maxdepth 1 -type l -name "$pattern" -print -quit | grep -q . && return 1
  digest="$(
    set -o pipefail
    find -P "$path" -maxdepth 1 -type f -name "$pattern" -printf '%f\0%i\0%s\0%T@\0%C@\0' \
      | sort -z \
      | sha256sum
  )" || return 1
  printf '%s\t%s\n' "$label" "${digest%% *}"
}

refill_phase_cache_reservations() {
  local path="$A/.aged-pr-reservations"
  if [[ -d "$path" ]]; then
    refill_phase_cache_matching_files aged-pr-reservations "$path" 'pr-*.json'
  elif [[ ! -e "$path" && ! -L "$path" ]]; then
    refill_phase_cache_value aged-pr-reservations missing
  else
    return 1
  fi
}

refill_phase_cache_intake_footprints() {
  local priority_file active row id workdir writes rows=''
  declare -F coord_remote_enabled >/dev/null 2>&1 || return 1
  coord_remote_enabled && return 1
  priority_file="$(hand_priority_state_file)" || return 1
  jqf -e '(.teammate_pr_authors // []) == []' "$priority_file" >/dev/null 2>&1 || return 1
  active="$(footprint_active_local_rows_read)" || return 1
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    id="$(jqf -r '.id | tostring' <<<"$row")" || return 1
    workdir="$(jqf -r '.live_workdir // empty' <<<"$row")" || return 1
    writes="$(live_writes_union "$workdir" '[]')" || return 1
    rows+="$(jqf -cn --arg id "$id" --argjson writes "$writes" '{id:$id,writes:$writes}')"$'\n'
  done < <(jqf -c '.[]' <<<"$active")
  printf '%s' "$rows" | jqf -sc 'sort_by(.id)'
}

refill_phase_cache_intake_ready() {
  local cache="$A/intake-candidates.json" created now row issue lane title labels encoded extra issue_state_path
  [[ -r "$cache" ]] || return 1
  jqf_optional_file "$cache" -e '(.schema == 4 or .schema == 5) and (.created_at | type) == "number" and (.rows | type) == "string"' >/dev/null 2>&1 || return 1
  created="$(jqf_optional_file "$cache" -r '.created_at')" || return 1
  now="$(date +%s)" || return 1
  [[ "$created" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ ]] || return 1
  (( now >= created && now - created <= 600 )) || return 1
  while IFS=$'\t' read -r issue lane title labels encoded extra; do
    [[ -n "$issue" ]] || continue
    [[ "$issue" =~ ^[1-9][0-9]*$ && -n "$encoded" && "$encoded" != - ]] || return 1
    row="$(printf '%s' "$encoded" | base64 -d 2>/dev/null)" || return 1
    jqf -e '((.subIssuesSummary.total // 0) == 0)
      and ((.blockedBy.nodes // []) | length == 0)
      and (((.body // "") | test("#[0-9]+")) | not)' <<<"$row" >/dev/null 2>&1 || return 1
    jqf -e --argjson labels "${labels:-[]}" 'index("ready-for-agent") != null' <<<"$labels" >/dev/null 2>&1 || return 1
    issue_state_path="$ZF_ISSUE_STATE_DIR/$issue.json"
    if [[ -f "$issue_state_path" ]] && jqf -e '(.state == "ready-for-agent") or ((.scheduler_handoff | type) == "object")' "$issue_state_path" >/dev/null 2>&1; then
      return 1
    fi
  done < <(jqf -r '.rows | split("\n")[] | select(length > 0)' "$cache")
  if jqf -e --slurpfile history <(units_history_index) '
    any(.units[] | select(.stage == "blocked-external" and (.blocked_on | type) == "number")
      | .blocked_on as $dep
      | (($history[0].units // []) | any(.issue == $dep) | not))' "$UNITS" >/dev/null 2>&1; then
    return 1
  fi
  return 0
}

refill_phase_cache_intake_census() {
  local census created now prs
  if [[ -n "${TICK_PRS:-}" ]]; then
    prs="$TICK_PRS"
    jqf -e 'type == "array"' <<<"$prs" >/dev/null 2>&1 || return 1
  else
    [[ -r "$A/.tick-prs-census.json" ]] || return 1
    census="$(cat "$A/.tick-prs-census.json")" || return 1
    [[ "$census" == *$'\n'* ]] || return 1
    created="${census%%$'\n'*}"
    [[ "$created" =~ ^[0-9]+$ ]] || return 1
    now="$(date +%s)" || return 1
    [[ "$now" =~ ^[0-9]+$ ]] && (( now >= created && now - created < 60 )) || return 1
    prs="${census#*$'\n'}"
    jqf -e 'type == "array" and all(.[]; has("author"))' <<<"$prs" >/dev/null 2>&1 || return 1
  fi
  printf '%s' "$prs"
}

refill_phase_cache_intake_inputs() {
  (
  set -o pipefail
  local cache="$A/intake-candidates.json" cache_skips retry_state skip_notes='' full_tick_fresh now last interval supply_due ready_count active fresh_seconds full_at
  local prs priority_file state_root alert_file supply_dir supply_active live footprints engine_root runner prompt schema worker engine_head root_head
  refill_phase_cache_intake_ready || return 1
  prs="$(refill_phase_cache_intake_census)" || return 1
  cache_skips="$(jqf -r --argjson now "$(date +%s)" --argjson ttl "${INTAKE_SKIP_CACHE_TTL:-3600}" '
    if .schema == 5 and (.skipped | type) == "object" then
      [.skipped | to_entries[] | select((.value.updated_at // "") != "" and (.value.at | tostring | test("^[0-9]+$"))
        and ($now >= (.value.at | tonumber)) and ($now - (.value.at | tonumber) < $ttl)) | .key] | sort | join(",")
    else "" end' "$cache")" || return 1
  now="$(date +%s)" || return 1
  if [[ -r "$A/intake-skip-noted.tsv" ]]; then
    skip_notes="$(awk -F '\t' -v now="$now" 'now - $2 < 21600 {print}' "$A/intake-skip-noted.tsv" | LC_ALL=C sort)" || return 1
  elif [[ -e "$A/intake-skip-noted.tsv" || -L "$A/intake-skip-noted.tsv" ]]; then
    return 1
  fi
  retry_state="$(jqf -cn --slurpfile cache "$cache" --slurpfile units "$UNITS" --argjson now "$now" '
    [$cache[0].rows | split("\n")[] | select(length > 0) | split("\t")[0]]
    | map(. as $n | {issue:$n,waiting:(($units[0].intake_parent_retry[$n].next_at // 0) > $now)})' )" || return 1
  fresh_seconds="$(jqf -r '.issue_intake.refill_full_tick_fresh_seconds // 600' <<<"$CFG")" || return 1
  [[ "$fresh_seconds" =~ ^[0-9]+$ ]] || fresh_seconds=600
  full_at="$(cat "$A/intake-full-tick-at" 2>/dev/null || true)"
  full_tick_fresh=false
  if [[ "$full_at" =~ ^[0-9]+$ ]] && (( now >= full_at && fresh_seconds > 0 && now - full_at <= fresh_seconds )); then full_tick_fresh=true; fi
  last="$(cat "$A/.supply-cut.last" 2>/dev/null || true)"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  interval="${ZF_SUPPLY_CUT_INTERVAL:-1800}"
  [[ "$interval" =~ ^[0-9]+$ ]] || interval=1800
  interval=$((10#$interval))
  supply_due=false
  ready_count="$(jqf -r 'if (.schema == 4 or .schema == 5) then [.rows | split("\n")[] | select(length > 0) | split("\t") | select(try (.[3] | fromjson | index("ready-for-agent") != null) catch false)] | length else 0 end' "$cache")" || return 1
  live="$(live_workers)" || return 1
  active=false
  if declare -F supply_cut_worker_active >/dev/null 2>&1 && supply_cut_worker_active; then active=true; fi
  engine_root="${ENGINE_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd -P)}"
  runner="$engine_root/engine/mac-autopilot/supply-cut-runner.sh"
  prompt="$engine_root/engine/mac-autopilot/supply-cut.prompt.md"
  schema="$engine_root/engine/mac-autopilot/supply-cut.schema.json"
  worker="$engine_root/engine/bin/worker"
  if (( ready_count == 0 && MAX > live )) && [[ "${ZF_SUPPLY_CUT:-1}" != 0 ]] \
    && [[ -z "${PAUSE_FILE:-}" || ! -e "$PAUSE_FILE" ]] && [[ "$active" != true ]] \
    && [[ -x "$runner" && -r "$prompt" && -r "$schema" && -x "$worker" ]] \
    && (( now >= last && now - last >= interval )); then
    supply_due=true
    return 1
  fi
  priority_file="$(hand_priority_state_file)" || return 1
  footprints="$(refill_phase_cache_intake_footprints)" || return 1
  state_root="${ZF_ISSUE_STATE_DIR:-}"
  [[ -n "$state_root" ]] || return 1
  alert_file="${AGENT_HOME:-}/logs/head-watch.alerts"
  supply_dir="${WORKER_SCRATCH_ROOT:-${HOME:-}/.zenoforge/scratch}/luna/supply-cut"
  supply_active="$(supply_cut_worker_active && printf true || printf false)"
  engine_head="$(git -C "$engine_root" rev-parse -q --verify HEAD 2>/dev/null)" || return 1
  root_head="$(git -C "$ROOT" rev-parse -q --verify HEAD 2>/dev/null)" || return 1
  {
    refill_phase_cache_file "$UNITS" || exit 1
    refill_phase_cache_file "$UNITS.view" || exit 1
    refill_phase_cache_file "$UNITS_ARCHIVE" || exit 1
    refill_phase_cache_matching_files unit-history-index "${UNITS_ARCHIVE%/*}" '.units-history-index.*.json' || exit 1
    refill_phase_cache_matching_files unit-history-doc "${UNITS_ARCHIVE%/*}" '.units-history-doc.*.json' || exit 1
    refill_phase_cache_file "$WORKERS" || exit 1
    refill_phase_cache_file "$cache" || exit 1
    refill_phase_cache_file "$A/intake-skip-ledger.jsonl" || exit 1
    refill_phase_cache_file "$A/intake-skip-noted.tsv" || exit 1
    refill_phase_cache_file "$A/intake-held-since" || exit 1
    refill_phase_cache_file "$A/intake-existing-cursor" || exit 1
    refill_phase_cache_file "$A/intake-full-tick-at" || exit 1
    refill_phase_cache_file "$A/.supply-cut.last" || exit 1
    refill_phase_cache_file "${PAUSE_FILE:-}" || exit 1
    refill_phase_cache_file "$supply_dir/rc" || exit 1
    refill_phase_cache_file "$supply_dir/wrapper.pid" || exit 1
    refill_phase_cache_file "$priority_file" || exit 1
    refill_phase_cache_reservations || exit 1
    refill_phase_cache_file "$alert_file" || exit 1
    refill_phase_cache_directory issue-state "$state_root" || exit 1
    refill_phase_cache_value config "$CFG" || exit 1
    refill_phase_cache_value runtime-root "$A" || exit 1
    refill_phase_cache_value issue-state-dir "$state_root" || exit 1
    refill_phase_cache_value agent-home "${AGENT_HOME:-}" || exit 1
    refill_phase_cache_value worker-scratch-root "${WORKER_SCRATCH_ROOT:-}" || exit 1
    refill_phase_cache_value repo "${REPO:-${ZF_REPO:-}}" || exit 1
    refill_phase_cache_value root "$ROOT" || exit 1
    refill_phase_cache_value live "$live" || exit 1
    refill_phase_cache_value prs "$prs" || exit 1
    refill_phase_cache_value handoff-prs "${HANDOFF_PR_CENSUS:-}" || exit 1
    refill_phase_cache_value handoff-partial "${HANDOFF_CENSUS_PARTIAL:-}" || exit 1
    refill_phase_cache_value handoff-wait-prs "${HANDOFF_WAIT_PRS:-}" || exit 1
    refill_phase_cache_value handoff-wait-branches "${HANDOFF_WAIT_BRANCHES:-}" || exit 1
    refill_phase_cache_value engine-root "${ENGINE_ROOT:-}" || exit 1
    refill_phase_cache_value engine-head "$engine_head" || exit 1
    refill_phase_cache_value main-head "${MAIN_HEAD:-}" || exit 1
    refill_phase_cache_value root-head "$root_head" || exit 1
    refill_phase_cache_value max "${MAX:-}" || exit 1
    refill_phase_cache_value implement-cap "${IMPLEMENT_CAP:-}" || exit 1
    refill_phase_cache_value current-hour "${STAMP:0:13}" || exit 1
    refill_phase_cache_value refill-limit "${AUTOPI_REFILL_LIMIT_SECONDS:-300}" || exit 1
    refill_phase_cache_value refill-stage-cost "$(refill_stage_cost register_new_issues)" || exit 1
    refill_phase_cache_value intake-budget "${ISSUE_INTAKE_BUDGET_SECONDS:-}" || exit 1
    refill_phase_cache_value remote-read-cap "${ISSUE_INTAKE_REMOTE_READ_CAP:-}" || exit 1
    refill_phase_cache_value skip-cache-valid "$cache_skips" || exit 1
    refill_phase_cache_value skip-note-active "$skip_notes" || exit 1
    refill_phase_cache_value parent-retry-waiting "$retry_state" || exit 1
    refill_phase_cache_value full-tick-fresh "$full_tick_fresh" || exit 1
    refill_phase_cache_value supply-due "$supply_due" || exit 1
    refill_phase_cache_value supply-active "$supply_active" || exit 1
    refill_phase_cache_value active-footprints "$footprints" || exit 1
  } | sha256sum | awk '{print $1}'
  )
}

refill_phase_cache_inputs() {
  case "$1" in
    dep_snapshot)
      (
        set -o pipefail
        {
          refill_phase_cache_file "$UNITS" || exit 1
          refill_phase_cache_file "$UNITS_ARCHIVE" || exit 1
          refill_phase_cache_matching_files unit-history-index "${UNITS_ARCHIVE%/*}" '.units-history-index.*.json' || exit 1
          refill_phase_cache_matching_files unit-history-doc "${UNITS_ARCHIVE%/*}" '.units-history-doc.*.json' || exit 1
          refill_phase_cache_file "$A/dep-check.cache.json" || exit 1
        } | sha256sum | awk '{print $1}'
      )
      ;;
    register_new_issues) refill_phase_cache_intake_inputs ;;
    *) return 64 ;;
  esac
}

refill_phase_dep_result_store() {
  local fingerprint="$1" file="$A/.refill-phase-dep_snapshot.result.json" delivered prs dep tmp
  delivered="$(printf '%s\n' "${!DEP_DELIVERED_CACHE[@]}" | jqf -Rn '[inputs | select(test("^[0-9]+$")) | tonumber] | unique')" || return 1
  prs="$(set -o pipefail; for dep in "${!DEP_DELIVERED_PR[@]}"; do printf '%s\t%s\n' "$dep" "${DEP_DELIVERED_PR[$dep]}"; done \
    | jqf -Rn '[inputs | split("\t") | select(length == 2 and (.[0] | test("^[0-9]+$"))) | {(.[0]): .[1]}] | add // {}')" || return 1
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  if jqf -cn --arg fingerprint "$fingerprint" --argjson delivered "$delivered" --argjson prs "$prs" \
    '{schema:1,fingerprint:$fingerprint,delivered:$delivered,prs:$prs}' > "$tmp" && mv -f -- "$tmp" "$file"; then return 0; fi
  rm -f -- "$tmp"
  return 1
}

refill_phase_dep_result_restore() {
  local fingerprint="$1" file="$A/.refill-phase-dep_snapshot.result.json" dep note
  jqf_optional_file "$file" -e --arg fingerprint "$fingerprint" '
    .schema == 1 and .fingerprint == $fingerprint
    and (.delivered | type == "array" and all(.[]; type == "number"))
    and (.prs | type == "object" and all(.[]; type == "string"))' >/dev/null 2>&1 || return 1
  DEP_DELIVERED_CACHE=() DEP_DELIVERED_PR=() TRACKER_KIDS=() DEP_NATIVE_KIDS=()
  while IFS= read -r dep; do [[ "$dep" =~ ^[0-9]+$ ]] && DEP_DELIVERED_CACHE["$dep"]=1; done \
    < <(jqf -r '.delivered[]' "$file")
  while IFS=$'\t' read -r dep note; do [[ "$dep" =~ ^[0-9]+$ ]] && DEP_DELIVERED_PR["$dep"]="$note"; done \
    < <(jqf -r '.prs | to_entries[] | [.key,.value] | @tsv' "$file")
}

refill_phase_skip() {
  case "$1" in
    dep_snapshot) : ;;
    register_new_issues)
      local TICK_STEP_LOCK_RESULT=""
      tick_step_lock_run register_new_issues : || return $?
      [[ "$TICK_STEP_LOCK_RESULT" == acquired ]]
      ;;
    *) return 64 ;;
  esac
}

refill_phase_cache_store() {
  local phase_name="$1" fingerprint="$2" file="$A/.refill-phase-$1.fingerprint" tmp
  [[ "$phase_name" == dep_snapshot || "$phase_name" == register_new_issues ]] || return 64
  [[ "$fingerprint" =~ ^[0-9a-f]{64}$ ]] || return 64
  [[ "$phase_name" != dep_snapshot ]] || refill_phase_dep_result_store "$fingerprint" || return 1
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  if printf '%s\n' "$fingerprint" > "$tmp" && mv -f -- "$tmp" "$file"; then return 0; fi
  rm -f -- "$tmp"
  return 1
}

refill_phase_run() {
  local phase_name="$1" runner="$2" before="" after="" previous="" marker="$A/.refill-phase-$1.fingerprint"
  local gh_start=0 gh_run_start=0 gh_run_end=0 gh_end=0 gh_delta=0 rc=0 cpu_before="" CPU_DELTA elapsed detail prefix last skipped=false; shift 2
  [[ "$phase_name" == dep_snapshot || "$phase_name" == register_new_issues ]] || return 64
  local t0=$SECONDS
  gh_start="$(tick_gh_calls_count)"
  cpu_snapshot && cpu_before=$CPU_SAMPLE_MS || :
  before="$(refill_phase_cache_inputs "$phase_name" 2>/dev/null)" || before=""
  [[ "$before" =~ ^[0-9a-f]{64}$ ]] || before=""
  if [[ -n "$before" && -r "$marker" ]] && IFS= read -r previous < "$marker" && [[ "$previous" == "$before" ]] \
    && { [[ "$phase_name" != dep_snapshot ]] || refill_phase_dep_result_restore "$before"; }; then
    refill_phase_skip "$phase_name" && skipped=true || :
  fi
  if [[ "$skipped" != true ]]; then
    rc=0
    gh_run_start="$(tick_gh_calls_count)"
    REFILL_PHASE_STEP_RESULT=""
    REFILL_PHASE_OUTCOME=ran
    "$runner" "$phase_name" "$@" || rc=$?
    gh_run_end="$(tick_gh_calls_count)"
    if (( rc == 0 && gh_run_start == gh_run_end )) && [[ -n "$before" ]] \
      && { [[ "$phase_name" != register_new_issues ]] \
        || { [[ "${REFILL_PHASE_STEP_RESULT:-}" == acquired ]] && [[ "${REFILL_PHASE_OUTCOME:-ran}" == ran ]]; }; }; then
      after="$(refill_phase_cache_inputs "$phase_name" 2>/dev/null)" || after=""
      [[ "$after" == "$before" ]] && refill_phase_cache_store "$phase_name" "$before" || :
    fi
  fi
  gh_end="$(tick_gh_calls_count)"
  cpu_snapshot || :
  cpu_delta "$cpu_before" "$CPU_SAMPLE_MS"
  elapsed=$((SECONDS - t0))
  (( gh_end >= gh_start )) && gh_delta=$((gh_end - gh_start))
  detail="$phase_name:${elapsed}s/${gh_delta}gh/cpu=${CPU_DELTA}s"
  [[ "$skipped" != true ]] || detail+='/skipped=unchanged'
  last="${TICK_PHASE_DETAILS##*,}"
  if [[ "$last" == "$phase_name:"* ]]; then
    prefix="${TICK_PHASE_DETAILS%,*}"
    if [[ "$TICK_PHASE_DETAILS" == *,* ]]; then TICK_PHASE_DETAILS="$prefix,$detail"; else TICK_PHASE_DETAILS="$detail"; fi
  else
    TICK_PHASE_DETAILS+="${TICK_PHASE_DETAILS:+,}$detail"
  fi
  if [[ "$skipped" == true ]] && (( elapsed >= 5 )); then TICK_PHASES+=" $phase_name=${elapsed}s"; fi
  return "$rc"
}
