worker_scope_systemd_run_path() { type -P systemd-run 2>/dev/null; }

# The 2026-11-07 incident-guard write: an implement worker's node helper appended a lesson row to the
# deployment checkout's .zenoforge/state/incident-guards.json (unit issue-5573, 05:41:06Z and 05:46:00Z).
# The dirty registry stalled every engine pin until a person cleared it. Every node and python process a
# worker starts now loads a preload that refuses writes below the checkout. The supervisor scratch stays
# writable, because workers file their reports there.
worker_write_guard_env() { # workdir -> env(1) assignment words, one per line
  local workdir="$1" root allow dir guard="${ZF_ENGINE_DIR:-${ROOT:-}/engine}/worker-write-guard" worker_path word
  [[ -n "${ROOT:-}" && -d "$ROOT" && -f "$guard/node-guard.cjs" && -f "$guard/sitecustomize.py" \
    && -f "$guard/bash-guard.sh" && -f "$guard/write-utility" \
    && -x "$guard/bin/tee" && -x "$guard/bin/cp" && -x "$guard/bin/mv" \
    && -x "$guard/bin/install" && -x "$guard/bin/sh" ]] || return 0
  root="$(cd -- "$ROOT" && pwd -P)" || return 0
  if dir="$(cd -- "$workdir" 2>/dev/null && pwd -P)"; then
    # A worker running inside the checkout itself (none today) keeps direct access.
    if [[ "$dir" == "$root" || "$dir" == "$root/"* ]]; then return 0; fi
  fi
  worker_path="${PATH:-}"
  if declare -p worker_env >/dev/null 2>&1; then
    for word in "${worker_env[@]}"; do [[ "$word" == PATH=* ]] && worker_path="${word#PATH=}"; done
  fi
  printf 'ZF_WORKER_WRITE_GUARD_ROOT=%s\n' "$root"
  printf 'NODE_OPTIONS=--require=%s%s\n' "$guard/node-guard.cjs" "${NODE_OPTIONS:+ $NODE_OPTIONS}"
  printf 'PYTHONPATH=%s%s\n' "$guard" "${PYTHONPATH:+:$PYTHONPATH}"
  printf 'PATH=%s/bin:%s\n' "$guard" "$worker_path"
  printf 'BASH_ENV=%s/bash-guard.sh\n' "$guard"
  printf 'ZF_WORKER_WRITE_GUARD_PREVIOUS_BASH_ENV=%s\n' "${BASH_ENV:-}"
  if [[ -n "${SUP:-}" && -d "$SUP" ]]; then
    allow="$(cd -- "$SUP" && pwd -P)" || return 0
    printf 'ZF_WORKER_WRITE_GUARD_ALLOW=%s\n' "$allow"
  fi
  return 0
}

worker_scope_unavailable() { # reason; one warning for this scheduler tick
  local reason="$1"
  WORKER_SCOPE_MODE=unavailable
  if [[ "${WORKER_SCOPE_WARNED:-false}" != true ]]; then
    say "worker scope unavailable: $reason"
    WORKER_SCOPE_WARNED=true
  fi
}

# 2026-11-08: 12 cores at load 30-56 with every worker scope uncapped. Each scheduler worker gets a CPU ceiling and a
# low weight, so one worker's test fan-out cannot take the host and interactive sessions win. Same knobs as bin/luna.
worker_scope_prepare() { # config/systemd probe, cached for this scheduler tick
  local configured probe status config="${CFG:-}"
  [[ "${WORKER_SCOPE_PREPARED:-false}" == true ]] && return 0
  WORKER_SCOPE_PREPARED=true
  WORKER_SCOPE_MODE=disabled
  [[ -n "$config" ]] || config='{}'
  configured="$(jq -r '.engine.worker_tasks_max // 2000' <<<"$config" 2>/dev/null)" || configured=2000
  [[ "$configured" =~ ^[0-9]+$ ]] || configured=2000
  WORKER_TASKS_MAX="$configured"
  (( WORKER_TASKS_MAX > 0 )) || return 0
  if ! command -v setsid >/dev/null 2>&1; then
    worker_scope_unavailable 'setsid unavailable'
    return 0
  fi
  WORKER_SCOPE_SYSTEMD_RUN="$(worker_scope_systemd_run_path || true)"
  if [[ -z "$WORKER_SCOPE_SYSTEMD_RUN" ]]; then
    worker_scope_unavailable 'systemd-run unavailable'
    return 0
  fi
  probe="$(type -P true 2>/dev/null || true)"
  [[ -n "$probe" ]] || probe=true
  status=0
  "$WORKER_SCOPE_SYSTEMD_RUN" --user --scope --quiet --slice="${ZF_WORKER_SLICE:-zf-workers.slice}" -p "TasksMax=$WORKER_TASKS_MAX" \
    -p "CPUQuota=${AGENT_WORKER_CPU_QUOTA:-200%}" -p "CPUWeight=${AGENT_WORKER_CPU_WEIGHT:-10}" -p "MemoryHigh=${AGENT_WORKER_MEM_HIGH:-2G}" -- "$probe" \
    >/dev/null 2>&1 || status=$?
  if (( status != 0 )); then
    worker_scope_unavailable "systemd-run --user probe failed (exit $status)"
    return 0
  fi
  WORKER_SCOPE_MODE=scope
}

# Runs beside the worker in its scope (own session, so a group kill of the worker does not take it down) and
# reports the first fork the scope's TasksMax refused (pids.events "max"). Builtins only: a fork-bound scope cannot spawn `sleep`.
read -r -d '' WORKER_SCOPE_WATCH <<'WATCH' || :
# The stamps end in Z: format them in UTC whatever TZ the worker scope inherits (Asia/Shanghai put them 8 h ahead).
TZ=UTC0 leader=$1 max=$2 label=$3 sched_log=$4 tag=${5:-log=$3} capacity=${6:-} hit=0 ev=${WORKER_SCOPE_EVENTS_FILE:-}
if [[ -z $ev ]]; then read -r ev < /proc/self/cgroup && ev=/sys/fs/cgroup${ev#0::}/pids.events; fi
[[ -r $ev ]] || exit 0
cs=${ev%/*}/cpu.stat
exec {fd}<> <(:)
while :; do
  alive=1; [[ -d /proc/$leader ]] || alive=0
  n=0; while read -r k v; do [[ $k == max ]] && n=$v; done < "$ev"
  if (( n > 0 && !hit )); then
    hit=1; TZ=UTC0 printf -v now '%(%Y-%m-%dT%H:%M:%SZ)T' -1
    echo "[worker-scope] TasksMax=$max reached ($n refused forks): this worker failed on its own task limit, not a host problem" >&2
    [[ -z $sched_log ]] || echo "[$now] worker-tasksmax-hit pid=$leader tasksmax=$max refused_forks=$n log=$label" >> "$sched_log"
  fi
  (( alive )) || break
  read -r -t 1 -u "$fd" || :
done
# The scope outlives its leader while this watcher runs, so cpu.stat still holds the whole worker tree's CPU time.
u=0; while read -r k v; do [[ $k == usage_usec ]] && u=$v; done 2>/dev/null < "$cs"
TZ=UTC0 printf -v now '%(%Y-%m-%dT%H:%M:%SZ)T' -1
[[ -z $sched_log ]] || echo "[$now] worker cost $tag wall=${SECONDS} cpu=$((u / 1000000)).$((u / 100000 % 10))" >> "$sched_log"
# Row 894: this watcher is what keeps the scope's cgroup alive after the leader dies (systemd reaps it the instant
# its last process ends), so memory.peak is readable here and nowhere later. Record it as one sched sample while
# the cgroup still exists; the dispatch hold sizes itself from the sched p90. Only a run-p scope is a scheduler
# worker scope. jq and friends fork only now, after the leader's forks freed the TasksMax budget. An unreadable
# memory.peak records nothing.
peak=0; read -r peak < "${ev%/*}/memory.peak" 2>/dev/null || peak=0
scope_name=${ev%/*}; scope_name=${scope_name##*/}; scope_name=${scope_name%.scope}
if [[ $peak =~ ^[1-9][0-9]*$ && $scope_name =~ ^run-p[1-9][0-9]*-i[^/]*$ && -r $capacity ]]; then
  source "$capacity" 2>/dev/null && declare -F luna_record_scope_peak >/dev/null 2>&1 && luna_record_scope_peak sched "$scope_name" "$peak"
fi
WATCH

# The run-p scope a live pid sits in (systemd-run --scope names it run-p<pid>-i<id>.scope); empty for any other cgroup.
worker_scope_of_pid() { # pid -> scope unit name
  local line
  [[ "$1" =~ ^[1-9][0-9]*$ ]] || return 0
  read -r line 2>/dev/null < "/proc/$1/cgroup" || return 0
  line="${line##*/}"
  [[ "$line" =~ ^run-p[1-9][0-9]*-i[^/]*\.scope$ ]] && printf '%s\n' "$line"
  return 0
}
# CPU time plus memory-stall time (PSI "some" total) of one cgroup dir, in usec. A worker held at the slice's MemoryHigh sleeps in
# reclaim throttling with little CPU; the kernel counts that sleep as a memory stall, so it reads as busy, not idle (head, row 601).
worker_cgroup_busy_usec() { # cgroup dir -> usec; empty when cpu.stat is unreadable
  local cpu mem
  cpu="$(awk '$1 == "usage_usec" { print $2 }' "$1/cpu.stat" 2>/dev/null || true)"
  [[ "$cpu" =~ ^[0-9]+$ ]] || return 0
  mem="$(awk '$1 == "some" { for (i = 2; i <= NF; i++) if ($i ~ /^total=/) { sub(/^total=/, "", $i); print $i } }' "$1/memory.pressure" 2>/dev/null || true)"
  [[ "$mem" =~ ^[0-9]+$ ]] || mem=0
  printf '%s\n' "$(( cpu + mem ))"
}
worker_tree_busy_usec() { # pid -> busy usec of its run-p scope (the whole worker tree); empty when it is in none
  local rel
  [[ -n "$(worker_scope_of_pid "$1")" ]] || return 0
  rel="$(sed -n 's/^0:://p' "/proc/$1/cgroup" 2>/dev/null)"
  [[ -n "$rel" ]] || return 0
  worker_cgroup_busy_usec "/sys/fs/cgroup$rel"
}

worker_scope_exec() { # pid-file output-file launcher... -- command...; executed inside the worker's output/session wrapper
  local pid_file="$1" label="${2##*/}" proc_sh; shift 2
  local -a launcher=() worker_command=()
  unset CLAUDECODE
  while (($#)) && [[ "$1" != -- ]]; do launcher+=("$1"); shift; done
  [[ "${1:-}" == -- ]] || return 2
  shift
  worker_command=("$@")
  if [[ "$WORKER_SCOPE_MODE" == scope ]]; then
    proc_sh="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/proc.sh"
    exec "$WORKER_SCOPE_SYSTEMD_RUN" --user --scope --quiet --slice="${ZF_WORKER_SLICE:-zf-workers.slice}" -p "TasksMax=$WORKER_TASKS_MAX" -p "TimeoutStopSec=${ZF_WORKER_SCOPE_STOP_SEC:-15}" \
      -p "CPUQuota=${AGENT_WORKER_CPU_QUOTA:-200%}" -p "CPUWeight=${AGENT_WORKER_CPU_WEIGHT:-10}" -p "MemoryHigh=${AGENT_WORKER_MEM_HIGH:-2G}" -- \
      setsid bash -c 'source "$8" || exit 125
        st="$(pid_start_id "$$")" || exit 125
        pid_file=$1; printf "%s %s\n" "$$" "$st" > "$pid_file" || exit 125
        [[ -z $6 ]] || printf "%s\n" "$$" > "$6" || exit 125
        setsid bash -c "$5" worker-scope-watch "$$" "$2" "$3" "$4" "$7" "$9" & shift 9; exec "$@"' \
      worker-scope "$pid_file" "$WORKER_TASKS_MAX" "$label" "${LOG:-}" "$WORKER_SCOPE_WATCH" "${WORKER_PIDFILE:-}" "${WORKER_COST_TAG:-}" "$proc_sh" "${proc_sh%/*}/bin/luna-capacity.sh" "${worker_command[@]}"
  fi
  exec "${launcher[@]}" "${worker_command[@]}"
}

worker_scope_close_tick_step_lock() { # close the inherited step lock in the worker launch child
  local fd
  for fd in ${TICK_STEP_LOCK_FDS:-${TICK_STEP_LOCK_FD:-}}; do
    [[ "$fd" =~ ^[1-9][0-9]+$ ]] || continue
    exec {fd}>&- || return 1
  done
  unset TICK_STEP_LOCK_FD TICK_STEP_LOCK_FDS
}

worker_scope_launch() { # pid-file workdir output-file launcher... -- command...; sets WORKER_SCOPE_PID, WORKER_SCOPE_PID_START (scope only) and WORKER_SCOPE_LAUNCHER_PID; returns 3 on a scope start timeout (WORKER_SCOPE_TIMEOUT_SCOPE, WORKER_SCOPE_WAITED), never an unscoped retry
  local pid_file="$1" workdir="$2" output_file="$3" scope_client status state scope_started bound scope_name
  shift 3
  local -a launcher=() worker_command=()
  while (($#)) && [[ "$1" != -- ]]; do launcher+=("$1"); shift; done
  [[ "${1:-}" == -- ]] || return 2
  shift
  worker_command=("$@")
  ((${#worker_command[@]})) || return 2
  if [[ "$output_file" == *.worker.log ]]; then
    printf '%s\n' "${REPO:-${SCHEDULER_LIB_REPO:-${ZF_REPO:-}}}" > "$output_file.pipeline-repo" || printf '%s\n' 'worker repository identity could not be recorded' >&2
  fi
  worker_scope_prepare
  WORKER_SCOPE_PID_START=
  if [[ -n "${WORKER_AGENT_PROVIDER:-}" && ( "${ZF_AGENT_TEST_MODE:-0}" != 1 || -z "${ZF_AGENT_TEST_ROOT:-}" ) ]]; then
    git -C "$workdir" rev-parse --show-toplevel >/dev/null 2>&1 || return 125
  fi

  if [[ "$WORKER_SCOPE_MODE" == scope ]]; then
    rm -f -- "$pid_file"
    ({ ! declare -F scheduler_fork_census_detach >/dev/null || scheduler_fork_census_detach; } && worker_scope_close_tick_step_lock && { ! declare -F aged_pr_admission_child_close >/dev/null || aged_pr_admission_child_close; } && cd "$workdir" && worker_scope_exec "$pid_file" "$output_file" "${launcher[@]}" -- "${worker_command[@]}") \
      >"$output_file" 2>&1 < /dev/null &
    scope_client=$!
    WORKER_SCOPE_LAUNCHER_PID="$scope_client"
    bound="${WORKER_SCOPE_START_TIMEOUT:-20}"
    [[ "$bound" =~ ^[1-9][0-9]*$ ]] || bound=20
    scope_started=$SECONDS
    while [[ ! -s "$pid_file" ]]; do
      state="$(ps -o stat= -p "$scope_client" 2>/dev/null | tr -d '[:space:]' || true)"
      if [[ -z "$state" || "$state" == Z* ]]; then
        [[ ! -s "$pid_file" ]] || break # wrote its PID, then died before this check: the worker did start
        status=0
        wait "$scope_client" || status=$?
        worker_scope_unavailable "systemd-run scope launch failed (exit $status)"
        rm -f -- "$pid_file"
        break
      fi
      if (( SECONDS - scope_started >= bound )); then
        # The scope may still start the worker late: stop it, so no worker outlives this launch. No unscoped retry (a second worker).
        scope_name="$(worker_scope_of_pid "$scope_client")"
        WORKER_SCOPE_TIMEOUT_SCOPE="$scope_name" WORKER_SCOPE_WAITED=$((SECONDS - scope_started))
        [[ -z "$scope_name" ]] || systemctl --user stop "$scope_name" >/dev/null 2>&1 || :
        kill "$scope_client" 2>/dev/null || :
        wait "$scope_client" 2>/dev/null || :
        rm -f -- "$pid_file"
        return 3
      fi
      sleep 0.02
    done
    if [[ -s "$pid_file" ]]; then
      # "pid start-ticks": the start time is read before the worker runs, so a worker that dies at once still has an identity.
      read -r WORKER_SCOPE_PID WORKER_SCOPE_PID_START < "$pid_file" || true
      if [[ "$WORKER_SCOPE_PID" =~ ^[1-9][0-9]*$ ]]; then
        rm -f -- "$pid_file"
        return 0
      fi
      # The scoped launcher only writes this file before it execs the worker; no worker can be running without it.
      status=0
      wait "$scope_client" || status=$?
      worker_scope_unavailable "systemd-run worker PID unavailable (exit $status)"
      rm -f -- "$pid_file"
    fi
  fi

  ({ ! declare -F scheduler_fork_census_detach >/dev/null || scheduler_fork_census_detach; } && worker_scope_close_tick_step_lock && { ! declare -F aged_pr_admission_child_close >/dev/null || aged_pr_admission_child_close; } && cd "$workdir" && { [[ -z "${WORKER_PIDFILE:-}" ]] || printf '%s\n' "$BASHPID" > "$WORKER_PIDFILE"; } \
    && exec "${launcher[@]}" "${worker_command[@]}") >"$output_file" 2>&1 < /dev/null &
  WORKER_SCOPE_PID=$!
  WORKER_SCOPE_LAUNCHER_PID="$WORKER_SCOPE_PID"
}

# Per-unit file holding the pid of the unit's launched worker. The launch wrapper writes its own $$ before `exec`
# (exec keeps the pid), so the file exists before dispatch's coord_renew and survives a tick that dies in between.
worker_pidfile() { # unit -> path
  local safe; safe="$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '-')"
  printf '%s/worker-%s.pid\n' "$SUP" "$safe"
}

unit_has_no_worker() { # unit owner -> 0 only when the unit's pidfile proves no launched worker; logs why not otherwise
  local f pid
  if [[ -z "${SUP:-}" || -z "$1" ]]; then say "claim expiry cannot locate worker pidfile for unit=$1 owner=$2; retaining claim"; return 1; fi
  f="$(worker_pidfile "$1")"
  [[ -e "$f" ]] || return 0 # nothing was ever launched for this unit (or the file was swept after the worker died)
  if ! read -r pid < "$f" 2>/dev/null || [[ ! "$pid" =~ ^[1-9][0-9]*$ ]]; then
    say "claim expiry cannot read worker pidfile $f owner=$2; retaining claim"; return 1
  fi
  # kill -0 reaches a non-dumpable worker; /proc/<pid> also covers EPERM from a reused pid of another user (retain).
  # The worker leads its own session, so a group that outlives its leader still counts, as in harvest_worker_alive.
  if kill -0 "$pid" 2>/dev/null || [[ -d "/proc/$pid" ]] || kill -0 -- "-$pid" 2>/dev/null; then
    say "claim expiry found a live worker pid=$pid for unit=$1 owner=$2; retaining claim"; return 1
  fi
  rm -f -- "$f"
}
