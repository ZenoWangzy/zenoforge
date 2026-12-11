luna_worker_tmpdir_create() {
  local scratch_root="${1:-}" key="${2:-}" pid="${3:-}" out="${4:-}" safe_key
  [[ "$scratch_root" == /* && "$scratch_root" != / && "$pid" =~ ^[1-9][0-9]*$ ]] || return 64
  safe_key="${key//[^A-Za-z0-9_-]/-}"
  [[ -n "$safe_key" ]] || return 64
  LUNA_WORKER_TMP_ROOT="${scratch_root%/}/tmp"
  mkdir -p -- "$LUNA_WORKER_TMP_ROOT" || return
  luna_worker_tmpdir_sweep "$LUNA_WORKER_TMP_ROOT" || return
  LUNA_WORKER_TMPDIR="$(mktemp -d "$LUNA_WORKER_TMP_ROOT/luna-$safe_key-$pid.XXXXXX")" || return
  printf '%s\n' "$key" > "$LUNA_WORKER_TMPDIR/key" || { rm -rf -- "$LUNA_WORKER_TMPDIR"; return 1; }
  export TMPDIR="$LUNA_WORKER_TMPDIR"
  if [[ -n "$out" ]]; then
    ZF_WORKER_KEEP_SCOPE_FILE="$LUNA_WORKER_TMPDIR/keep-scope"
    export ZF_WORKER_KEEP_SCOPE_FILE
  fi
}

luna_worker_tmpdir_sweep() {
  local tmp_root="${1:-}" scratch_root dir name pid scope safe_key key worker_dir candidate worker_stop
  [[ "$tmp_root" == /* && "$tmp_root" != / ]] || return 64
  scratch_root="${tmp_root%/tmp}"
  worker_stop="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/worker-stop"
  for dir in "$tmp_root"/luna-*; do
    [[ -d "$dir" ]] || continue
    name="${dir##*/}"
    [[ "$name" =~ ^luna-([A-Za-z0-9_-]+)-([1-9][0-9]*)\.[A-Za-z0-9]+$ ]] || continue
    safe_key="${BASH_REMATCH[1]}"
    pid="${BASH_REMATCH[2]}"
    kill -0 "$pid" 2>/dev/null && continue
    if [[ -e "$dir/scope" ]]; then
      if [[ ! -r "$dir/scope" ]] || ! IFS= read -r scope < "$dir/scope" || [[ -z "$scope" ]]; then
        printf 'luna: skipped stale worker TMPDIR with unreadable scope: %s\n' "$dir" >&2
        continue
      fi
      if [[ "$scope" =~ ^luna-([A-Za-z0-9_-]+)-[0-9]+\.scope$ ]]; then
        [[ "${BASH_REMATCH[1]}" == "$safe_key" ]] || { printf 'luna: skipped stale worker TMPDIR with mismatched scope: %s\n' "$dir" >&2; continue; }
      elif [[ ! "$scope" =~ ^zf-remote-[A-Za-z0-9_-]+-[0-9a-f]{8}\.scope$ ]]; then
        printf 'luna: skipped stale worker TMPDIR with invalid scope: %s\n' "$dir" >&2
        continue
      fi
      if systemctl --user is-active --quiet "$scope" >/dev/null 2>&1; then
        [[ -e "$dir/keep-scope" ]] && continue
        key=""
        if [[ -r "$dir/key" ]]; then IFS= read -r key < "$dir/key" || key=""; fi
        if [[ -z "$key" ]]; then
          for worker_dir in "$scratch_root/luna/"*; do
            [[ -d "$worker_dir" ]] || continue
            candidate="${worker_dir##*/}"
            [[ "${candidate//[^A-Za-z0-9_-]/-}" == "$safe_key" ]] || continue
            [[ -z "$key" ]] || { key=""; break; }
            key="$candidate"
          done
        fi
        if [[ -z "$key" || "$key" == */* || "$key" == . || "$key" == .. || "$key" == -* || ! -d "$scratch_root/luna/$key" ]]; then
          printf 'luna: skipped stale worker TMPDIR because its active scope key is unknown: %s\n' "$dir" >&2
          continue
        fi
        if ! WORKER_SCRATCH_ROOT="$scratch_root" ZF_STOP_BY=luna ZF_STOP_REASON='stale worker TMPDIR has an active scope' ZF_WORKER_STOP_QUIET=0 \
          "$worker_stop" "$key" "$scope" "$pid" >/dev/null 2>&1; then
          printf 'luna: kept stale worker TMPDIR because its scope could not be stopped: %s (%s)\n' "$dir" "$scope" >&2
          continue
        fi
        if systemctl --user is-active --quiet "$scope" >/dev/null 2>&1; then
          printf 'luna: kept stale worker TMPDIR because its scope is still active: %s (%s)\n' "$dir" "$scope" >&2
          continue
        fi
      fi
    fi
    if ! rm -rf -- "$dir"; then
      printf 'luna: skipped stale worker TMPDIR that could not be removed: %s\n' "$dir" >&2
    fi
  done
  return 0
}

luna_worker_install_signal_traps() {
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap 'exit 129' HUP
}

luna_worker_tmpdir_remove() {
  [[ -n "${LUNA_WORKER_TMPDIR:-}" && -n "${LUNA_WORKER_TMP_ROOT:-}" ]] || return 0
  [[ ! -e "$LUNA_WORKER_TMPDIR/keep-scope" ]] || return 0
  case "$LUNA_WORKER_TMPDIR" in
    "$LUNA_WORKER_TMP_ROOT"/luna-*) rm -rf -- "$LUNA_WORKER_TMPDIR" ;;
    *) return 64 ;;
  esac
}

luna_worker_scope_process_count() {
  local cgroup_dir="${1:-}" procs_file
  procs_file="$cgroup_dir/cgroup.procs"
  [[ -r "$procs_file" ]] || { printf '0\n'; return 0; }
  awk 'NF { count++ } END { print count + 0 }' "$procs_file"
}

luna_worker_scope_memory_bytes() {
  local cgroup_dir="${1:-}" bytes=0
  if [[ -r "$cgroup_dir/memory.current" ]]; then
    read -r bytes < "$cgroup_dir/memory.current" || bytes=0
  fi
  [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
  printf '%s\n' "$bytes"
}

luna_worker_scope_end_cleanup() {
  local key="$1" unit="$2" out="$3" engine_dir="$4" run_pid="$5" run_rc="$6"
  local keep_file="${ZF_WORKER_KEEP_SCOPE_FILE:-$out/keep-scope}"
  local run_log="$out/worker-end.log"
  local grace="${ZF_WORKER_SCOPE_END_GRACE_SECONDS:-120}" control_group="" cgroup_dir=""
  local process_count=0 process_count_after=0 processes_stopped=0 elapsed=0 memory_before=0 memory_after=0 memory_freed=0 stop_rc=0 scope_kept=0
  [[ "$grace" =~ ^[0-9]{1,6}$ ]] || grace=120
  grace=$((10#$grace))
  [[ "$run_rc" =~ ^[0-9]+$ ]] || run_rc=1
  control_group="$(systemctl --user show -p ControlGroup --value "$unit" 2>/dev/null || true)"
  if [[ "$control_group" == /* && "$control_group" != / && "$control_group" != *"/../"* && "$control_group" != */.. ]]; then
    cgroup_dir="${ZF_CGROUP_ROOT:-/sys/fs/cgroup}$control_group"
    process_count="$(luna_worker_scope_process_count "$cgroup_dir")"
  fi
  if [[ -e "$keep_file" ]]; then
    scope_kept=1
  elif [[ -z "$cgroup_dir" ]]; then
    printf 'WORKER-END key=%s rc=%s processes_stopped=%s memory_freed_bytes=%s stop_rc=%s scope_kept=%s run_pid=%s\n' \
      "$key" "$run_rc" "$processes_stopped" "$memory_freed" "$stop_rc" "$scope_kept" "$run_pid" >> "$run_log" || :
    return 1
  elif [[ -n "$cgroup_dir" ]]; then
    while (( elapsed < grace && process_count > 0 )); do
      sleep 1 || :
      elapsed=$((elapsed + 1))
      process_count="$(luna_worker_scope_process_count "$cgroup_dir")"
    done
    if (( process_count > 0 )); then
      memory_before="$(luna_worker_scope_memory_bytes "$cgroup_dir")"
      ZF_STOP_BY=luna ZF_STOP_REASON='worker ended with scoped processes' ZF_WORKER_STOP_QUIET=0 \
        "$engine_dir/bin/worker-stop" "$key" "$unit" "$run_pid" >/dev/null 2>&1 || stop_rc=$?
      memory_after="$(luna_worker_scope_memory_bytes "$cgroup_dir")"
      process_count_after="$(luna_worker_scope_process_count "$cgroup_dir")"
      if (( process_count_after < process_count )); then
        processes_stopped=$((process_count - process_count_after))
      fi
      if (( memory_before > memory_after )); then
        memory_freed=$((memory_before - memory_after))
      fi
    fi
  fi
  printf 'WORKER-END key=%s rc=%s processes_stopped=%s memory_freed_bytes=%s stop_rc=%s scope_kept=%s run_pid=%s\n' \
    "$key" "$run_rc" "$processes_stopped" "$memory_freed" "$stop_rc" "$scope_kept" "$run_pid" >> "$run_log" || :
  (( stop_rc == 0 ))
}
