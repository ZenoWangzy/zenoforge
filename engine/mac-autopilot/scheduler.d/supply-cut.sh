supply_cut_worker_active() {
  local dir="${WORKER_SCRATCH_ROOT:-${HOME:-/tmp}/.zenoforge/scratch}/luna/supply-cut" pid
  [[ -f "$dir/rc" ]] && return 1
  pid="$(cat "$dir/wrapper.pid" 2>/dev/null || true)"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null
}

supply_cut_engine_paths() {
  local root_var="$1" runner_var="$2" prompt_var="$3" schema_var="$4" worker_var="$5"
  local resolved_root="${ENGINE_ROOT:-}" engine_dir
  if [[ -z "$resolved_root" ]]; then
    resolved_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd -P)" || return 1
  fi
  printf -v "$root_var" '%s' "$resolved_root"
  printf -v engine_dir '%s/engine' "$resolved_root"
  printf -v "$runner_var" '%s/mac-autopilot/supply-cut-runner.sh' "$engine_dir"
  printf -v "$prompt_var" '%s/mac-autopilot/supply-cut.prompt.md' "$engine_dir"
  printf -v "$schema_var" '%s/mac-autopilot/supply-cut.schema.json' "$engine_dir"
  printf -v "$worker_var" '%s/bin/worker' "$engine_dir"
}

supply_cut_schedule() {
  local live="${1:-}" max="${2:-}" root="${ROOT:-}" runtime="${A:-}" engine_root="${ENGINE_ROOT:-}"
  local interval="${ZF_SUPPLY_CUT_INTERVAL:-1800}" now last cache runner prompt schema worker lock_fd reason="" started_pid="" candidate_state
  [[ "$live" =~ ^[0-9]+$ && "$max" =~ ^[0-9]+$ ]] || return 0
  (( 10#$live < 10#$max )) || { say 'supply-cut: skipped (no free slot)'; return 0; }
  [[ "${ZF_SUPPLY_CUT:-1}" != 0 ]] || { say 'supply-cut: skipped (disabled)'; return 0; }
  [[ -z "${PAUSE_FILE:-}" || ! -e "$PAUSE_FILE" ]] || { say 'supply-cut: skipped (paused)'; return 0; }
  [[ -n "$root" && -d "$runtime" ]] || { say 'supply-cut: skipped (runtime unavailable)'; return 0; }
  if ! supply_cut_engine_paths engine_root runner prompt schema worker; then
    say 'supply-cut: skipped (engine runner or prompt unavailable)'
    return 0
  fi
  [[ -x "$runner" && -r "$prompt" && -r "$schema" && -x "$worker" ]] \
    || { say 'supply-cut: skipped (engine runner or prompt unavailable)'; return 0; }
  [[ "$interval" =~ ^[0-9]+$ ]] || interval=1800
  interval=$((10#$interval))
  now="${NOW_EPOCH:-$(date +%s)}"
  [[ "$now" =~ ^[0-9]+$ ]] || now="$(date +%s)"
  now=$((10#$now))
  cache="$runtime/intake-candidates.json"
  if ! candidate_state="$(jqf_optional_file "$cache" -r --argjson now "$now" '
    if (.schema == 4 or .schema == 5)
      and (.rows | type == "string")
      and (.created_at | type == "number")
      and .created_at <= $now
      and ($now - .created_at) <= 600
    then
      [(.rows | split("\n")[] | select(length > 0) | split("\t")
        | select(length >= 4)
        | select(try (.[3] | fromjson | index("ready-for-agent") != null) catch false))]
      | if length > 0 then "ready" else "empty" end
    else "unavailable" end
  ' 2>/dev/null)"; then
    say 'supply-cut: skipped (candidate list unavailable or stale)'
    return 0
  fi
  case "$candidate_state" in
    ready) say 'supply-cut: skipped (eligible ready issue present)'; return 0 ;;
    empty) ;;
    *) say 'supply-cut: skipped (candidate list unavailable or stale)'; return 0 ;;
  esac
  exec {lock_fd}>"$runtime/.supply-cut.lock" || return 0
  if ! flock -n "$lock_fd"; then
    reason='lock busy'
  elif supply_cut_worker_active; then
    reason='worker active'
  else
    last="$(cat "$runtime/.supply-cut.last" 2>/dev/null || true)"
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    last=$((10#$last))
    if (( now < last || now - last < interval )); then
      reason='interval'
    elif ! printf '%s\n' "$now" > "$runtime/.supply-cut.last.tmp.$BASHPID" \
      || ! mv -f -- "$runtime/.supply-cut.last.tmp.$BASHPID" "$runtime/.supply-cut.last"; then
      reason='could not record launch'
    else
      (
        { ! declare -F aged_pr_admission_child_close >/dev/null || aged_pr_admission_child_close; }
        exec setsid timeout -k 30 3600 env WORKER_BACKEND=luna WORKER_STALL_MINUTES=60 \
          bash "$runner" "$root" "$runtime" "$engine_root" \
          > >(tail -c 5242880 > "$runtime/supply-cut.log") 2>&1 < /dev/null
      ) &
      started_pid=$!
    fi
  fi
  flock -u "$lock_fd" || :
  exec {lock_fd}>&-
  if [[ -n "$reason" ]]; then
    say "supply-cut: skipped ($reason)"
  else
    say "supply-cut: started pid=$started_pid interval=${interval}s"
  fi
}
