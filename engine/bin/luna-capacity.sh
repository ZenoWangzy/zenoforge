# Shared worker-scope capacity used by both backend gates and the scheduler.
LUNA_RUNS_HARD_CAP="${LUNA_RUNS_HARD_CAP:-99}"
LUNA_ADMIT_PACE_S="${LUNA_ADMIT_PACE_S:-90}"
LUNA_GATE_HOME="${AGENT_HOME:-${ZF_HOME:-}}"
if [[ -z "$LUNA_GATE_HOME" ]]; then
  LUNA_GATE_ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
  if [[ -r "$LUNA_GATE_ENGINE_DIR/deploy.env" ]]; then
    LUNA_GATE_HOME="$(source "$LUNA_GATE_ENGINE_DIR/deploy.env" >/dev/null 2>&1; printf '%s' "${AGENT_HOME:-${ZF_HOME:-}}")"
  fi
  unset LUNA_GATE_ENGINE_DIR
fi
LUNA_GATE_HOME="${LUNA_GATE_HOME:-${HOME:-}/.zenoforge}"
LUNA_MEMORY_SHED_FILE="${LUNA_MEMORY_SHED_FILE:-$LUNA_GATE_HOME/state/memory-shed.timestamp}"
LUNA_GATE_LAST_SOURCE="${LUNA_GATE_LAST_SOURCE:-$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null || true)}"
if [[ -n ${LUNA_WORKER_TMPDIR:-} ]]; then luna_gate_stamp_dir=$LUNA_WORKER_TMPDIR
elif [[ -n ${root:-} && -n ${key:-} ]]; then luna_gate_stamp_dir="$root/tmp/$key"
else luna_gate_stamp_dir="${TMPDIR:-/tmp}"; fi
LUNA_GATE_RELOAD_STAMP="${LUNA_GATE_RELOAD_STAMP:-$luna_gate_stamp_dir/luna-gate-reload.$BASHPID}"
LUNA_GATE_ENV_STAMP="${LUNA_GATE_ENV_STAMP:-$luna_gate_stamp_dir/luna-gate-env.$BASHPID}"
_luna_gate_reload_source="${_luna_gate_reload_source:-$LUNA_GATE_LAST_SOURCE}"
_luna_gate_env_loaded="${_luna_gate_env_loaded:-0}"
_luna_gate_env_present="${_luna_gate_env_present:-0}"
_luna_gate_env_source="${_luna_gate_env_source:-}"
[[ -e "$LUNA_GATE_RELOAD_STAMP" ]] || : > "$LUNA_GATE_RELOAD_STAMP"
[[ -e "$LUNA_GATE_ENV_STAMP" ]] || : > "$LUNA_GATE_ENV_STAMP"
LUNA_CPU_BUSY_FILE="$LUNA_GATE_HOME/locks/luna-host-cpu.sample"
LUNA_CPU_BUSY_LOCK="$LUNA_GATE_HOME/locks/luna-host-cpu.lock"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/proc.sh"

luna_reload_gate_env() {
  local env_file="${LUNA_ENV_FILE:-$LUNA_GATE_HOME/engine.env}" line name
  local -a env_lines=()
  if [[ ! -f "$env_file" || ! -r "$env_file" ]]; then
    if [[ $_luna_gate_env_loaded != 1 || $_luna_gate_env_present == 1 || $env_file != "$_luna_gate_env_source" ]]; then
      [[ $_luna_gate_env_present != 1 ]] || unset LUNA_ADMIT_AVAIL_MB LUNA_ADMIT_AVAIL_UNTIL LUNA_ADMIT_PACE_S
      _luna_gate_env_present=0
      _luna_gate_env_source=$env_file
      _luna_gate_env_loaded=1
      : > "$LUNA_GATE_ENV_STAMP"
    fi
    return 0
  fi
  if [[ $_luna_gate_env_loaded == 1 && $_luna_gate_env_present == 1 && $env_file == "$_luna_gate_env_source" && ! $env_file -nt $LUNA_GATE_ENV_STAMP ]]; then return 0; fi
  : > "$LUNA_GATE_ENV_STAMP"
  mapfile -t env_lines < "$env_file" 2>/dev/null || { _luna_gate_env_loaded=0; return 0; }
  unset LUNA_ADMIT_AVAIL_MB LUNA_ADMIT_AVAIL_UNTIL LUNA_ADMIT_PACE_S
  for line in "${env_lines[@]}"; do
    [[ "$line" =~ ^(LUNA_[A-Z0-9_]+)=([A-Za-z0-9_.:%-]*)$ ]] || continue
    name="${BASH_REMATCH[1]}"
    printf -v "$name" '%s' "${BASH_REMATCH[2]}"
    export "$name"
  done
  _luna_gate_env_present=1
  _luna_gate_env_source=$env_file
  _luna_gate_env_loaded=1
}

luna_reload_live_gate() {
  local live_file="$LUNA_GATE_HOME/engine-live/bin/luna-capacity.sh" resolved source_file function_name
  local old_cap="${LUNA_RUNS_HARD_CAP:-}" old_why="${BOX_ROOM_WHY:-}" old_ahead="${LUNA_WAIT_AHEAD:-}"
  local -a old_functions=()
  local -A saved_functions=()
  [[ -f "$live_file" && -r "$live_file" ]] || return 0
  if [[ -n "$_luna_gate_reload_source" && "$live_file" -ef "$_luna_gate_reload_source" && ! "$live_file" -nt "$LUNA_GATE_RELOAD_STAMP" ]]; then return 0; fi
  resolved="$(readlink -f -- "$live_file" 2>/dev/null)" || return 0
  [[ -n "$resolved" ]] || return 0
  _luna_gate_reload_source=$resolved
  : > "$LUNA_GATE_RELOAD_STAMP"
  [[ -f "$resolved" && -r "$resolved" ]] || return 0
  bash -n "$resolved" 2>/dev/null || return 0

  source_file="${LUNA_GATE_LAST_SOURCE:-}"
  if [[ -r "$source_file" ]]; then
    mapfile -t old_functions < <(sed -nE 's/^([[:alnum:]_]+)\(\) \{.*/\1/p' "$source_file")
  fi
  for function_name in "${old_functions[@]}"; do
    saved_functions["$function_name"]="$(declare -f "$function_name" 2>/dev/null || true)"
  done

  if source "$resolved" 2>/dev/null; then
    LUNA_GATE_LAST_SOURCE="$resolved"
    printf 'luna: gate reloaded from %s\n' "$resolved" >&2
  else
    for function_name in "${old_functions[@]}"; do
      if [[ -n "${saved_functions[$function_name]}" ]]; then
        eval "${saved_functions[$function_name]}"
      else
        unset -f "$function_name"
      fi
    done
    LUNA_RUNS_HARD_CAP="$old_cap" BOX_ROOM_WHY="$old_why" LUNA_WAIT_AHEAD="$old_ahead"
    LUNA_GATE_LAST_SOURCE="$source_file"
  fi
}

luna_run_cap() { local cap="${LUNA_MAX:-$LUNA_RUNS_HARD_CAP}"; (( cap < LUNA_RUNS_HARD_CAP )) || cap=$LUNA_RUNS_HARD_CAP; printf '%s\n' "$cap"; }
cpu_busy() { host_cpu_busy_pct "${LUNA_PROC_STAT:-}"; }
luna_cpu_sample_read() {
  local sampled_at sample now ttl="${LUNA_CPU_SAMPLE_STALE_SECONDS:-45}"
  read -r sampled_at sample 2>/dev/null < "$LUNA_CPU_BUSY_FILE" || return 1
  [[ "$sampled_at" =~ ^[0-9]+$ && "$sample" =~ ^[0-9]{1,3}$ ]] || return 1
  printf -v now '%(%s)T' -1
  (( now >= sampled_at && now - sampled_at <= ttl )) || return 1
  LUNA_CPU_BUSY_VALUE="$sample"
}
luna_cpu_sampler_has_waiter() {
  local slots="$1" f pid
  for f in "$slots"/wait-*; do
    [[ -e "$f" ]] || continue
    pid="${f##*-}"
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null && return 0
  done
  return 1
}
luna_cpu_sampler_loop() {
  local slots="$1" sample sampled_at tmp interval="${LUNA_CPU_SAMPLE_INTERVAL:-15}"
  [[ "$interval" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] || interval=15
  while luna_cpu_sampler_has_waiter "$slots"; do
    sample="$(cpu_busy 2>/dev/null)" || sample=100
    [[ "$sample" =~ ^[0-9]{1,3}$ ]] || sample=100
    printf -v sampled_at '%(%s)T' -1
    tmp="${LUNA_CPU_BUSY_FILE}.${BASHPID}.tmp"
    if printf '%s %s\n' "$sampled_at" "$sample" > "$tmp"; then
      mv -f -- "$tmp" "$LUNA_CPU_BUSY_FILE" || rm -f -- "$tmp"
    else
      rm -f -- "$tmp"
    fi
    sleep "$interval"
  done
}
luna_cpu_sampler_start() {
  local slots="$1" fd lock_dir="${LUNA_CPU_BUSY_LOCK%/*}"
  [[ -d "$lock_dir" ]] || mkdir -p -- "$lock_dir" || return 1
  exec {fd}>"$LUNA_CPU_BUSY_LOCK" || return 1
  if flock -n "$fd"; then
    ( luna_cpu_sampler_loop "$slots" ) >/dev/null 2>&1 &
    LUNA_CPU_SAMPLER_PID=$!
  fi
  exec {fd}>&-
}
luna_cpu_sampler_ensure() {
  local slots="$1" wait="${LUNA_CPU_SAMPLE_START_WAIT_SECONDS:-3}" attempts=0
  luna_cpu_sample_read && return 0
  luna_cpu_sampler_start "$slots" || :
  [[ "$wait" =~ ^[0-9]+$ ]] || wait=3
  while (( attempts < wait * 10 )); do
    sleep 0.1
    attempts=$((attempts + 1))
    luna_cpu_sample_read && return 0
  done
  return 1
}
# Leave room for one worker peak beneath memory.high: the worker slice can throttle admitted workers in reclaim even
# when MemAvailable is still high. No slice directory or memory.high=max skips this check.
LUNA_WORKER_SLICE_DIR="${LUNA_WORKER_SLICE_DIR:-/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/zf.slice/zf-workers.slice}"
luna_scope_usage_bytes() {
  local scope="$1" usage
  usage=$(awk '$1 == "anon" || $1 == "shmem" { s += $2; a = 1 } END { if (a) print s }' "$scope/memory.stat" 2>/dev/null)
  if [[ -n "$usage" ]]; then printf '%s\n' "$usage"; else cat "$scope/memory.current" 2>/dev/null; fi
}
slice_room_mb() { # prints MB left under the worker slice's memory.high, or nothing when there is no bound to read
  local high cur
  high=$(cat "$LUNA_WORKER_SLICE_DIR/memory.high" 2>/dev/null) || return 0
  # 11-22 (row 987): memory.current counts page cache the kernel reclaims at memory.high; an orphan find held 1274 MB of
  # file pages (anon 1.5 MB) and refused dispatch for 60 min. Count anon+shmem when memory.stat is there.
  cur=$(luna_scope_usage_bytes "$LUNA_WORKER_SLICE_DIR") || return 0
  [[ "$high" =~ ^[0-9]+$ && "$cur" =~ ^[0-9]+$ ]] || return 0
  echo $(( (high - cur) / 1048576 ))
}
worker_scope_runs() { local scope n=0; for scope in "$LUNA_WORKER_SLICE_DIR"/luna-*.scope "$LUNA_WORKER_SLICE_DIR"/zc-*.scope; do [[ -d "$scope" ]] || continue; n=$((n+1)); done; echo "$n"; }
scope_backend() {
  case "${1##*/}" in luna-zc-*|zc-*) echo zc ;; run-p*) echo sched ;; *) echo luna ;; esac
}
growth_gap_mb() {
  local scope b cur mb peak gap=0
  local -A peaks=()
  for scope in "$LUNA_WORKER_SLICE_DIR"/luna-*.scope "$LUNA_WORKER_SLICE_DIR"/zc-*.scope "$LUNA_WORKER_SLICE_DIR"/run-p*.scope; do
    [[ -d "$scope" ]] || continue
    b=$(scope_backend "$scope")
    cur=$(luna_scope_usage_bytes "$scope") || continue
    [[ "$cur" =~ ^[0-9]+$ ]] || continue
    if [[ -z "${peaks[$b]:-}" ]]; then
      if [[ $b == sched ]]; then
        read -r peak _ <<< "$(LUNA_WORKER_PEAK_MB= worker_peak_mb "")"; peaks[$b]=$peak
      else
        peaks[$b]="$(luna_backend_peak_p90 "$b")"
        [[ -n "${peaks[$b]}" ]] || { read -r peak _ <<< "$(worker_peak_mb "$b")"; peaks[$b]=$peak; }
      fi
    fi
    mb=$((cur / 1048576))
    peak=${peaks[$b]}
    if (( peak - mb > gap )); then gap=$((peak - mb)); fi
  done
  echo "$gap"
}
# 11-21 (queue row 881): the flat 1200 MB peak held implement stations out for hours at memory.high 3072 while real
# workers peaked far lower. One ended luna/zc scope appends its cgroup memory.peak to a backend-keyed rolling tail,
# and the gate uses that backend's p90 with execution-admission.py's 512 MB calibration floor. Sibling of the
# class-keyed store: record_scope_memory_peak keeps only class rows, so backend rows there would be dropped on its
# next append. Row 894 added the third backend sched: the scheduler's own run-p worker scopes, recorded at end by
# worker-scope-watch, so the no-backend dispatch hold can size itself from them.
LUNA_MEMORY_PEAK_TAIL=200
luna_backend_peak_values() { # <backend>: that backend's recorded peaks (MB), rolling tail, oldest first
  jq -Rr --arg b "$1" 'fromjson? // empty | select(type == "object") | select(.backend == $b) | .memory_peak_mb | numbers | select(. == floor and . > 0)' \
    "$LUNA_GATE_HOME/locks/execution-memory-peaks-backend.jsonl" 2>/dev/null \
    | tail -"$LUNA_MEMORY_PEAK_TAIL" || :
}
luna_backend_peak_count() { # <backend>: valid samples in that backend's rolling tail
  luna_backend_peak_values "$1" | wc -l
}
luna_backend_peak_p90() { # <backend>: that backend's p90 with the 512 MB floor, or nothing with no samples
  [[ -s "$LUNA_GATE_HOME/locks/execution-memory-peaks-backend.jsonl" ]] || return 0
  luna_backend_peak_values "$1" | sort -n \
    | awk '{ v[NR] = $1 } END { if (NR) { r = int((9 * NR + 9) / 10); if (r < 1) r = 1; if (v[r] < 512) v[r] = 512; print v[r] } }' || :
}
# Row 894: the no-backend ask falls back to this until LUNA_SCHED_PEAK_MIN_SAMPLES sched samples exist.
LUNA_NO_BACKEND_PEAK_MB=800
LUNA_SCHED_PEAK_MIN_SAMPLES=5
worker_peak_mb() { # <backend|->: prints "<mb> <set|measured|interim|default>"; explicit LUNA_WORKER_PEAK_MB wins, a known
  # backend uses its own p90 with the interim peak when it has no samples, and an ask with no backend (the scheduler's dispatch
  # hold, which starts run-p workers) uses the sched p90 of recorded scheduler worker peaks once enough samples
  # exist, else the interim fixed peak
  local backend="${1:-}" p90="" samples=""
  if [[ -n "${LUNA_WORKER_PEAK_MB:-}" ]]; then printf '%s set\n' "$LUNA_WORKER_PEAK_MB"; return 0; fi
  if [[ "$backend" == luna || "$backend" == zc ]]; then
    p90="$(luna_backend_peak_p90 "$backend")"
    if [[ -n "$p90" ]]; then printf '%s measured\n' "$p90"; return 0; fi
    printf '%s default\n' "$LUNA_NO_BACKEND_PEAK_MB" # row 987: 1200 held zc out with no zc sample at 1149 MB room
  else
    samples="$(luna_backend_peak_count sched)"
    if [[ "$samples" =~ ^[0-9]+$ && "$samples" -ge "$LUNA_SCHED_PEAK_MIN_SAMPLES" ]]; then
      p90="$(luna_backend_peak_p90 sched)"
      if [[ -n "$p90" ]]; then printf '%s measured\n' "$p90"; return 0; fi
    fi
    printf '%s interim\n' "$LUNA_NO_BACKEND_PEAK_MB"
  fi
}
luna_memory_cap_mb() {
  local cap="$1" amount unit
  [[ "$cap" =~ ^([1-9][0-9]*)([KMGT])$ ]] || return 1
  amount="${BASH_REMATCH[1]}"
  unit="${BASH_REMATCH[2]}"
  case "$unit" in
    K) LUNA_MEMORY_CAP_MB="$(((amount + 1023) / 1024))" ;;
    M) LUNA_MEMORY_CAP_MB="$amount" ;;
    G) LUNA_MEMORY_CAP_MB="$((amount * 1024))" ;;
    T) LUNA_MEMORY_CAP_MB="$((amount * 1048576))" ;;
  esac
}
luna_admission_peak_mb() {
  local backend="$1" peak="$2" source="$3" high
  LUNA_ADMISSION_PEAK_MB=""
  [[ "$source" == set || "$source" == measured ]] && { LUNA_ADMISSION_PEAK_MB="$peak"; return 0; }
  if [[ "$backend" == luna || "$backend" == zc ]]; then
    high="${LUNA_MEM_HIGH:-1536M}"
  else
    high="${AGENT_WORKER_MEM_HIGH:-2G}"
  fi
  luna_memory_cap_mb "$high" || return 1
  LUNA_ADMISSION_PEAK_MB="$LUNA_MEMORY_CAP_MB"
}
luna_memory_shed_cooldown_active() {
  local at now cooldown="${LUNA_MEMORY_SHED_COOLDOWN_SECONDS:-600}"
  [[ -e "$LUNA_MEMORY_SHED_FILE" ]] || return 1
  if ! read -r at < "$LUNA_MEMORY_SHED_FILE" 2>/dev/null || [[ ! "$at" =~ ^[0-9]+$ ]]; then
    BOX_ROOM_WHY="memory shed timestamp unreadable"
    return 0
  fi
  [[ "$cooldown" =~ ^[0-9]+$ ]] || cooldown=600
  printf -v now '%(%s)T' -1
  if (( at > now )); then
    BOX_ROOM_WHY="memory shed timestamp is in the future"
    return 0
  fi
  if (( now - at < cooldown )); then
    BOX_ROOM_WHY="memory shed cooldown $((cooldown - now + at))s remaining"
    return 0
  fi
  return 1
}
luna_admission_floor_mb() {
  local default=3328 configured until now expiry reason event
  luna_reload_gate_env
  configured="${LUNA_ADMIT_AVAIL_MB:-3328}"
  until="${LUNA_ADMIT_AVAIL_UNTIL:-}"
  [[ "$configured" =~ ^[0-9]+$ ]] || configured=$default
  if (( configured <= default )); then
    LUNA_ADMISSION_FLOOR_MB=$configured
    return 0
  fi
  if [[ "$until" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    expiry="$(date -u -d "$until" +%s 2>/dev/null)" || expiry=""
    if [[ "$expiry" =~ ^-?[0-9]+$ ]]; then
      printf -v now '%(%s)T' -1
      if (( now < expiry )); then
        LUNA_ADMISSION_FLOOR_MB=$configured
        return 0
      fi
      reason="expired at $until"
    else
      reason="has invalid LUNA_ADMIT_AVAIL_UNTIL=$until"
    fi
  else
    reason="has no valid LUNA_ADMIT_AVAIL_UNTIL"
  fi
  event="$configured:$until:$reason"
  if [[ "${_luna_admit_floor_expiry_logged:-}" != "$event" ]]; then
    printf 'luna: raised admission floor %sMB %s; using default %sMB\n' "$configured" "$reason" "$default" >&2
    _luna_admit_floor_expiry_logged=$event
  fi
  LUNA_ADMISSION_FLOOR_MB=$default
}
# 11-21 (row 894 experiment): systemd reaps a scope's cgroup the moment its last process ends, so a read after
# wait returns nothing. The wrapper samples anon+shmem from memory.stat while the scoped pid lives; page cache is left out
# because MemAvailable already counts it and reclaim frees it (12-05: peaks 252-1537 MB, anon 60-69 MB). The high sample survives the cgroup.
luna_watch_scope_peak() { # <scope> <pid> <sample-file>: keep the highest anon+shmem read while the scoped pid lives
  local scope="$1" pid="$2" sample="$3" bytes high=0 key val fd
  exec {fd}<> <(:) || return 0
  while kill -0 "$pid" 2>/dev/null; do
    bytes=0
    while read -r key val; do
      if [[ "$key" == anon || "$key" == shmem ]]; then bytes=$((bytes + val)); fi
    done 2>/dev/null < "$LUNA_WORKER_SLICE_DIR/$scope.scope/memory.stat" || :
    if (( bytes > high )); then high=$bytes; printf '%s\n' "$high" > "$sample"; fi
    read -r -t 10 -u "$fd" || :
  done
}
luna_record_scope_peak() { # <backend> <scope> [peak bytes read while the scope lived]: best-effort append of one ended
  # worker scope's cgroup peak to the rolling tail; given bytes spare the cgroup read (already reaped at the caller's
  # wait), and with neither readable bytes nor a readable memory.peak it records nothing
  local backend="$1" scope="$2" bytes="${3:-}" mb file tmp
  [[ ( "$backend" == luna || "$backend" == zc || "$backend" == sched ) && -n "$scope" ]] || return 0
  [[ "$bytes" =~ ^[1-9][0-9]*$ ]] || bytes=$(cat "$LUNA_WORKER_SLICE_DIR/$scope.scope/memory.peak" 2>/dev/null) || return 0
  mb=$(( (bytes + 1048575) / 1048576 ))
  file="$LUNA_GATE_HOME/locks/execution-memory-peaks-backend.jsonl"
  mkdir -p "${file%/*}" 2>/dev/null || return 0
  tmp=$(mktemp "${file}.XXXXXX") || return 0
  if flock 9; then
    { jq -Rc 'fromjson? // empty | select(type == "object") | select(.backend == "luna" or .backend == "zc" or .backend == "sched") | select(.memory_peak_mb | numbers | . == floor) | select(.memory_peak_mb > 0)' "$file" 2>/dev/null || true
      printf '{"backend":"%s","memory_peak_mb":%d}\n' "$backend" "$mb"
    } | tail -"$LUNA_MEMORY_PEAK_TAIL" > "$tmp" && mv -f -- "$tmp" "$file" || rm -f -- "$tmp" 2>/dev/null || :
  else
    rm -f -- "$tmp" 2>/dev/null || :
  fi 9>>"${file%.jsonl}.lock" || rm -f -- "$tmp" 2>/dev/null || :
  return 0
}
# Keep the old test seam name; production runs now come from worker cgroup scopes.
codex_runs() { worker_scope_runs; }
slice_cpu_max() { cat "${LUNA_WORKER_SLICE_DIR%/*}/cpu.max" 2>/dev/null || true; }
slice_cpu_run_cap() { local quota period; read -r quota period <<< "${1:-}"; [[ "$quota" =~ ^[0-9]+$ && "$period" =~ ^[0-9]+$ && "$period" -gt 0 ]] || return 0; awk -v q="$quota" -v p="$period" -v per="${WORKER_CPU_PER_RUN:-0.5}" 'BEGIN { if (per > 0) printf "%d\n", int(q / p / per); else print 0 }'; }
slice_cpu_floor_run_cap() { local quota period; read -r quota period <<< "${1:-}"; [[ "$quota" =~ ^[0-9]+$ && "$period" =~ ^[0-9]+$ && "$period" -gt 0 ]] || return 0; awk -v q="$quota" -v p="$period" -v floor="${WORKER_CPU_FLOOR:-0.15}" 'BEGIN { if (floor > 0) printf "%d\n", int(q / p / floor); else print 0 }'; }
slice_cpu_sample_file() { local root="${ZF_SCRATCH_ROOT:-${WORKER_SCRATCH_ROOT:-${HOME:-/tmp}/.zenoforge/scratch}}"; printf '%s/zf-slice-cpu.sample\n' "${LUNA_SLOTS:-$root/tmp/luna-slots}"; }
slice_cpu_now() { awk '{ printf "%d\n", $1 * 100 }' "${LUNA_PROC_UPTIME:-/proc/uptime}" 2>/dev/null; }
slice_cpu_store_sample() {
  local file="$1" at="$2" usage="$3" measured="$4" tmp
  tmp=$(mktemp "${file}.XXXXXX") || return 1
  if ! printf '%s %s %s\n' "$at" "$usage" "$measured" > "$tmp" || ! mv -f -- "$tmp" "$file"; then
    rm -f -- "$tmp"
    return 1
  fi
}
slice_cpu_used() { # latest worker CPU average in cores (zf-workers.slice only; scheduler, batch, release and bell load in zf.slice is not counted), only after a 30-second cpu.stat delta
  local stat="$LUNA_WORKER_SLICE_DIR/cpu.stat" file usage now last_at="" last_usage="" last_measured="" elapsed_cs used
  usage=$(awk '$1 == "usage_usec" && $2 ~ /^[0-9]+$/ { print $2; found=1; exit } END { if (!found) exit 1 }' "$stat" 2>/dev/null) || return 1
  [[ "$usage" =~ ^[0-9]+$ ]] || return 1
  file=$(slice_cpu_sample_file)
  mkdir -p "${file%/*}" 2>/dev/null || return 1
  now=$(slice_cpu_now) || return 1
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  if [[ -r "$file" ]]; then read -r last_at last_usage last_measured < "$file" || true; fi
  if [[ "$last_at" =~ ^[0-9]+$ && "$last_usage" =~ ^[0-9]+$ ]] && (( now > last_at && usage >= last_usage )); then
    elapsed_cs=$((now - last_at))
    if (( elapsed_cs >= 3000 )); then
      used=$(awk -v delta="$((usage - last_usage))" -v centiseconds="$elapsed_cs" 'BEGIN { printf "%.6f", delta / (centiseconds * 10000) }')
      slice_cpu_store_sample "$file" "$now" "$usage" "$used" || return 1
      printf '%s\n' "$used"
      return 0
    elif [[ "$last_measured" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
      printf '%s\n' "$last_measured"
      return 0
    fi
    # No measurement yet: keep the baseline, or callers polling under 30 s apart reset it forever.
    return 1
  fi
  slice_cpu_store_sample "$file" "$now" "$usage" - || return 1
  return 1
}
luna_memory_psi_rising() {
  local pressure_file="$1"
  [[ -r "$pressure_file" ]] || return 1
  awk '
    /^full[[:space:]]/ {
      for (i = 2; i <= NF; i++) {
        if ($i ~ /^avg10=/) avg10 = substr($i, 7)
        if ($i ~ /^avg60=/) avg60 = substr($i, 7)
      }
      found = 1
      if (avg10 ~ /^[0-9]+([.][0-9]+)?$/ && avg60 ~ /^[0-9]+([.][0-9]+)?$/ && avg10 + 0 > avg60 + 0) exit 0
      exit 1
    }
    END { if (!found) exit 1 }
  ' "$pressure_file"
}
luna_oom_floor_ok() { # <cpu pct> <MemAvailable MB>: an unreadable value does not hold a start
  [[ "$2" =~ ^[0-9]+$ ]] && (( $2 < 1024 )) || return 0
  BOX_ROOM_WHY="host CPU $1% MemAvailable $2MB below OOM floor 1024MB"
  return 1
}
luna_admission_finish() {
  local floor="$1" reserve_peak="$2" growth_gap="$3" admission_mode="${4:-admit}" floor_policy="${5:-configured}"
  local pace="${LUNA_ADMIT_PACE_S:-90}" state_dir="${LUNA_GATE_HOME:-${AGENT_HOME:-${ZF_HOME:-${HOME:-}/.zenoforge}}}/state"
  local stamp="$state_dir/luna-admission.timestamp" lock_file="$state_dir/luna-admission.lock"
  local fd now last_at avg10 avail effective tmp status=0 pace_active=0 cpu_pct="${6:-}"
  [[ "$pace" =~ ^[0-9]+$ ]] || pace=90
  [[ "$floor" =~ ^[0-9]+$ ]] || floor=3328
  if ! mkdir -p -- "$state_dir"; then
    BOX_ROOM_WHY="host admission pace state unavailable"
    return 1
  fi
  if ! exec {fd}>"$lock_file"; then
    BOX_ROOM_WHY="host admission pace lock unavailable"
    return 1
  fi
  if ! flock "$fd"; then
    BOX_ROOM_WHY="host admission pace lock unavailable"
    exec {fd}>&-
    return 1
  fi
  # Below 90% CPU (#3964) only the OOM floor holds a start: no PSI, reserve, or pace check, and no pace stamp.
  if [[ "$floor_policy" == oom ]]; then
    avail="$(host_mem_avail_mb "${LUNA_PROC_MEMINFO:-}")" || avail=""
    luna_oom_floor_ok "$cpu_pct" "$avail" || status=1
    flock -u "$fd" || :
    exec {fd}>&-
    return "$status"
  fi
  if [[ "$floor_policy" == configured ]]; then
    luna_admission_floor_mb
    floor=$LUNA_ADMISSION_FLOOR_MB
  fi
  avg10="$(host_mem_pressure_pct "${LUNA_PROC_PSI_MEMORY:-}")" || avg10=""
  avail="$(host_mem_avail_mb "${LUNA_PROC_MEMINFO:-}")" || avail=""
  printf -v now '%(%s)T' -1
  if [[ ! "$avg10" =~ ^[0-9]+$ ]]; then
    BOX_ROOM_WHY="memory PSI full avg10 unavailable at admission"
    status=1
  elif (( avg10 >= 10 )); then
    BOX_ROOM_WHY="memory PSI full avg10=${avg10} >= 10 at admission"
    status=1
  elif [[ ! "$avail" =~ ^[0-9]+$ ]]; then
    BOX_ROOM_WHY="MemAvailable unavailable at admission"
    status=1
  else
    effective=$((avail - reserve_peak - growth_gap))
    (( effective > 0 )) || effective=0
    if (( effective < floor )); then
      BOX_ROOM_WHY="MemAvailable at admission ${avail}MB reserve ${reserve_peak}MB effective ${effective}MB below admission floor ${floor}MB"
      status=1
    elif (( effective - floor <= reserve_peak )) || luna_memory_psi_rising "${LUNA_PROC_PSI_MEMORY:-/proc/pressure/memory}"; then
      pace_active=1
    fi
  fi
  if (( status == 0 && pace > 0 )) && [[ "$admission_mode" != hotfix && -e "$stamp" ]]; then
    if ! read -r last_at < "$stamp" 2>/dev/null || [[ ! "$last_at" =~ ^[0-9]+$ ]]; then
      printf 'luna: stale host admission pace timestamp unreadable; replacing\n' >&2
    elif (( last_at > now )); then
      printf 'luna: stale host admission pace timestamp is in the future; replacing\n' >&2
    elif (( pace_active == 1 && now - last_at < pace )); then
      BOX_ROOM_WHY="host admission pace $((now - last_at))s elapsed, needs ${pace}s"
      status=1
    fi
  fi
  if (( status == 0 )) && [[ "$admission_mode" != probe && "$admission_mode" != hotfix ]]; then
    tmp="${stamp}.${BASHPID}.tmp"
    if ! printf '%s\n' "$now" > "$tmp" || ! mv -f -- "$tmp" "$stamp"; then
      rm -f -- "$tmp"
      BOX_ROOM_WHY="host admission pace timestamp write failed"
      status=1
    fi
  fi
  flock -u "$fd" || :
  exec {fd}>&-
  return "$status"
}

BOX_ROOM_WHY=""
luna_cpu_slice_has_room() {
  local scope_runs="$1" quota_line="$2" quota period cpu_cap
  local floor_cap fallback_cap cpu_used cpu_est quota_cpus used_display
  read -r quota period <<< "$quota_line"
  cpu_cap=$(slice_cpu_run_cap "$quota_line")
  [[ -n "$cpu_cap" ]] || return 0
  floor_cap=$(slice_cpu_floor_run_cap "$quota_line")
  fallback_cap=$cpu_cap
  if [[ -n "$floor_cap" ]] && (( floor_cap < fallback_cap )); then fallback_cap=$floor_cap; fi
  if cpu_used=$(slice_cpu_used); then
    cpu_est="${WORKER_CPU_PER_RUN_EST:-0.25}"
    [[ "$cpu_est" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] || cpu_est=0.25
    quota_cpus=$(awk -v q="$quota" -v p="$period" 'BEGIN { printf "%.6g", q / p }')
    if (( scope_runs >= floor_cap )) || ! awk -v used="$cpu_used" -v est="$cpu_est" -v quota="$quota" -v period="$period" 'BEGIN { exit !(used + est <= quota / period) }'; then
      used_display=$(awk -v used="$cpu_used" 'BEGIN { printf "%.2f", used }')
      BOX_ROOM_WHY="zf-workers.slice cpu used $used_display/$quota_cpus CPUs, est +$cpu_est per run"
      return 1
    fi
  elif (( scope_runs >= fallback_cap )); then
    BOX_ROOM_WHY="worker scopes $scope_runs/$fallback_cap at zf.slice CPU quota $quota/$period (${WORKER_CPU_PER_RUN:-0.5} CPUs per run)"
    return 1
  fi
}
box_has_room() { # optional waiter age in seconds, then the asking backend (luna|zc); shared by bin/luna, bin/zc, and the priority hold
  local age="${1:-$SECONDS}" backend="${2:-}" shared_cpu="${3:-}" admission_mode="${4:-admit}" slots="${5:-${LUNA_SLOTS:-}}" runs scope_runs avail growth_gap reserved_avail reserve_peak cpu full cap slice peak peak_source quota_line admission_floor slice_shmem_bytes slice_shmem_mb cpu_sample_available=1
  local direct_cpu_value="${LUNA_CPU_BUSY_VALUE:-}"
  BOX_ROOM_WHY=""
  luna_reload_gate_env
  [[ "$age" =~ ^[0-9]+$ ]] || age=0
  if [[ "$admission_mode" != probe && -n "$slots" ]]; then
    if ! luna_cpu_sample_read; then
      if [[ "$shared_cpu" == shared ]] || luna_cpu_sampler_has_waiter "$slots"; then
        luna_cpu_sampler_start "$slots" || :
      fi
    fi
    [[ "$shared_cpu" == shared ]] || LUNA_CPU_BUSY_VALUE="$direct_cpu_value"
  fi
  runs=$(codex_runs)
  scope_runs=$(worker_scope_runs)
  quota_line=$(slice_cpu_max)
  cap=$(luna_run_cap)
  avail="$(host_mem_avail_mb "${LUNA_PROC_MEMINFO:-}")"
  if [[ "$shared_cpu" == shared ]]; then
    if luna_cpu_sample_read; then
      cpu="$LUNA_CPU_BUSY_VALUE"
    else
      cpu_sample_available=0
    fi
  else
    if [[ -z "${LUNA_CPU_BUSY_AT:-}" ]] || (( SECONDS - LUNA_CPU_BUSY_AT >= ${LUNA_CPU_SAMPLE_TTL:-10} )); then
      LUNA_CPU_BUSY_VALUE=$(cpu_busy); LUNA_CPU_BUSY_AT=$SECONDS
    fi
    cpu=$LUNA_CPU_BUSY_VALUE
  fi
  if (( cpu_sample_available == 0 )); then
    BOX_ROOM_WHY="host CPU sample unavailable or stale"
    return 1
  fi
  if (( cpu_sample_available == 1 && cpu < 90 )); then
    luna_oom_floor_ok "$cpu" "$avail" || return 1
    if [[ "${LUNA_PRIORITY:-}" != hotfix ]] && (( runs >= cap )); then
      BOX_ROOM_WHY="runs $runs/$cap at host CPU ${cpu}%"
      return 1
    fi
    if [[ "${LUNA_PRIORITY:-}" != hotfix ]] && ! luna_cpu_slice_has_room "$scope_runs" "$quota_line"; then
      return 1
    fi
    if [[ "${LUNA_PRIORITY:-}" == hotfix ]] || (( cpu < ${LUNA_CPU_TARGET:-90} )); then
      luna_admission_finish 1024 0 0 "$admission_mode" oom "$cpu"
      return $?
    fi
    BOX_ROOM_WHY="host CPU busy ${cpu}/${LUNA_CPU_TARGET:-90}%"
    return 1
  fi
  full="$(host_mem_pressure_pct "${LUNA_PROC_PSI_MEMORY:-}")"
  slice=$(slice_room_mb)
  read -r peak peak_source <<< "$(worker_peak_mb "$backend")"
  luna_admission_peak_mb "$backend" "$peak" "$peak_source" || LUNA_ADMISSION_PEAK_MB=""
  reserve_peak="$LUNA_ADMISSION_PEAK_MB"
  if [[ ! "$avail" =~ ^[0-9]+$ || ! "$peak" =~ ^[1-9][0-9]*$ || ! "$reserve_peak" =~ ^[1-9][0-9]*$ ]]; then
    BOX_ROOM_WHY="MemAvailable, worker peak, or MemoryHigh unavailable"
    return 1
  fi
  growth_gap=$(growth_gap_mb)
  reserved_avail=$((avail - reserve_peak - growth_gap))
  (( reserved_avail > 0 )) || reserved_avail=0
  if [[ -n "$slice" ]] && (( slice < peak )); then
    BOX_ROOM_WHY="worker slice ${slice}MB left under memory.high < ${peak}MB worker peak backend=${backend:--} source=${peak_source:-default}"
    slice_shmem_bytes="$(awk '$1 == "shmem" && $2 ~ /^[0-9]+$/ { print $2; exit }' "$LUNA_WORKER_SLICE_DIR/memory.stat" 2>/dev/null)"
    if [[ "$slice_shmem_bytes" =~ ^[0-9]+$ ]] && (( slice_shmem_bytes > 512 * 1048576 )); then
      slice_shmem_mb=$((slice_shmem_bytes / 1048576))
      BOX_ROOM_WHY+="; slice shmem ${slice_shmem_mb}MB"
    fi
    return 1
  fi
  # Hotfix crosses the run cap and the zf.slice CPU scope cap (ruling hand-resource-hotfix-optimization-general), but keeps
  # the memory floor: slice room above, MemAvailable >= 3072 MB and no full-memory pressure. 11-20: the scope cap came first
  # and held a production hotfix at "worker scopes 4/4" with 6.4 GB free.
  if [[ "${LUNA_PRIORITY:-}" == hotfix ]] && (( reserved_avail >= 3072 && full < 10 )); then
    luna_admission_finish 3072 "$reserve_peak" "$growth_gap" hotfix fixed
    return $?
  fi
  if [[ "${LUNA_PRIORITY:-}" != hotfix ]] && luna_memory_shed_cooldown_active; then return 1; fi
  luna_admission_floor_mb
  admission_floor=$LUNA_ADMISSION_FLOOR_MB
  if [[ "${LUNA_PRIORITY:-}" != hotfix ]] && ! luna_cpu_slice_has_room "$scope_runs" "$quota_line"; then
    return 1
  fi
  if (( runs < ${LUNA_MIN:-2} && reserved_avail >= admission_floor )); then
    luna_admission_finish "$admission_floor" "$reserve_peak" "$growth_gap" "$admission_mode"
    return $?
  fi
  # Aging skips only the CPU target; memory pressure, availability, and the run cap still apply.
  if (( age >= ${LUNA_AGE_ADMIT_SECONDS:-1200} && runs < cap && full < 10 && reserved_avail >= admission_floor )); then
    luna_admission_finish "$admission_floor" "$reserve_peak" "$growth_gap" "$admission_mode"
    return $?
  fi
  if ! (( runs < cap && full < 10 && reserved_avail >= admission_floor )); then
    if (( full >= 10 )); then
      BOX_ROOM_WHY="memory PSI full avg10=${full} >= 10"
    else
      BOX_ROOM_WHY="runs $runs/$cap avail ${avail}MB reserve ${reserve_peak}MB effective ${reserved_avail}MB full $full"
    fi
    return 1
  fi
  if (( cpu < ${LUNA_CPU_TARGET:-90} )); then
    luna_admission_finish "$admission_floor" "$reserve_peak" "$growth_gap" "$admission_mode"
    return $?
  fi
  BOX_ROOM_WHY="runs $runs/$cap avail ${avail}MB reserve ${reserve_peak}MB effective ${reserved_avail}MB full $full cpu ${cpu}/${LUNA_CPU_TARGET:-90}%"
  return 1
}

luna_wait_priority_rank() {
  case "$1" in hotfix) LUNA_WAIT_PRIORITY_RANK=0 ;; opt) LUNA_WAIT_PRIORITY_RANK=1 ;; normal) LUNA_WAIT_PRIORITY_RANK=2 ;; low) LUNA_WAIT_PRIORITY_RANK=3 ;; *) LUNA_WAIT_PRIORITY_RANK=2 ;; esac
}
luna_wait_ticket_time() {
  LUNA_WAIT_TICKET_TIME=0
  read -r LUNA_WAIT_TICKET_TIME < "$1" 2>/dev/null || :
  [[ "$LUNA_WAIT_TICKET_TIME" =~ ^[0-9]+$ ]] || LUNA_WAIT_TICKET_TIME=0
}
luna_wait_ticket_publish() {
  local wait_f="$1" tmp="${1%/*}/.ticket-${1##*/}.$BASHPID"
  if [[ "${ZF_LAUNCH_ORIGIN:-}" == session ]]; then
    printf '%(%s)T\nsession\n' -1 > "$tmp" || return 1
  else
    printf '%(%s)T\n' -1 > "$tmp" || return 1
  fi
  mv -f -- "$tmp" "$wait_f" || { rm -f -- "$tmp"; return 1; }
}
luna_gate_mark_admitted() {
  local marker="$1/gate-wait"
  [[ -f "$marker" ]] || return 0
  printf 'admitted\n' >>"$marker"
}
luna_wait_ticket_origin() {
  local timestamp="" origin=""
  { IFS= read -r timestamp || :; IFS= read -r origin || :; } < "$1"
  [[ "$origin" == session ]] && LUNA_WAIT_TICKET_ORIGIN=session || LUNA_WAIT_TICKET_ORIGIN=factory
}
wait_stale_drop() {
  local slots="$1" f pid
  for f in "$slots"/wait-*; do
    [[ -e "$f" ]] || continue
    pid="${f##*-}"
    { [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; } || rm -f -- "$f"
  done
  for f in "$slots"/.ticket-*; do
    [[ -e "$f" ]] || continue
    pid="${f##*.}"
    { [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; } || rm -f -- "$f"
  done
}
luna_wait_ticket_ahead() {
  local slots="$1" wait_f="$2" priority="$3" own_pid="${2##*-}" own_rank own_time own_origin
  local f key pid ticket_priority ticket_rank ticket_time ticket_origin
  [[ "$own_pid" =~ ^[0-9]+$ ]] || return 1
  luna_wait_ticket_origin "$wait_f"
  own_origin=$LUNA_WAIT_TICKET_ORIGIN
  luna_wait_priority_rank "$priority"
  own_rank=$LUNA_WAIT_PRIORITY_RANK
  luna_wait_ticket_time "$wait_f"
  own_time=$LUNA_WAIT_TICKET_TIME
  for f in "$slots"/wait-*; do
    [[ -e "$f" && "$f" != "$wait_f" ]] || continue
    key="${f##*/}"; pid="${key##*-}"
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || continue
    ticket_priority="${key#wait-}"; ticket_priority="${ticket_priority%-*}"
    luna_wait_priority_rank "$ticket_priority"
    ticket_rank=$LUNA_WAIT_PRIORITY_RANK
    luna_wait_ticket_origin "$f"
    ticket_origin=$LUNA_WAIT_TICKET_ORIGIN
    luna_wait_ticket_time "$f"
    ticket_time=$LUNA_WAIT_TICKET_TIME
    if [[ "$ticket_origin" == session && "$own_origin" != session ]] \
      || { [[ "$ticket_origin" == "$own_origin" ]] \
        && (( ticket_rank < own_rank || (ticket_rank == own_rank && (ticket_time < own_time || (ticket_time == own_time && pid < own_pid))) )); }; then
      LUNA_WAIT_AHEAD="$key"
      return 0
    fi
  done
  return 1
}
luna_room_why_class() {
  local why="$1" ahead="$2" runs cap
  [[ -n "$ahead" ]] && { printf 'fifo\n'; return 0; }
  case "$why" in
    *'admission pace'*) printf 'pace\n'; return 0 ;;
    *CPU*|*cpu*) printf 'cpu\n'; return 0 ;;
  esac
  if [[ "$why" =~ ^runs[[:space:]]+([0-9]+)/([0-9]+) ]]; then
    runs="${BASH_REMATCH[1]}"
    cap="${BASH_REMATCH[2]}"
    if (( runs >= cap )); then printf 'run-cap\n'; else printf 'memory\n'; fi
    return 0
  fi
  case "$why" in
    *memory*|*MemAvailable*|*'worker slice'*|*reserve*|*effective*) printf 'memory\n'; return 0 ;;
  esac
  printf 'memory\n'
}
LUNA_WAIT_LOG_OWNER=""
LUNA_WAIT_LAST_REASON=""
luna_waiter_log_reason() {
  local wait_f="$1" phase="$2" why="$3" event
  if [[ "$LUNA_WAIT_LOG_OWNER" != "$wait_f" ]]; then
    LUNA_WAIT_LOG_OWNER="$wait_f"
    LUNA_WAIT_LAST_REASON=""
  fi
  if [[ "$phase" == ended ]]; then
    if [[ -n "$LUNA_WAIT_LAST_REASON" ]]; then
      printf 'capacity gate wait ended BOX_ROOM_WHY=%s\n' "$LUNA_WAIT_LAST_REASON" >&2
      LUNA_WAIT_LAST_REASON=""
    fi
    return 0
  fi
  [[ -n "$why" && "$why" != "$LUNA_WAIT_LAST_REASON" ]] || return 0
  event=queued
  [[ -z "$LUNA_WAIT_LAST_REASON" ]] || event='wait reason'
  printf 'capacity gate %s BOX_ROOM_WHY=%s\n' "$event" "$why" >&2
  LUNA_WAIT_LAST_REASON="$why"
}
luna_waiter_log_room_reason() {
  local wait_f="$1" why="$2" ahead="$3" logged_why
  if [[ "$why" == 'host CPU '* && "$why" == *' MemAvailable '* && "$why" == *'below OOM floor 1024MB' ]]; then
    logged_why=$why
  else
    logged_why="$(luna_room_why_class "$why" "$ahead")"
  fi
  luna_waiter_log_reason "$wait_f" wait "$logged_why"
}
LUNA_WAIT_AHEAD=""
luna_waiter_has_room() { # publish once, clean stale tickets, respect priority/FIFO, then check capacity
  local slots="$1" wait_f="$2" priority="$3" age="${4:-$SECONDS}" backend="${5:-}" now last scope runs base="${LUNA_WAIT_SECONDS:-15}" maximum="${LUNA_WAIT_MAX_SECONDS:-30}" check_interval
  LUNA_WAIT_AHEAD=""
  [[ -d "$slots" ]] && { [[ -e "$wait_f" ]] || luna_wait_ticket_publish "$wait_f"; } || return 1
  [[ -e "$wait_f" ]] || return 1
  wait_stale_drop "$slots"
  luna_cpu_sampler_ensure "$slots" || :
  if luna_wait_ticket_ahead "$slots" "$wait_f" "$priority"; then
    now=$SECONDS; last="${LUNA_WAIT_LOG_AT:-}"
    if [[ ! "$last" =~ ^[0-9]+$ ]] || (( now - last >= 60 )); then
      printf 'capacity gate yield waiter=%s ahead=%s\n' "${wait_f##*/}" "$LUNA_WAIT_AHEAD" >&2
      LUNA_WAIT_LOG_AT=$now
    fi
    BOX_ROOM_WHY="fifo ahead=$LUNA_WAIT_AHEAD"
    luna_waiter_log_room_reason "$wait_f" "$BOX_ROOM_WHY" "$LUNA_WAIT_AHEAD"
    return 1
  fi
  if [[ "$priority" != hotfix ]] && (( age < ${LUNA_AGE_ADMIT_SECONDS:-1200} )); then
    runs=0
    for scope in "$LUNA_WORKER_SLICE_DIR"/luna-*.scope "$LUNA_WORKER_SLICE_DIR"/zc-*.scope; do
      [[ -d "$scope" ]] || continue
      runs=$((runs + 1))
    done
    if (( runs >= ${LUNA_MIN:-2} )); then
      if ! luna_cpu_sample_read; then
        BOX_ROOM_WHY="host CPU sample unavailable or stale"
        LUNA_WAIT_ROOM_CHECK_AT=""
        luna_waiter_log_room_reason "$wait_f" "$BOX_ROOM_WHY" "$LUNA_WAIT_AHEAD"
        return 1
      fi
      if (( LUNA_CPU_BUSY_VALUE >= ${LUNA_CPU_TARGET:-90} )); then
        BOX_ROOM_WHY="host CPU busy ${LUNA_CPU_BUSY_VALUE}/${LUNA_CPU_TARGET:-90}%"
        LUNA_WAIT_ROOM_CHECK_AT=""
        luna_waiter_log_room_reason "$wait_f" "$BOX_ROOM_WHY" "$LUNA_WAIT_AHEAD"
        return 1
      fi
    fi
  fi
  now=$SECONDS; last="${LUNA_WAIT_ROOM_CHECK_AT:-}"
  [[ "$base" =~ ^[0-9]+$ ]] || base=15
  [[ "$maximum" =~ ^[0-9]+$ ]] || maximum=30
  (( base < 15 )) && base=15
  (( maximum < base )) && maximum=$base
  check_interval=$((maximum + 1))
  if [[ "$last" =~ ^[0-9]+$ ]] && (( now - last < check_interval )); then return 1; fi
  if box_has_room "$age" "$backend" shared admit "$slots"; then
    luna_waiter_log_reason "$wait_f" ended ""
    return 0
  fi
  luna_waiter_log_room_reason "$wait_f" "$BOX_ROOM_WHY" "$LUNA_WAIT_AHEAD"
  [[ "$BOX_ROOM_WHY" == "host CPU sample unavailable or stale" ]] || LUNA_WAIT_ROOM_CHECK_AT=$SECONDS
  return 1
}
luna_wait_backoff() {
  local attempt="${1:-0}" base="${LUNA_WAIT_SECONDS:-15}" maximum="${LUNA_WAIT_MAX_SECONDS:-30}" n
  [[ "$attempt" =~ ^[0-9]+$ ]] || attempt=0
  [[ "$base" =~ ^[0-9]+$ ]] || base=15
  [[ "$maximum" =~ ^[0-9]+$ ]] || maximum=30
  (( base < 15 )) && base=15
  (( maximum < base )) && maximum=$base
  LUNA_WAIT_DELAY=$base
  n=0
  while (( n < attempt && LUNA_WAIT_DELAY < maximum )); do
    LUNA_WAIT_DELAY=$((LUNA_WAIT_DELAY * 2))
    (( LUNA_WAIT_DELAY > maximum )) && LUNA_WAIT_DELAY=$maximum
    n=$((n + 1))
  done
}
luna_waiter_sleep() {
  local slots="$1" delay="$2" fifo="$1/capacity-wake.fifo" fd
  if [[ ! -p "$fifo" ]]; then
    mkfifo "$fifo" 2>/dev/null || [[ -p "$fifo" ]] || return 1
  fi
  exec {fd}<>"$fifo" || return 1
  read -r -t "$delay" -u "$fd" || :
  exec {fd}>&-
}
