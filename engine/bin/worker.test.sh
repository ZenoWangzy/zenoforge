#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

worker_source=$(realpath "${1:-$(dirname "$0")/worker}")
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
real_python3=$(type -P python3)
test_root=$(mktemp -d)
cleanup() {
  local pid_file pid waited
  local -a watched=() alive
  if [[ -s $test_root/health-sleep.pid ]]; then
    pid=$(cat "$test_root/health-sleep.pid" 2>/dev/null || true)
    [[ $pid =~ ^[0-9]+$ ]] && kill -TERM "$pid" 2>/dev/null || true
  fi
  while IFS= read -r pid_file; do
    pid=$(cat "$pid_file" 2>/dev/null || true)
    [[ $pid =~ ^[0-9]+$ ]] || continue
    kill -TERM -- "-$pid" 2>/dev/null || true
    sleep 0.1
    kill -KILL -- "-$pid" 2>/dev/null || true
    watched+=("$pid")
  done < <(find "$test_root" \( -name backend-run.pid -o -name linger.pid \) -type f 2>/dev/null)
  for pid_file in "$test_root"/fake-remote-*/scopes/*.pid; do
    [[ -f $pid_file ]] || continue
    pid=$(cat "$pid_file" 2>/dev/null || true)
    if [[ $pid =~ ^[0-9]+$ ]] && kill -TERM "$pid" 2>/dev/null; then watched+=("$pid"); fi
  done
  mapfile -t -O "${#watched[@]}" watched < <(jobs -p)
  # rm once raced a process still writing under test_root (main runs 44932375273 and 44941210617: every case
  # green, exit 1, "Directory not empty"). Wait for what was signalled and the test's own jobs first; if the
  # retry still loses, name what is left so the next red run names the writer.
  waited=0
  while (( waited < 5 )); do
    alive=()
    for pid in "${watched[@]}"; do kill -0 "$pid" 2>/dev/null && alive+=("$pid"); done
    ((${#alive[@]})) || break
    watched=("${alive[@]}")
    sleep 0.1
    waited=$((waited + 1))
  done
  if ! rm -rf -- "$test_root" "$test_env_root"; then
    sleep 0.2
    if ! rm -rf -- "$test_root" "$test_env_root"; then
      find "$test_root" | head || true
      exit 1
    fi
  fi
}
trap 'cleanup; rm -rf -- "$test_env_root"' EXIT
mkdir -p "$test_root/home" "$test_root/agent-home"
export HOME="$test_root/home" AGENT_HOME="$test_root/agent-home"
export ZF_WORKER_HOST=local
mkdir -p "$test_root/config-root" "$test_root/lib.d"
cp "$script_dir/../config.sh" "$test_root/config.sh" && cp "$script_dir/../task-state.mjs" "$test_root/task-state.mjs" && jq '.forbidden |= map(select(. != "terra")) | del(.allow_roles.terra)' "$script_dir/../model-policy.default.json" > "$test_root/config-root/model-policy.default.json"
cp "$script_dir/../matt-skills.sh" "$script_dir/../proc.sh" "$test_root/"
cp "$script_dir/../lib.d/worker-remote-handoff.sh" "$test_root/lib.d/worker-remote-handoff.sh"
cp "$script_dir/../lib.d/model-policy.sh" "$script_dir/../lib.d/model-routing.sh" \
  "$script_dir/../lib.d/model-policy-restrictions.sh" "$test_root/lib.d/"
cat > "$test_root/thread-budget.sh" <<'EOF'
agent_thread_budget() { :; }
EOF
cat > "$test_root/lib.d/worker-output-cap.sh" <<'EOF'
worker_output_cap_chars() { printf '30000\n'; }
EOF

worker_script=$worker_source
if ! grep -q 'WORKER_SCRATCH_ROOT' "$worker_source"; then
  worker_script="$test_root/worker.compat"
  sed "s|^S=$HOME/src/target-repo/\.scratch; d=|S=\"\$WORKER_SCRATCH_ROOT\"; d=|" "$worker_source" > "$worker_script"
  chmod +x "$worker_script"
fi

make_fake_backends() {
  local bin=$1
  mkdir -p "$bin"; ln -s "$(command -v node)" "$bin/node"
  cat > "$bin/fake-backend" <<'BACKEND'
#!/usr/bin/env bash
set -uo pipefail
backend=${0##*/}
key=$1 cwd=$2 prompt=$3
scratch=${WORKER_SCRATCH_ROOT:?}
d="$scratch/luna/$key"
mkdir -p "$d"
[[ -z ${ZF_TEST_EVENT_LOG:-} ]] || printf '%s\n' backend >> "$ZF_TEST_EVENT_LOG"
if [[ $backend == luna && ${FAKE_REMOTE_LUNA:-0} == 1 ]]; then exec "$REAL_LUNA_SCRIPT" "$@"; fi
if [[ $backend == zc && ${FAKE_REMOTE_ZC:-0} == 1 ]]; then exec "$REAL_ZC_SCRIPT" "$@"; fi
if [[ $backend == zc ]]; then mode=${FAKE_ZC_MODE:-success}; else mode=${FAKE_LUNA_MODE:-success}; fi
if [[ $backend == zc && ${FAKE_REAL_ZC:-0} == 1 ]]; then exec "$REAL_ZC_SCRIPT" "$@"; fi
if [[ $mode == hang_once || $mode == stall_once || $mode == fatal_once || $mode == exit_once ]]; then
  once_file="$d/$backend-$mode-seen"
  if [[ -e $once_file ]]; then mode=success; else touch "$once_file"; mode=${mode%_once}; fi
fi
if [[ $backend == luna ]]; then
  printf '%s\n' "${CODEX_MODEL:-gpt-6-luna}" >> "$d/models"
  cat "$prompt" >> "$d/briefs.full"
  sed '/^Keep temporary files in the clone/d' "$prompt" >> "$d/briefs"
  printf '%s\n' "${4:-}" >> "$d/schemas"
  if [[ ${CODEX_MODEL:-} == gpt-6.1-terra && -f $d/slow-stop-started && ! -f $d/slow-stop-finished ]]; then touch "$d/overlap"; fi
fi
if [[ $mode == capacity && ${CODEX_MODEL:-gpt-6-luna} != "${FAKE_CAPACITY_MODEL:-gpt-6.1-terra}" ]]; then mode=success; fi
if [[ $mode == capacity_fatal ]]; then
  if [[ ${CODEX_MODEL:-gpt-6-luna} == gpt-6.1-terra ]]; then mode=capacity_always; else mode=fatal; fi
fi
if [[ $mode == sequence ]]; then case ${CODEX_MODEL:-gpt-6-luna} in gpt-6-luna) mode=${FAKE_RESULT_LUNA:-success} ;;
  gpt-6.1-terra) mode=${FAKE_RESULT_TERRA:-success} ;; gpt-6.1-sol) mode=${FAKE_RESULT_SOL:-success} ;; esac; fi
if [[ $mode == capacity_once ]]; then if [[ -f $d/attempted-${CODEX_MODEL} ]]; then mode=success; else touch "$d/attempted-${CODEX_MODEL}"; mode=capacity_always; fi; fi
if [[ $mode == builtin_info ]]; then
  printf 'ZCode Built-in missing\n' >> "$d/stderr.log"
  sleep 0.3
  mode=success
fi
if [[ $mode == models_manager_401 ]]; then
  printf 'codex_models_manager: failed to refresh available models: unexpected status 401\n' >> "$d/stderr.log"
  sleep 0.3
  mode=success
fi
if [[ $mode == gate_reload_sha ]]; then
  printf '%s\n' 'luna: gate reloaded from /engine-versions/fa403a916061-9b307288bc7a-88271635b3c4-0c80b782d594/engine/bin/luna-capacity.sh' >> "$d/stderr.log"
  mode=success
fi
if [[ $mode == router_noise ]]; then  # 11-13: a tool error echoing the worker's own patch text is not a quota error
  printf '%s\n' '2026-11-13T23:06:51.939982Z ERROR codex_core::tools::router: error=apply_patch verification failed: Failed to find expected lines' \
    "        if grep -Fq 'API rate limit already exceeded' \"\$log\"; then" '          : > "$rate_limit_signal"  # 429 unauthorized quota exceeded' >> "$d/stderr.log"
  sleep 0.3
  mode=success
fi
if [[ $mode == db_locked* ]]; then
  # 11-21 queue 899: every zcode process shares one sqlite db; a locked turn is transient contention. The stray 429
  # usage line is what made the real verdict fatal, so the retry must ride the same fatal path. db_locked:2 fails twice.
  db_locked_times=${mode#db_locked}; db_locked_times=${db_locked_times#:}
  [[ $db_locked_times =~ ^[0-9]+$ ]] || db_locked_times=1
  db_locked_count=$(($(cat "$scratch/tmp/db-locked-$key.count" 2>/dev/null || echo 0) + 1))
  printf '%s\n' "$db_locked_count" > "$scratch/tmp/db-locked-$key.count"
  if (( db_locked_count <= db_locked_times )); then
    printf '%s\n' '{"type":"turn.failed","error":{"code":"ERR_SQLITE_ERROR","message":"database is locked"}}' > "$d/events.jsonl"
    printf '%s\n' '{"type":"usage","detail":"window 429 of the 5h quota"}' >> "$d/events.jsonl"
    exit 1
  fi
  mode=success
fi
if [[ $mode == workspace_routing_timeout_then_model_failure ]]; then
  timeout_count=$(($(cat "$scratch/tmp/workspace-routing-timeout-$key.count" 2>/dev/null || echo 0) + 1))
  printf '%s\n' "$timeout_count" > "$scratch/tmp/workspace-routing-timeout-$key.count"
  if [[ $timeout_count == 1 ]]; then
    printf '%s\n' \
      '{"type":"error","message":"Reconnecting... 5/5 (workspace routing discovery timed out)"}' \
      '{"type":"error","message":"workspace routing discovery timed out"}' \
      '{"type":"turn.failed","error":{"message":"workspace routing discovery timed out"}}' > "$d/events.jsonl"
  else
    printf '%s\n' '{"type":"turn.failed","error":{"code":"model_not_found","message":"The requested model is not supported"}}' > "$d/events.jsonl"
    printf '1\n' > "$d/rc"
  fi
  exit 1
fi
if [[ $mode == workspace_routing_timeout_once || $mode == workspace_routing_timeout || $mode == workspace_routing_timeout_completed ]]; then
  timeout_count=$(($(cat "$scratch/tmp/workspace-routing-timeout-$key.count" 2>/dev/null || echo 0) + 1))
  printf '%s\n' "$timeout_count" > "$scratch/tmp/workspace-routing-timeout-$key.count"
  printf '%s\n' \
    '{"type":"error","message":"Reconnecting... 5/5 (workspace routing discovery timed out)"}' \
    '{"type":"error","message":"workspace routing discovery timed out"}' \
    '{"type":"turn.failed","error":{"message":"workspace routing discovery timed out"}}' > "$d/events.jsonl"
  if [[ $mode == workspace_routing_timeout_completed ]]; then
    printf '%s\n' '{"type":"item.completed","item":{"type":"reasoning"}}' >> "$d/events.jsonl"
  fi
  if [[ $mode != workspace_routing_timeout_once || $timeout_count == 1 ]]; then exit 1; fi
  mode=success
fi
if [[ $mode == other_turn_failed ]]; then
  printf '%s\n' '{"type":"turn.failed","error":{"message":"another backend error"}}' > "$d/events.jsonl"
  exit 1
fi
if [[ $mode == auth_turn_failed ]]; then
  printf 'codex_models_manager: failed to refresh available models: unexpected status 401\n' >> "$d/stderr.log"
  printf '%s\n' '{"type":"turn.failed","error":{"code":"authentication_error","message":"Authentication failed: token expired (401)"}}' > "$d/events.jsonl"
  exit 1
fi
if [[ $mode == model_not_found || $mode == model_404 || $mode == model_404_turn_failed ]]; then
  if [[ $mode == model_404 ]]; then printf '%s\n' "{\"type\":\"error\",\"status\":404,\"message\":\"Model ${CODEX_MODEL:-gpt-6-luna} not found\"}" > "$d/events.jsonl"; elif [[ $mode == model_404_turn_failed ]]; then printf '%s\n' "{\"type\":\"turn.failed\",\"status\":404,\"message\":\"Model ${CODEX_MODEL:-gpt-6-luna} not supported\"}" > "$d/events.jsonl"; else printf '%s\n' '{"type":"turn.failed","error":{"code":"model_not_found","message":"The requested model is not supported"}}' > "$d/events.jsonl"; fi
  exit 1
fi
[[ $mode == gated ]] && { sleep 7; mode=success; }   # queued at the capacity gate past the stall threshold
[[ $mode == hang || $mode == builtin_noise || $mode == queued || $mode == capacity_gate_wait || $mode == capacity_gate_no_heartbeat || $mode == capacity_gate_stale_heartbeat ]] || echo $$ > "$d/codex.pid"   # real backends write it once past the capacity gate
if [[ $mode == capacity_gate_wait || $mode == capacity_gate_no_heartbeat || $mode == capacity_gate_stale_heartbeat ]]; then
  : > "$d/gate-wait"
  gate_polls=${FAKE_CAPACITY_GATE_POLLS:-40}
  [[ $mode != capacity_gate_stale_heartbeat ]] || gate_polls=100
  for ((i=0; i<gate_polls; i++)); do
    if [[ $mode == capacity_gate_wait || ( $mode == capacity_gate_stale_heartbeat && $i -lt 10 ) ]]; then
      if [[ -n ${ZF_WORKER_GATE_HEARTBEAT_FILE:-} ]]; then
        touch "$ZF_WORKER_GATE_HEARTBEAT_FILE"
        if [[ $mode == capacity_gate_stale_heartbeat && $i == 9 ]]; then
          date +%s%N >> "$d/stale-heartbeat-last-touches"
        fi
      fi
    fi
    sleep 0.1
  done
  if [[ $mode == capacity_gate_stale_heartbeat ]]; then
    while :; do sleep 1; done
  fi
  rm -f -- "$d/gate-wait"
  [[ -z ${ZF_WORKER_GATE_HEARTBEAT_FILE:-} ]] || rm -f -- "$ZF_WORKER_GATE_HEARTBEAT_FILE"
  echo $$ > "$d/codex.pid"
  mode=success
fi
if [[ $mode == gate_wait ]]; then
  for ((i=0; i<${FAKE_GATE_WAIT_POLLS:-40}; i++)); do
    if [[ -n ${ZF_WORKER_GATE_HEARTBEAT_FILE:-} ]]; then
      touch "$ZF_WORKER_GATE_HEARTBEAT_FILE"
      date +%s%N >> "$d/gate-heartbeat-polls"
    fi
    sleep 0.1
  done
  [[ -z ${ZF_WORKER_GATE_HEARTBEAT_FILE:-} ]] || rm -f -- "$ZF_WORKER_GATE_HEARTBEAT_FILE"
  mode=success
fi
if [[ $mode == retry_progress ]]; then
  for i in {1..30}; do
    printf '%s\n' '{"type":"error","message":"Reconnecting... 1/5"}' >> "$d/events.jsonl"
    (( i % 5 != 0 )) || printf '%s\n' '{"type":"item.completed","item":{"type":"reasoning"}}' >> "$d/events.jsonl"
    sleep 0.1
  done
  mode=success
fi
case "$mode" in
  exit_during_health_interval)
    while [[ ! -s ${ZF_TEST_HEALTH_SLEEP_STARTED:-} ]]; do sleep 0.01; done
    exit 23
    ;;
  retry_stall)
    trap 'touch "$d/retry-terminated"; exit 143' TERM
    while :; do
      printf '%s\n' '{"type":"error","message":"Reconnecting... 1/5"}' >> "$d/events.jsonl"
      printf '%s\n' 'Reconnecting... 1/5' 'network still waiting' >> "$d/stderr.log"; sleep 0.1
    done
    ;;
  unsupported)
    printf '%s\n' 'The selected model is not supported when using Codex with a ChatGPT account' >> "$d/stderr.log"; exit 1
    ;;
  unsupported_feature|command_output_error) event='{"type":"turn.failed","error":{"message":"feature not supported when using Codex with a ChatGPT account"}}'; [[ $mode != command_output_error ]] || event='{"type":"item.completed","item":{"type":"command_execution","aggregated_output":"{\"type\":\"error\",\"message\":\"model gpt-6-luna not supported\"}"}}'; printf '%s\n' "$event" > "$d/events.jsonl"; exit 1 ;;
  overload)
    printf '%s\n' '{"type":"error","error":{"code":"overloaded_error","message":"server overloaded"}}' > "$d/events.jsonl"; exit 1
    ;;
  capacity_running) trap 'touch "$d/capacity-terminated"; exit 143' TERM; printf '%s\n' '{"type":"error","message":"Selected model is at capacity"}' > "$d/events.jsonl"; while :; do sleep 0.1; done ;;
  capacity_slow_stop) trap 'sleep 2; touch "$d/slow-stop-finished"; exit 143' TERM; touch "$d/slow-stop-started"; printf '%s\n' '{"type":"error","message":"Selected model is at capacity"}' > "$d/events.jsonl"; while :; do sleep 0.1; done ;;
  hang|builtin_noise)
    : > "$d/events.jsonl"
    printf 'partial from %s\n' "$backend" > "$cwd/.partial-from-$backend"
    bash -c 'trap '\''touch "$1"; exit 143'\'' TERM; touch "$2"; while :; do read -r -t 0.05 _ || true; done' _ "$d/hang-child-terminated" "$d/hang-child-ready" &
    echo $! > "$d/hang-child.pid"
    trap 'touch "$d/hang-terminated"; wait; exit 143' TERM
    while [[ ! -e $d/hang-child-ready ]]; do read -r -t 0.05 _ || true; done
    echo $$ > "$d/codex.pid"
    while :; do
      if [[ $mode == builtin_noise ]]; then
        printf 'ZCode Built-in synced\n' >> "$d/stderr.log"
      else
        printf 'scheduler skipped (not-due)\n' >> "$d/stderr.log"
      fi
      read -r -t 0.05 _ || true
    done
    ;;
  stall)
    trap 'exit 143' TERM
    while :; do read -r -t 0.05 _ || true; done
    ;;
  queued)
    printf 'capacity gate queued BOX_ROOM_WHY=memory\n' >&2
    trap 'exit 143' TERM
    while :; do read -r -t 0.05 _ || true; done
    ;;
  fatal)
    printf 'AI_APICallError: provider request failed (isRetryable: true)\n' >> "$d/stderr.log"
    printf 'AI_APICallError: provider request failed again\n' >> "$d/stderr.log"
    read -r -t 5 _ || true
    exit 1
    ;;
  capacity|capacity_always)
    printf '%s\n' '{"type":"error","message":"Selected model is at capacity"}' > "$d/events.jsonl"
    exit 1
    ;;
  capacity_success)
    printf '{"info":"Selected model is at capacity"}\n' > "$d/events.jsonl"
    exit 0
    ;;
  builtin_fail)
    printf 'ZCode Built-in missing\n' >> "$d/stderr.log"
    exit 1
    ;;
  fatal_quota)
    printf 'AI request failed: insufficient_quota, rate limit exceeded\n' >> "$d/stderr.log"
    read -r -t 5 _ || true
    exit 1
    ;;
  http_403)
    printf 'HTTP 403 Forbidden\n' >> "$d/stderr.log"
    read -r -t 5 _ || true
    exit 1
    ;;
  turn_failed)
    # 10-28 factory-mainfix r1 shape: partial worktree edit, terminal stderr line, turn.failed event, rc=1, no last.md.
    printf 'partial from %s\n' "$backend" > "$cwd/.partial-from-$backend"
    printf 'ZCode Built-in skipped (not-due)\n' >> "$d/stderr.log"
    printf 'Error: Turn execution failed (traceId: f10131b8-1bfa-45ea-8206-15e350355079)\n' >> "$d/stderr.log"
    printf '%s\n' '{"type":"turn.failed","error":{"message":"Turn execution failed"}}' > "$d/events.jsonl"
    exit 1
    ;;
  fail)
    printf 'fake backend task failure\n' > "$d/stderr.log"
    printf '1\n' > "$d/rc"
    exit 1
    ;;
  linger_after_rc)
    printf 'response event\n' > "$d/events.jsonl"
    printf 'success from %s\n' "$backend" > "$d/last.md"
    printf '0\n' > "$d/rc"
    printf '%s\n' "$$" > "$d/linger.pid"
    while :; do sleep 0.1; done
    ;;
  rm_f_refusal)
    printf '%s\n' '{"type":"item.completed","item":{"type":"command_execution","aggregated_output":"exec_command failed: Rejected: rm -f style commands are not permitted"}}' > "$d/events.jsonl"
    printf '%s\n' '{"type":"item.completed","item":{"type":"command_execution","aggregated_output":"exec_command failed: Rejected: rm -f style commands are not permitted"}}' >> "$d/events.jsonl"
    printf 'success from %s\n' "$backend" > "$d/last.md"
    printf '0\n' > "$d/rc"
    exit 0
    ;;
  exit) exit 37 ;;
  success)
    if [[ $backend == luna && -e "$cwd/.partial-from-zc" ]]; then
      printf 'partial preserved\n' > "$cwd/fallback-saw-partial"
    fi
    printf 'response event\n' > "$d/events.jsonl"
    {
      printf 'success from %s\n' "$backend"
      cat "$prompt"
    } > "$d/last.md"
    printf '0\n' > "$d/rc"
    exit 0
    ;;
  *) printf 'unknown fake mode: %s\n' "$mode" >&2; exit 64 ;;
esac
BACKEND
  chmod +x "$bin/fake-backend"
  ln -sf fake-backend "$bin/zc"
  ln -sf fake-backend "$bin/luna"
}
# The worker finds its backends beside itself; the scratch root has no bin/ (10-30 rc=127 on every dispatch).
make_fake_backends "$test_root/bin"
ln -s "$script_dir/../mac-autopilot" "$test_root/mac-autopilot"
cp "$script_dir/worker-remote.py" "$script_dir/worker_remote_login.py" "$script_dir/worker_remote_admission.py" "$test_root/bin/"
cp "$script_dir/worker-pid-namespace" "$script_dir/worker-pid-namespace-init.py" "$test_root/bin/"
cat > "$test_root/bin/unshare" <<'EOF'
#!/usr/bin/env bash
exit 73
EOF
chmod +x "$test_root/bin/unshare"
cp "$script_dir/agent-sandbox-run" "$script_dir/worker-brief.sh" "$test_root/bin/"
chmod +x "$test_root/bin/worker-remote.py"
cp "$worker_script" "$test_root/bin/worker"; worker_script="$test_root/bin/worker"
cp "$script_dir/zc" "$test_root/bin/real-zc"
mkdir -p "$test_root/roi-count-bin"
cat > "$test_root/roi-count-bin/python3" <<EOF
#!/usr/bin/env bash
if [[ \${1:-} == */roi_collect.py && \${2:-} == --finish ]]; then
  printf '%s\\n' "\${3##*/}" >> "$test_root/roi-finish.calls"
fi
exec "$real_python3" "\$@"
EOF
chmod +x "$test_root/roi-count-bin/python3"
cat > "$test_root/bin/luna-capacity.sh" <<'EOF'
box_has_room() { return 0; }
luna_wait_ticket_publish() {
  local wait_f="$1" tmp="${1%/*}/.ticket-${1##*/}.$BASHPID"
  if [[ "${ZF_LAUNCH_ORIGIN:-}" == session ]]; then
    printf '%(%s)T\nsession\n' -1 > "$tmp" || return 1
  else
    printf '%(%s)T\n' -1 > "$tmp" || return 1
  fi
  mv -f -- "$tmp" "$wait_f" || { rm -f -- "$tmp"; return 1; }
}
EOF
cat > "$test_root/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$test_root/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
while (($#)) && [[ $1 != -- ]]; do shift; done
[[ ${1:-} == -- ]] && shift
exec "$@"
EOF
cat > "$test_root/bin/zf-issue-transition" <<'EOF'
#!/usr/bin/env bash
printf 'transition %s\n' "$*" >> "$ZF_TEST_EVENT_LOG"
[[ ${ZF_TEST_TRANSITION_FAIL:-0} != 1 ]] && exit 0
printf '%s\n' 'issue_transition: refused tracker parent #6039 -> active state ready-for-agent' >&2
exit 1
EOF
chmod +x "$test_root/bin/systemctl" "$test_root/bin/systemd-run"
chmod +x "$test_root/bin/zf-issue-transition"
cat > "$test_root/bin/zf-stop" <<'EOF'
#!/usr/bin/env bash
exec bash "$ZF_TEST_WORKER_STOP_SCRIPT" "$@"
EOF
chmod +x "$test_root/bin/zf-stop"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_file_contains() { grep -Fq -- "$2" "$1" || fail "expected '$2' in $1"; }
init_worker_repo() {
  git -C "$1" init -q
  git -C "$1" remote get-url origin >/dev/null 2>&1 ||
    git -C "$1" remote add origin https://github.com/team/worker-tests.git
  git -C "$1" config url."$1".insteadOf https://github.com/team/worker-tests.git
}

run_case() {
  local name=$1 expected_rc=$2 zc_mode=$3 luna_mode=$4 stall_seconds=$5 timeout_seconds=$6
  local initial_backend=${7-zc}
  local initial_model=${8:-gpt-6-luna} history=${10:-}
  local gate_queue_seconds=${12:-}
  local zc_available=${13:-yes}
  local breaker=${14:-}
  local pick_load=${15:-} factory=${16:-no} pick_prefix=''
  local -a queue_override=() zcode_override=() backend_override=() factory_override=()
  [[ -z $gate_queue_seconds ]] || queue_override=(WORKER_GATE_QUEUE_SECONDS="$gate_queue_seconds")
  local root="$test_root/$name/.scratch" wt="$test_root/$name/worktree" prompt="$test_root/$name/brief.md" state_root="$test_root/$name/factory-state"
  local agent_home="$test_root/$name/agent-home" home="$test_root/$name/home" hold=${11:-}
  local key=${9:-test-$name} d rc schema=''
  if [[ $initial_backend == auto ]]; then backend_override=(-u WORKER_BACKEND); else backend_override=(WORKER_BACKEND="$initial_backend"); fi
  if [[ $factory == yes ]]; then
    root="$state_root/hosts/host-one/scratch"
    factory_override=(ZF_FACTORY_NAME=alpha ZF_FACTORY_CONFIG_FILE="$agent_home/factories.json" ZF_HOST_ID=host-one ZF_FACTORY_WORKER=1 ZF_REPO=ZenoWangzy/zenoforge)
  elif [[ $factory == legacy ]]; then
    factory_override=(ZF_FACTORY_WORKER=1)
  fi
  mkdir -p "$root/tmp" "$root/luna" "$wt" "$agent_home" "$home"
  if [[ $factory == yes ]]; then
    jq -n --arg state "$state_root" \
      '{schema_version:1,factories:[{name:"alpha",target_repository:"team/worker-tests",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"stable",state_root:$state,control_record:($state+"/PAUSE")}]}' \
      > "$agent_home/factories.json"
  fi
  if [[ $zc_available == yes ]]; then
    mkdir -p "$root/zc-src/bin"
    printf '#!/bin/sh\nexit 0\n' > "$root/zc-src/bin/zcode"
    chmod +x "$root/zc-src/bin/zcode"
    zcode_override=(ZF_ZCODE_BIN="$root/zc-src/bin/zcode")
  fi
  if [[ $hold == active ]]; then
    printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$agent_home/zcode-exhausted-until"
  elif [[ $hold == luna ]]; then
    printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$agent_home/codex-exhausted-until"
  fi
  [[ -z $breaker ]] || touch "$root/tmp/${breaker}-breaker"
  case "$pick_load" in
    luna-heavy)
      for load in 1 2 3; do mkdir -p "$root/luna/load-luna-$load"; printf 'luna\n' > "$root/luna/load-luna-$load/backend"; done
      ;;
    zc-last)
      pick_prefix=''
      [[ $factory != yes ]] || pick_prefix=alpha-
      printf 'zc\n' > "$root/tmp/${pick_prefix}worker-last"
      ;;
  esac
  if [[ $factory == yes ]]; then
    git -C "$wt" init -q
    git -C "$wt" remote add origin https://github.com/team/worker-tests.git
  else
    init_worker_repo "$wt"
  fi
  git -C "$wt" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
  printf 'same brief for both backends\n' > "$prompt"
  if [[ $name == capacity ]]; then
    schema="$test_root/$name/schema.json"
    printf '{"type":"object"}\n' > "$schema"
  fi
  d="$root/luna/$key"
  mkdir -p "$d"
  [[ -z $history ]] || printf '%s\n' "$history" > "$root/luna/rounds.log"

  if timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-$timeout_seconds}" \
    env -u WORKER_GATE_QUEUE_SECONDS -u ZF_ZCODE_BIN -u ZCODE_BIN "${backend_override[@]}" HOME="$home" AGENT_HOME="$agent_home" \
      ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" PATH="$test_root/bin:/usr/bin:/bin" \
      CODEX_MODEL="$initial_model" WORKER_SCRATCH_ROOT="$root" "${factory_override[@]}" \
      WORKER_STALL_SECONDS="$stall_seconds" WORKER_HEALTH_INTERVAL_SECONDS=0.05 "${zcode_override[@]}" \
      FAKE_ZC_MODE="$zc_mode" FAKE_LUNA_MODE="$luna_mode" "${queue_override[@]}" \
      bash "$worker_script" "$key" "$wt" "$prompt" "$schema" > "$test_root/$name.stdout" 2> "$test_root/$name.stderr"; then
    rc=0
  else
    rc=$?
  fi
  if [[ $rc != "$expected_rc" ]]; then
    fail "$name returned rc=$rc, expected rc=$expected_rc; stderr=$(head -c 1000 "$test_root/$name.stderr" | tr '\n' ' '); failover=$(cat "$d/failover" 2>/dev/null || true); backend=$(cat "$d/backend" 2>/dev/null || true); codex_pid=$(cat "$d/codex.pid" 2>/dev/null || true); backend_run_pid=$(cat "$d/backend-run.pid" 2>/dev/null || true); child_ready=$([[ -e $d/hang-child-ready ]] && echo yes || echo no); stderr_tail=$(tail -n 3 "$d/stderr.log" 2>/dev/null | tr '\n' ' '); wrapper_stderr=$(tail -n 3 "$d/backend-run.stderr.log" 2>/dev/null | tr '\n' ' ') gate_polls=$(wc -l < "$d/gate-heartbeat-polls" 2>/dev/null || echo 0) gate_last_touch=$(tail -n 1 "$d/gate-heartbeat-polls" 2>/dev/null || true)"
  fi
  CASE_DIR=$d
}

run_prompt_case() {
  local name=$1 prompt=$2 home=$3 expected_rc=$4 cwd=${5:-$test_root} gh_fail=${6:-0}
  local root="$test_root/$name/.scratch" agent_home="$test_root/$name/agent-home" rc=0
  local scratch_root=${7:-$root}
  local event_log="$test_root/$name.events"
  mkdir -p "$scratch_root/tmp" "$home" "$agent_home"
  init_worker_repo "$home"
  init_worker_repo "$cwd"
  if timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-30}" \
    env HOME="$home" AGENT_HOME="$agent_home" CODEX_MODEL=gpt-6-luna \
      WORKER_SCRATCH_ROOT="$scratch_root" WORKER_BACKEND=luna \
      WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
      PATH="$test_root/bin:$PATH" ZF_TEST_EVENT_LOG="$event_log" ZF_TEST_TRANSITION_FAIL="$gh_fail" \
      FAKE_ZC_MODE=success FAKE_LUNA_MODE=success \
      bash "$worker_script" "$name" "$cwd" "$prompt" \
      > "$test_root/$name.stdout" 2> "$test_root/$name.stderr"; then
    rc=0
  else
    rc=$?
  fi
  [[ $rc == "$expected_rc" ]] || fail "$name returned rc=$rc, expected rc=$expected_rc (details: $test_root/$name.stderr)"
}

run_auto_pick() {
  local name=$1 root=$2 wt=$3 prompt=$4 home=$5 agent_home=$6 rc
  local path=${7:-$test_root/bin:/usr/bin:/bin} run_real_zc=${8:-0} zcode_bin=${9:-}
  local -a zcode_override=()
  [[ -z $zcode_bin ]] || zcode_override=(ZF_ZCODE_BIN="$zcode_bin")
  if timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-30}" \
    env -u WORKER_BACKEND -u WORKER_GATE_QUEUE_SECONDS -u ZF_ZCODE_BIN -u ZCODE_BIN \
      HOME="$home" AGENT_HOME="$agent_home" ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" \
      PATH="$path" FAKE_REAL_ZC="$run_real_zc" REAL_ZC_SCRIPT="$test_root/bin/real-zc" \
      ZCODE_STUB_RAN="$test_root/$name.zcode-ran" \
      ZCODE_PROBE_LOG="$test_root/$name.probe-log" "${zcode_override[@]}" \
      WORKER_SCRATCH_ROOT="$root" WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
      FAKE_ZC_MODE=success FAKE_LUNA_MODE=success \
      bash "$worker_script" "$name" "$wt" "$prompt" \
      > "$test_root/$name.stdout" 2> "$test_root/$name.stderr"; then
    :
  else
    rc=$?
    fail "$name returned rc=$rc, expected rc=0: stderr=$(cat "$test_root/$name.stderr" 2>/dev/null || true) placement=$(cat "$root/luna/$name/placement.log" 2>/dev/null || true) backend=$(cat "$root/luna/$name/backend" 2>/dev/null || true) attempt=$(cat "$root/luna/$name/attempt-backend" 2>/dev/null || true) run_rc=$(cat "$root/luna/$name/rc" 2>/dev/null || true)"
  fi
}

run_case luna-rc-before-wrapper-exit 0 success linger_after_rc 8 5 luna
linger_pid="$(cat "$CASE_DIR/linger.pid")"
kill -0 "$linger_pid" 2>/dev/null || fail 'the late Luna wrapper did not survive worker rc handling'
kill -TERM -- "-$linger_pid" 2>/dev/null || kill -TERM "$linger_pid" 2>/dev/null || :
for _ in {1..50}; do kill -0 "$linger_pid" 2>/dev/null || break; sleep 0.02; done
kill -KILL -- "-$linger_pid" 2>/dev/null || kill -KILL "$linger_pid" 2>/dev/null || :
printf 'PASS worker reads Luna rc without waiting for the wrapper cleanup\n'

auto_root="$test_root/auto-missing-zc/.scratch"
auto_home="$test_root/auto-missing-zc/home"
auto_agent_home="$test_root/auto-missing-zc/agent-home"
auto_worktree="$test_root/auto-missing-zc/worktree"
auto_prompt="$test_root/auto-missing-zc/brief.md"
mkdir -p "$auto_root/tmp" "$auto_root/luna" "$auto_home" "$auto_agent_home" "$auto_worktree"
init_worker_repo "$auto_worktree"
git -C "$auto_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'same brief for both backends\n' > "$auto_prompt"
[[ ! -e "$auto_root/zc-src" && ! -e "$auto_agent_home/zcode-exhausted-until" &&
   ! -e "$auto_root/tmp/zc-breaker" && ! -e "$auto_root/tmp/luna-breaker" ]] || fail 'missing zc fixture has a zc install, hold marker, or breaker file'
missing_zc_picks=''
for pick in 1 2 3 4; do
  name="auto-missing-zc-$pick"
  run_auto_pick "$name" "$auto_root" "$auto_worktree" "$auto_prompt" "$auto_home" "$auto_agent_home" \
    "$test_root/roi-count-bin:$test_root/bin:/usr/bin:/bin"
  picked=$(cat "$auto_root/luna/$name/backend")
  missing_zc_picks+="${missing_zc_picks:+,}$picked"
done
[[ $missing_zc_picks == luna,luna,luna,luna ]] || fail "automatic picks chose $missing_zc_picks with zcode missing; expected luna every time"
roi_finish_calls=$(wc -l < "$test_root/roi-finish.calls")
roi_finish_runs=$(sort "$test_root/roi-finish.calls" | uniq | wc -l)
[[ $roi_finish_calls == 4 && $roi_finish_runs == 4 ]] \
  || fail "automatic worker ROI finish calls were $roi_finish_calls total across $roi_finish_runs runs, expected one each for 4 runs"
for pick in 1 2 3 4; do
  name="auto-missing-zc-$pick"
  [[ ! -s "$test_root/$name.stderr" ]] || fail "$name printed an unexpected backend-selection warning"
done
printf 'PASS automatic picks use luna without probing zcode\n'

run_case factory-explicit-zc 0 success success 8 30 zc gpt-6-luna '' '' '' '' yes '' '' yes
[[ $(cat "$CASE_DIR/backend") == luna && $(cat "$CASE_DIR/attempt-backend") == luna ]] || fail 'factory worker honored an explicit zc backend'
printf 'PASS factory worker rejects an explicit zc backend\n'
run_case legacy-factory-explicit-zc 0 success success 8 30 zc gpt-6-luna '' '' '' '' yes '' '' legacy
[[ $(cat "$CASE_DIR/backend") == luna && $(cat "$CASE_DIR/attempt-backend") == luna ]] || fail 'legacy factory worker honored an explicit zc backend'
printf 'PASS legacy factory worker rejects an explicit zc backend\n'
run_case factory-open-luna-breaker 0 success success 8 30 auto gpt-6-luna '' '' '' '' yes luna '' yes
[[ $(cat "$CASE_DIR/backend") == luna && $(cat "$CASE_DIR/attempt-backend") == luna ]] || fail 'factory worker selected zc when the luna breaker was open'
printf 'PASS an open luna breaker does not select zcode for a factory worker\n'

run_case factory-auto-luna-heavy 0 success success 8 30 auto gpt-6-luna '' '' '' '' yes '' luna-heavy yes
[[ $(cat "$CASE_DIR/backend") == luna ]] || fail 'factory load balancing selected zc when luna had more in-flight workers'
run_case factory-auto-zc-last 0 success success 8 30 auto gpt-6-luna '' '' '' '' yes '' zc-last yes
[[ $(cat "$CASE_DIR/backend") == luna ]] || fail 'factory tie-breaking selected zc after the previous zc pick'
printf 'PASS factory load balancing never selects zcode\n'

stub_root="$test_root/auto-stub-zc/.scratch"
mkdir -p "$stub_root/zc-src/bin" "$stub_root/tmp" "$stub_root/luna"
cat > "$stub_root/zc-src/bin/zcode" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == --version ]]; then printf 'probe\n' >> "$ZCODE_PROBE_LOG"; exit 0; fi
exit 0
EOF
chmod +x "$stub_root/zc-src/bin/zcode"
run_auto_pick auto-stub-zc "$stub_root" "$auto_worktree" "$auto_prompt" "$auto_home" "$auto_agent_home" \
  "$test_root/bin:/usr/bin:/bin" 0 "$stub_root/zc-src/bin/zcode"
[[ $(cat "$stub_root/luna/auto-stub-zc/backend") == luna &&
   $(cat "$stub_root/luna/auto-stub-zc/attempt-backend") == luna ]] || fail 'automatic pick did not choose luna with zcode available'
run_auto_pick auto-stub-zc "$stub_root" "$auto_worktree" "$auto_prompt" "$auto_home" "$auto_agent_home" \
  "$test_root/bin:/usr/bin:/bin" 0 "$stub_root/zc-src/bin/zcode"
[[ ! -e "$test_root/auto-stub-zc.probe-log" && ! -e "$test_root/auto-stub-zc.zcode-ran" ]] || fail 'automatic pick probed or ran zcode'
printf 'PASS automatic pick uses luna when zcode is available\n'

shim_root="$test_root/auto-shim-missing-target"
shim_worker_root="$shim_root/.scratch"
shim_home="$shim_root/home"
shim_agent_home="$shim_root/agent-home"
mkdir -p "$shim_worker_root/tmp" "$shim_worker_root/luna" "$shim_home" "$shim_agent_home" "$shim_root/bin"
cat > "$shim_root/bin/zcode" <<EOF
#!/bin/sh
printf 'probe\\n' >> "\$ZCODE_PROBE_LOG"
exec "$shim_root/missing-target" "\$@"
EOF
chmod +x "$shim_root/bin/zcode"
run_auto_pick auto-shim-missing-target "$shim_worker_root" "$auto_worktree" "$auto_prompt" "$shim_home" "$shim_agent_home" \
  "$test_root/bin:/usr/bin:/bin" 0 "$shim_root/bin/zcode"
[[ $(cat "$shim_worker_root/luna/auto-shim-missing-target/backend") == luna &&
   $(cat "$shim_worker_root/luna/auto-shim-missing-target/rc") == 0 ]] || fail 'missing-target shim did not fall back to luna successfully'
[[ ! -s "$test_root/auto-shim-missing-target.stderr" ]] || fail 'automatic selection printed a zcode probe warning'
run_auto_pick auto-shim-missing-target "$shim_worker_root" "$auto_worktree" "$auto_prompt" "$shim_home" "$shim_agent_home" \
  "$test_root/bin:/usr/bin:/bin" 0 "$shim_root/bin/zcode"
[[ ! -e "$test_root/auto-shim-missing-target.probe-log" ]] || fail 'automatic selection probed the missing-target shim'
[[ ! -e "$shim_agent_home/logs/head-watch.alerts" ]] || fail 'automatic selection raised an unused zcode alert'
printf 'PASS automatic selection ignores an unavailable zcode shim\n'

# 11-21 queue 884: a cached failed probe must not stand for the whole boot after zcode is reinstalled.
stale_case="$test_root/zc-stale-cache"
stale_root="$stale_case/.scratch"; stale_wt="$stale_case/worktree"; stale_prompt="$stale_case/brief.md"
stale_home="$stale_case/home"; stale_agent_home="$stale_case/agent-home"
stale_zcode="$stale_root/zc-src/bin/zcode"; stale_probe_log="$test_root/zc-stale-cache.probe-log"
stale_cache="$stale_root/tmp/zc-runnable"; stale_alerts="$stale_agent_home/logs/head-watch.alerts"
mkdir -p "$stale_root/tmp" "$stale_root/luna" "$stale_root/zc-src/bin" "$stale_home" "$stale_agent_home" "$stale_wt"
init_worker_repo "$stale_wt"
git -C "$stale_wt" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'stale cache brief\n' > "$stale_prompt"
write_stale_zcode() {  # $1 = the --version probe's exit code, $2 = stub path (default $stale_zcode); rewriting refreshes the mtime
  local exe=${2:-$stale_zcode}
  cat > "$exe" <<EOF
#!/usr/bin/env bash
if [[ \${1:-} == --version ]]; then printf 'probe\n' >> "\$ZCODE_PROBE_LOG"; exit $1; fi
exit 0
EOF
  chmod +x "$exe"
}
run_explicit_zc() {
  local name=$1 zcode_bin=${2:-$stale_zcode}
  timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-30}" \
    env -u WORKER_GATE_QUEUE_SECONDS -u ZCODE_BIN HOME="$stale_home" AGENT_HOME="$stale_agent_home" \
      ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" PATH="$test_root/bin:/usr/bin:/bin" \
      CODEX_MODEL=gpt-6-luna WORKER_SCRATCH_ROOT="$stale_root" WORKER_BACKEND=zc \
      ZF_ZCODE_BIN="$zcode_bin" ZCODE_PROBE_LOG="$stale_probe_log" \
      WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
      FAKE_ZC_MODE=success FAKE_LUNA_MODE=success \
      bash "$worker_script" "$name" "$stale_wt" "$stale_prompt" \
      > "$test_root/$name.stdout" 2> "$test_root/$name.stderr" || fail "$name returned nonzero (details: $test_root/$name.stderr)"
}
write_stale_zcode 127
run_explicit_zc zc-stale-reroute
stale_d="$stale_root/luna/zc-stale-reroute"
[[ $(cat "$stale_d/backend") == luna ]] || fail 'broken zcode did not reroute an explicit zc run to luna'
[[ $(wc -l < "$stale_probe_log") == 1 ]] || fail 'the first failing run did not probe exactly once'
[[ $(wc -l < "$test_root/zc-stale-reroute.stderr") == 1 ]] || fail 'explicit reroute printed more than one stderr line'
assert_file_contains "$test_root/zc-stale-reroute.stderr" "worker: zcode executable not runnable: $stale_zcode (probe rc=127); using luna instead of zc"
assert_file_contains "$stale_d/placement.log" "backend=zc rerouted to luna; reason=zcode executable not runnable: $stale_zcode (probe rc=127)"
[[ $(grep -c 'WORKER-ZCODE-UNRUNNABLE' "$stale_alerts") == 1 ]] || fail 'the first failing probe did not alert exactly once'
printf 'PASS explicit zc reroute records the reason in the run directory and alerts once\n'

touch "$stale_cache"  # keep the young failure under the 300 s expiry bound even if the runner stalls between runs
run_explicit_zc zc-stale-fresh
[[ $(cat "$stale_root/luna/zc-stale-fresh/backend") == luna ]] || fail 'a young cached failure did not keep routing to luna'
[[ $(wc -l < "$stale_probe_log") == 1 ]] || fail 'a young cached failure was probed again'
[[ $(grep -c 'WORKER-ZCODE-UNRUNNABLE' "$stale_alerts") == 1 ]] || fail 'a young cached failure wrote another alert'
printf 'PASS a fresh cached failure stands while the executable is unchanged\n'

touch -d '1 hour ago' "$stale_cache"; touch "$stale_zcode"  # the failure predates a change to the executable
run_explicit_zc zc-stale-refail
[[ $(cat "$stale_root/luna/zc-stale-refail/backend") == luna ]] || fail 'a still-broken changed executable did not reroute to luna'
[[ $(wc -l < "$stale_probe_log") == 2 ]] || fail 'an expired cached failure was not probed exactly once more'
[[ $(grep -c 'WORKER-ZCODE-UNRUNNABLE' "$stale_alerts") == 1 ]] || fail 'a failing probe twice in one boot wrote a second alert'
printf 'PASS an expired failure is probed again and still alerts only once per boot\n'

write_stale_zcode 0; touch -d '1 hour ago' "$stale_cache"  # reinstalled and working: the failure predates it
run_explicit_zc zc-stale-reinstalled
[[ $(cat "$stale_root/luna/zc-stale-reinstalled/backend") == zc &&
   $(cat "$stale_root/luna/zc-stale-reinstalled/attempt-backend") == zc ]] || fail 'a reinstalled working zcode was not probed again after the cached failure'
[[ $(wc -l < "$stale_probe_log") == 3 ]] || fail 'the reinstalled executable was not probed exactly once more'
printf 'PASS a cached failure expires when the executable is newer than the probe\n'

run_explicit_zc zc-stale-success-cached
[[ $(cat "$stale_root/luna/zc-stale-success-cached/backend") == zc ]] || fail 'a cached successful probe did not keep zc'
[[ $(wc -l < "$stale_probe_log") == 3 ]] || fail 'a cached successful probe was repeated in the same boot'
printf 'PASS a cached successful probe is not repeated in the same boot\n'

# Round 2: a package unpack can keep the archive's mtimes, so a reinstall can leave the executable older than the cached
# failure; a failure older than 300 s must expire even then. Second stub path: the first path's success cache stands for
# the whole boot, so a fresh failure needs a different argv key.
stale_zcode2="$stale_root/zc-src/bin/zcode2"
write_stale_zcode 127 "$stale_zcode2"
run_explicit_zc zc-stale-unpack-failure "$stale_zcode2"
[[ $(cat "$stale_root/luna/zc-stale-unpack-failure/backend") == luna ]] || fail 'the fresh second-path failure did not route to luna'
[[ $(wc -l < "$stale_probe_log") == 4 ]] || fail 'the second-path failing run did not probe exactly once'
[[ $(grep -c 'WORKER-ZCODE-UNRUNNABLE' "$stale_alerts") == 1 ]] || fail 'the second-path failing probe wrote another alert in the same boot'
write_stale_zcode 0 "$stale_zcode2"; touch -d '2 hours ago' "$stale_zcode2"; touch -d '1 hour ago' "$stale_cache"
run_explicit_zc zc-stale-unpack-retry "$stale_zcode2"
[[ $(cat "$stale_root/luna/zc-stale-unpack-retry/backend") == zc &&
   $(cat "$stale_root/luna/zc-stale-unpack-retry/attempt-backend") == zc ]] ||
  fail 'a failure older than 300 s with an executable older than the cache did not expire'
[[ $(wc -l < "$stale_probe_log") == 5 ]] || fail 'the time-expired cached failure was not probed exactly once more'
printf 'PASS a cached failure older than 300 s expires even when the executable is older than the cache\n'

path_root="$test_root/auto-path-zc/.scratch"
path_zcode_bin="$test_root/auto-path-zcode-bin"
mkdir -p "$path_root/tmp" "$path_root/luna" "$path_zcode_bin"
cat > "$path_zcode_bin/zcode" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == --version ]]; then printf 'probe\n' >> "$ZCODE_PROBE_LOG"; exit 0; fi
touch "$ZCODE_STUB_RAN"
printf '%s\n' '{"type":"result","response":"PATH zcode stub ran"}'
EOF
chmod +x "$path_zcode_bin/zcode"
[[ ! -e "$path_root/zc-src" ]] || fail 'PATH zcode fixture unexpectedly has a zc-src bundle'
run_auto_pick auto-path-zc "$path_root" "$auto_worktree" "$auto_prompt" "$auto_home" "$auto_agent_home" \
  "$test_root/bin:$path_root/bin:$path_zcode_bin:/usr/bin:/bin" 1
[[ $(cat "$path_root/luna/auto-path-zc/backend") == luna &&
   $(cat "$path_root/luna/auto-path-zc/attempt-backend") == luna ]] || fail 'automatic pick did not use luna with PATH zcode available'
[[ ! -f "$test_root/auto-path-zc.zcode-ran" ]] || fail 'automatic pick ran the PATH zcode stub'
printf 'PASS automatic pick ignores PATH zcode and uses luna\n'

run_case explicit-zc-hold 0 success success 8 4 zc gpt-6-luna '' '' active
[[ $(cat "$CASE_DIR/backend") == luna && $(cat "$CASE_DIR/attempt-backend") == luna ]] || fail 'explicit zc ignored the active quota hold'
[[ $(wc -l < "$test_root/explicit-zc-hold.stderr") == 1 ]] || fail 'explicit zc hold did not write exactly one stderr line'
[[ $(cat "$test_root/explicit-zc-hold.stderr") == 'worker: zcode quota hold active; using luna instead of zc' ]] || fail 'explicit zc hold wrote the wrong stderr line'
printf 'PASS explicit zc uses luna during the quota hold\n'

run_case luna-no-progress-relaunch 0 success stall_once 2 15 luna
no_progress_dir=$CASE_DIR
[[ $(cat "$no_progress_dir/backend") == luna && $(cat "$no_progress_dir/attempt-backend") == luna ]] || fail 'luna no-progress retry changed backend'
[[ $(wc -l < "$no_progress_dir/models") == 2 ]] || fail 'luna no-progress did not start one fresh luna session'
[[ $(sed -n '1p' "$no_progress_dir/models") == "$(sed -n '2p' "$no_progress_dir/models")" ]] || fail 'luna no-progress changed models during the one-session retry'
assert_file_contains "$no_progress_dir/failover" 'backend=luna failed; next=luna; reason=no progress for'
[[ ! -e "$test_root/luna-no-progress-relaunch/.scratch/tmp/zc-breaker" ]] || fail 'luna no-progress opened the zc breaker'
printf 'PASS luna no-progress relaunches luna once without zcode\n'

run_case luna-nonzero-exit 37 success exit 8 30 luna
nonzero_retry_dir=$CASE_DIR
[[ $(cat "$nonzero_retry_dir/backend") == luna && $(wc -l < "$nonzero_retry_dir/models") == 1 && $(cat "$nonzero_retry_dir/rc") == 37 ]] || fail 'an unclassified Luna exit did not keep its rc without relaunching'
[[ ! -e "$nonzero_retry_dir/failover" ]] || fail 'an unclassified Luna exit opened the retry path'
printf 'PASS an unclassified Luna exit keeps its rc without relaunching\n'

export WORKER_BACKEND_UNREACHABLE_BACKOFF_SECONDS=0
run_case backend-unreachable-retry 0 success workspace_routing_timeout_once 8 30 luna
unreachable_retry_dir=$CASE_DIR
[[ $(cat "$unreachable_retry_dir/backend") == luna && $(wc -l < "$unreachable_retry_dir/models") == 2 ]] || fail 'workspace routing timeout did not retry the same Luna backend once'
assert_file_contains "$unreachable_retry_dir"/events.luna.*.jsonl 'workspace routing discovery timed out'
printf 'PASS workspace routing timeout retries Luna and then succeeds\n'

run_case backend-unreachable-exhausted 75 success workspace_routing_timeout 8 30 luna
unreachable_exhausted_dir=$CASE_DIR
[[ $(cat "$unreachable_exhausted_dir/backend") == luna && $(wc -l < "$unreachable_exhausted_dir/models") == 6 ]] || fail 'workspace routing timeout did not stop after five retries on Luna'
[[ $(cat "$unreachable_exhausted_dir/rc") == 75 && $(wc -l < "$unreachable_exhausted_dir/rc") == 1 ]] || fail 'workspace routing timeout rc file did not contain only 75'
assert_file_contains "$unreachable_exhausted_dir/worker-end.log" 'BACKEND-UNREACHABLE key=test-backend-unreachable-exhausted rc=75'
assert_file_contains "$unreachable_exhausted_dir/worker-end.log" 'reason=workspace routing discovery timed out after five retries'
assert_file_contains "$unreachable_exhausted_dir/failover" 'rc=75 reason=BACKEND-UNREACHABLE:'
printf 'PASS exhausted workspace routing retries end as BACKEND-UNREACHABLE\n'

term_backoff_root="$test_root/backend-unreachable-term"
term_backoff_scratch="$term_backoff_root/.scratch"
term_backoff_worktree="$term_backoff_root/worktree"
term_backoff_prompt="$term_backoff_root/brief.md"
term_backoff_key=backend-unreachable-term
term_backoff_bin="$term_backoff_root/bin"
term_backoff_sleep_pid_file="$term_backoff_root/backoff-sleep.pid"
mkdir -p "$term_backoff_scratch/luna/$term_backoff_key" "$term_backoff_scratch/tmp" "$term_backoff_worktree" "$term_backoff_bin"
init_worker_repo "$term_backoff_worktree"
git -C "$term_backoff_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'stop during backend outage backoff\n' > "$term_backoff_prompt"
cat > "$term_backoff_bin/sleep" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} =~ ^[0-9]+$ ]]; then printf '%s\n' "$$" > "$ZF_TEST_BACKOFF_SLEEP_PID"; fi
exec /usr/bin/sleep "$@"
EOF
chmod +x "$term_backoff_bin/sleep"
setsid env -u ZF_ZCODE_BIN -u ZCODE_BIN \
  HOME="$test_root/home" AGENT_HOME="$test_root/agent-home" \
  ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" \
  PATH="$term_backoff_bin:$test_root/bin:/usr/bin:/bin" \
  WORKER_SCRATCH_ROOT="$term_backoff_scratch" WORKER_BACKEND=luna \
  WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  WORKER_BACKEND_UNREACHABLE_BACKOFF_SECONDS=60 ZF_TEST_BACKOFF_SLEEP_PID="$term_backoff_sleep_pid_file" \
  FAKE_LUNA_MODE=workspace_routing_timeout FAKE_ZC_MODE=success \
  bash "$worker_script" "$term_backoff_key" "$term_backoff_worktree" "$term_backoff_prompt" \
  > "$term_backoff_root.stdout" 2> "$term_backoff_root.stderr" &
term_backoff_worker_pid=$!
term_backoff_deadline=$((SECONDS + 15))
until [[ -s $term_backoff_sleep_pid_file ]] || (( SECONDS >= term_backoff_deadline )) || ! kill -0 "$term_backoff_worker_pid" 2>/dev/null; do
  sleep 0.02
done
[[ -s $term_backoff_sleep_pid_file ]] || fail 'workspace routing retry did not enter a positive backoff sleep'
term_backoff_sleep_pid=$(cat "$term_backoff_sleep_pid_file")
[[ -f "$term_backoff_scratch/luna/$term_backoff_key/test-gate-heartbeat" ]] || fail 'backend outage backoff did not publish its heartbeat'
term_backoff_started_ns=$(/usr/bin/date +%s%N)
kill -TERM "$term_backoff_worker_pid"
term_backoff_rc=0
wait "$term_backoff_worker_pid" || term_backoff_rc=$?
term_backoff_finished_ns=$(/usr/bin/date +%s%N)
term_backoff_elapsed_ms=$(((term_backoff_finished_ns - term_backoff_started_ns) / 1000000))
[[ $term_backoff_rc == 143 ]] || fail "TERM during backend outage backoff returned $term_backoff_rc instead of 143"
(( term_backoff_elapsed_ms < 2000 )) || fail "TERM during backend outage backoff took ${term_backoff_elapsed_ms} ms"
if ps -o pid=,etime=,comm= -p "$term_backoff_sleep_pid" | grep -q .; then fail 'TERM during backend outage backoff left its sleep process running'; fi
printf 'PASS TERM interrupts backend outage backoff within 2 seconds (%s ms)\n' "$term_backoff_elapsed_ms"

export WORKER_BACKEND_UNREACHABLE_BACKOFF_SECONDS=61
run_case backend-unreachable-invalid-backoff-61 2 success success 8 30 luna
[[ $(cat "$CASE_DIR/rc") == 2 ]] || fail 'backoff value 61 did not leave rc=2'
export WORKER_BACKEND_UNREACHABLE_BACKOFF_SECONDS=abc
run_case backend-unreachable-invalid-backoff-text 2 success success 8 30 luna
[[ $(cat "$CASE_DIR/rc") == 2 ]] || fail 'nonnumeric backoff value did not leave rc=2'
export WORKER_BACKEND_UNREACHABLE_BACKOFF_SECONDS=0
printf 'PASS invalid backend outage backoff values return rc=2\n'

run_case backend-unreachable-changes-to-model-failure 75 success workspace_routing_timeout_then_model_failure 8 30 luna
changed_failure_dir=$CASE_DIR
[[ $(wc -l < "$changed_failure_dir/models") == 3 ]] || fail 'a changed failure after workspace routing retry did not start a fresh Luna session'
assert_file_contains "$changed_failure_dir/failover" 'backend=luna failed; next=luna; reason=model unsupported'
assert_file_contains "$changed_failure_dir/failover" 'luna failed twice: first attempt: model unsupported; fresh luna session'
printf 'PASS a changed failure after backend retry keeps its reason and starts the fresh Luna session\n'

run_case backend-unreachable-with-completed-item 1 success workspace_routing_timeout_completed 8 30 luna
[[ $(wc -l < "$CASE_DIR/models") == 1 ]] || fail 'workspace routing timeout retried after item.completed'
printf 'PASS workspace routing timeout with item.completed is not retried\n'

run_case backend-other-turn-failed 1 success other_turn_failed 8 30 luna
[[ $(wc -l < "$CASE_DIR/models") == 1 ]] || fail 'an unrelated turn.failed message was retried'
printf 'PASS unrelated turn.failed message keeps rc=1 without retrying\n'
unset WORKER_BACKEND_UNREACHABLE_BACKOFF_SECONDS

gate_wait_polls=80
export FAKE_GATE_WAIT_POLLS=$gate_wait_polls
run_case test-gate-heartbeat 0 success gate_wait 5 30 luna
unset FAKE_GATE_WAIT_POLLS
gate_heartbeat_dir=$CASE_DIR
[[ ! -e "$gate_heartbeat_dir/failover" && $(cat "$gate_heartbeat_dir/backend") == luna ]] || fail "a fresh test-gate heartbeat did not keep the worker alive: backend=$(cat "$gate_heartbeat_dir/backend" 2>/dev/null || true); failover=$(cat "$gate_heartbeat_dir/failover" 2>/dev/null || true); polls=$(wc -l < "$gate_heartbeat_dir/gate-heartbeat-polls" 2>/dev/null || echo 0)"
[[ $(wc -l < "$gate_heartbeat_dir/gate-heartbeat-polls") == "$gate_wait_polls" ]] || fail 'the test gate did not refresh its heartbeat on every poll'
[[ ! -e "$gate_heartbeat_dir/test-gate-heartbeat" ]] || fail 'the test gate left a fresh heartbeat after admission'
printf 'PASS a fresh test-gate heartbeat keeps a worker alive beyond its stall threshold\n'

export FAKE_CAPACITY_GATE_POLLS=80
run_case capacity-gate-heartbeat 0 success capacity_gate_wait 5 30 luna
unset FAKE_CAPACITY_GATE_POLLS
capacity_heartbeat_dir=$CASE_DIR
[[ ! -e "$capacity_heartbeat_dir/failover" && $(cat "$capacity_heartbeat_dir/backend") == luna ]] || fail 'a fresh capacity-gate heartbeat did not keep the worker alive'
[[ ! -e "$capacity_heartbeat_dir/gate-wait" && ! -e "$capacity_heartbeat_dir/test-gate-heartbeat" ]] || fail 'the capacity gate left a wait marker after admission'
printf 'PASS a fresh capacity-gate heartbeat keeps the worker alive beyond its stall threshold\n'

run_case capacity-gate-no-heartbeat 75 success capacity_gate_no_heartbeat 2 30 luna
capacity_no_heartbeat_dir=$CASE_DIR
[[ $(cat "$capacity_no_heartbeat_dir/rc") == 75 && $(wc -l < "$capacity_no_heartbeat_dir/models") == 2 ]] || fail 'a capacity-gate wait without a heartbeat did not stop after one Luna retry'
assert_file_contains "$capacity_no_heartbeat_dir/failover" 'rc=75 reason=luna failed twice:'
printf 'PASS a capacity-gate wait without a fresh heartbeat expires after the stall threshold\n'

run_case capacity-gate-stale-heartbeat 75 success capacity_gate_stale_heartbeat 5 30 luna
capacity_stale_heartbeat_dir=$CASE_DIR
[[ $(cat "$capacity_stale_heartbeat_dir/rc") == 75 && $(wc -l < "$capacity_stale_heartbeat_dir/models") == 2 ]] || fail 'a stale capacity-gate heartbeat kept the worker alive beyond the stall threshold'
assert_file_contains "$capacity_stale_heartbeat_dir/failover" 'rc=75 reason=luna failed twice:'
stale_heartbeat_last_touch=$(tail -n 1 "$capacity_stale_heartbeat_dir/stale-heartbeat-last-touches")
(( $(date +%s%N) - stale_heartbeat_last_touch <= 8000000000 )) || fail 'a stale capacity-gate heartbeat added a second stall interval before expiry'
printf 'PASS a stale capacity-gate heartbeat expires after the stall threshold\n'

run_case luna-hold 75 success fatal 8 4 luna gpt-6-luna '' '' active
[[ $(cat "$CASE_DIR/rc") == 75 ]] || fail 'luna failure during quota hold did not write rc=75'
[[ $(cat "$CASE_DIR/backend") == luna && $(cat "$CASE_DIR/attempt-backend") == luna ]] || fail 'luna failure during quota hold started another backend'
assert_file_contains "$CASE_DIR/failover" 'backend=luna failed; next=luna;'
assert_file_contains "$CASE_DIR/failover" 'rc=75 reason=luna failed twice:'
printf 'PASS luna failure retries luna and ends with a named reason\n'

# 11-21 queue 899 (1a): a fatal zc verdict must not start luna while Codex is held by a marker file.
run_case zc-failover-luna-held 75 fatal_quota success 8 4 zc gpt-6-luna '' '' luna
zc_luna_held_dir=$CASE_DIR
[[ $(cat "$zc_luna_held_dir/rc") == 75 ]] || fail 'zc failure with luna held did not write rc=75'
[[ $(cat "$zc_luna_held_dir/backend") == zc && $(cat "$zc_luna_held_dir/attempt-backend") == zc ]] || fail 'a marker-held luna was started after a zc failure'
assert_file_contains "$zc_luna_held_dir/failover" 'backend=luna skipped; reason=codex quota hold active'
assert_file_contains "$zc_luna_held_dir/failover" 'rc=75 reason=both backends failed: zc: fatal stderr pattern: authentication or quota error; luna: codex quota hold active'
printf 'PASS a fatal zc verdict does not start a marker-held luna\n'

# 11-21 queue 899 (2): a fresh zc breaker file alone is another task's verdict, not a hold; the requested zc run stays.
run_case zc-breaker-file-only 0 success success 8 4 zc gpt-6-luna '' '' luna '' yes zc
zc_breaker_dir=$CASE_DIR
[[ $(cat "$zc_breaker_dir/backend") == zc && $(cat "$zc_breaker_dir/attempt-backend") == zc ]] || fail 'a breaker-only zc run was rerouted or failed over'
assert_file_contains "$zc_breaker_dir/placement.log" 'backend=zc kept; reason=zc breaker file only, no quota or availability hold'
printf 'PASS a zc breaker file alone keeps the requested zc run on zc\n'

run_case explicit-zc-no-hold 0 success success 8 4 zc
[[ $(cat "$CASE_DIR/backend") == zc && $(cat "$CASE_DIR/attempt-backend") == zc ]] || fail 'explicit zc changed backend without a quota hold'
printf 'PASS explicit zc stays on zc without a quota hold\n'

run_case explicit-zc-missing 0 success success 8 4 zc gpt-6-luna '' '' '' '' no
[[ $(cat "$CASE_DIR/backend") == luna && $(cat "$CASE_DIR/attempt-backend") == luna ]] || fail 'explicit zc started without its executable'
[[ $(wc -l < "$test_root/explicit-zc-missing.stderr") == 1 ]] || fail 'explicit missing zc did not print exactly one reroute line'
[[ $(cat "$test_root/explicit-zc-missing.stderr") == "worker: zcode executable not runnable: $test_root/explicit-zc-missing/.scratch/zc-src/bin/zcode (probe rc=127); using luna instead of zc" ]] || fail 'explicit missing zc wrote the wrong reroute line'
printf 'PASS explicit zc reroutes to luna when its executable is missing\n'

run_case luna-failover-missing-zc 75 success fatal 8 4 luna gpt-6-luna '' '' '' '' no
[[ $(cat "$CASE_DIR/backend") == luna && $(cat "$CASE_DIR/attempt-backend") == luna ]] || fail 'luna failover started missing zc'
assert_file_contains "$CASE_DIR/failover" 'backend=luna failed; next=luna;'
[[ ! -e "$test_root/luna-failover-missing-zc/.scratch/tmp/zc-breaker" ]] || fail 'luna failure opened the zc breaker'
printf 'PASS luna failure retries luna even when zcode is missing\n'

run_case agent-home-marker 0 success success 8 4 '' gpt-6-luna '' '' active
[[ $(cat "$CASE_DIR/backend") == luna && $(cat "$CASE_DIR/attempt-backend") == luna ]] || fail 'worker did not find the quota marker under AGENT_HOME'
[[ ! -e "$test_root/agent-home-marker/home/.zenoforge/zcode-exhausted-until" ]] || fail 'AGENT_HOME marker fixture also had a HOME marker'
printf 'PASS quota marker is resolved under AGENT_HOME\n'

missing_rc=0
env HOME="$test_root/missing-home" WORKER_SCRATCH_ROOT="$test_root/missing/.scratch" WORKER_BACKEND=luna \
  bash "$worker_script" test-missing "$test_root" 'brief text, not a path' > /dev/null 2> "$test_root/missing.stderr" || missing_rc=$?
[[ $missing_rc == 2 ]] || fail "missing prompt file returned rc=$missing_rc, expected 2"
assert_file_contains "$test_root/missing.stderr" 'worker: prompt file not found: brief text, not a path'
assert_file_contains "$test_root/missing/.scratch/luna/test-missing/startup-error.log" 'worker: prompt file not found: brief text, not a path'
printf 'PASS a prompt that is not a file fails with rc=2\n'

brief_home="$test_root/session-home"
brief_prompt="$brief_home/.zenoforge/briefs/deny.md"
mkdir -p "${brief_prompt%/*}"
cat > "$brief_prompt" <<'BRIEF'
Issue: #6039
STOP: use the existing main behavior for unknown products.
BRIEF
missing_existing_path_wt="$test_root/brief-missing-existing-path-worktree"
mkdir -p "$missing_existing_path_wt"
run_prompt_case brief-missing-existing-path "$brief_prompt" "$brief_home" 2 "$missing_existing_path_wt"
assert_file_contains "$test_root/brief-missing-existing-path.stderr" 'Existing path: none, no comparable path'
printf 'PASS a session brief without Existing path fails with rc=2\n'

brief_prompt="$brief_home/.zenoforge/briefs/allow.md"
printf '%s\n' 'Prior art: https://docs.github.com/en/rest/issues/timeline Theory: systems' 'History checked: none' 'Merge: lane' > "$brief_prompt"; cat >> "$brief_prompt" <<'BRIEF'
Issue: #6039
STOP: use the existing main behavior for unknown products.
Existing path: receipt-document-entry.ts:3405 new-SKU on confirm
BRIEF
brief_wt="$test_root/brief-worktree"
mkdir -p "$brief_wt"
git -C "$brief_wt" init -q
git -C "$brief_wt" remote add origin https://github.com/ZenoWangzy/zenoforge.git
run_prompt_case brief-with-existing-path "$brief_prompt" "$brief_home" 0 "$brief_wt"
[[ $(cat "$test_root/brief-with-existing-path/.scratch/luna/brief-with-existing-path/backend") == luna ]] || fail 'valid session brief did not reach the backend'
[[ $(sed -n '1p' "$test_root/brief-with-existing-path.events") == 'transition 6039 ready-for-agent zf-launch' ]] || fail 'issue eligibility was not recorded before the worker backend started'
[[ $(sed -n '2p' "$test_root/brief-with-existing-path.events") == backend ]] || fail 'worker backend did not follow eligibility recording'
eligibility_scratch="$test_env_root/brief-eligibility-scratch"
run_prompt_case brief-eligibility-write-failed "$brief_prompt" "$brief_home" 1 "$brief_wt" 1 "$eligibility_scratch"
[[ $(wc -l < "$test_root/brief-eligibility-write-failed.events") == 1 ]] || fail 'worker backend started after eligibility recording failed'
eligibility_error="$eligibility_scratch/luna/brief-eligibility-write-failed/startup-error.log"
[[ -f "$eligibility_error" ]] || fail "eligibility startup-error.log is missing: stderr=$(cat "$test_root/brief-eligibility-write-failed.stderr")"
[[ $(wc -l < "$eligibility_error") == 1 ]] || fail 'eligibility refusal was not kept on one startup-error line'
grep -Fxq 'worker: could not mark the issue ready-for-agent: issue_transition: refused tracker parent #6039 -> active state ready-for-agent' "$eligibility_error" \
  || fail 'transition refusal was missing from startup-error.log'
printf 'PASS a session brief with Existing path reaches the backend\n'

outside_prompt="$test_root/outside-brief-path/prompt.md"
mkdir -p "${outside_prompt%/*}"
cat > "$outside_prompt" <<'PROMPT'
Issue: generated workflow prompt
STOP: continue the existing workflow.
PROMPT
run_prompt_case outside-session-brief "$outside_prompt" "$brief_home" 0
[[ $(cat "$test_root/outside-session-brief/.scratch/luna/outside-session-brief/backend") == luna ]] || fail 'prompt outside the session brief paths did not reach the backend'
printf 'PASS a prompt outside the session brief paths needs no Existing path\n'

source "$script_dir/worker-model-fallback-cases.sh"

history=$'2026-10-27T00:00:00Z go1-3861 gpt-6.1-terra rc=1\n2026-10-27T01:00:00Z go2-3861 gpt-6.1-terra rc=75'
run_case escalated 0 success success 8 4 luna gpt-6.1-terra go3-3861 "$history"
[[ $(cat "$CASE_DIR/models") == gpt-6.1-terra ]] || fail 'two failed rounds did not start directly on terra'
assert_file_contains "${CASE_DIR%/*}/rounds.log" 'go3-3861 gpt-6.1-terra rc=0'
history=$'2026-10-27T00:00:00Z go1-3861 gpt-6.1-terra rc=1\n2026-10-27T01:00:00Z go2-3861 gpt-6.1-terra rc=0\n2026-10-27T02:00:00Z go2-13861 gpt-6.1-terra rc=1'
run_case un-escalated 0 success success 8 4 luna gpt-6.1-terra go3-3861 "$history"
[[ $(cat "$CASE_DIR/models") == gpt-6.1-terra ]] || fail 'successful or other-ticket rounds counted as failures'
printf 'PASS escalation counts only nonzero rounds for the same ticket\n'

run_case hang 0 hang success 2 8
hang_dir=$CASE_DIR
assert_file_contains "$hang_dir/failover" 'no progress'
[[ -f $hang_dir/hang-terminated ]] || fail 'hang backend process group did not receive TERM'
[[ -f $hang_dir/hang-child-terminated ]] || fail 'hang backend child process did not receive group TERM'
[[ -f "$test_root/hang/worktree/.partial-from-zc" ]] || fail 'partial worktree edit was lost'
[[ -f "$test_root/hang/worktree/fallback-saw-partial" ]] || fail 'fallback did not reuse the same worktree'
[[ $(cat "$hang_dir/backend") == luna ]] || fail 'hang case did not finish on luna'
[[ -f "$test_root/hang/.scratch/tmp/zc-breaker" ]] || fail 'hang did not open the zc breaker'
assert_file_contains "$hang_dir/last.md" 'same brief for both backends'
printf 'PASS hang -> failover after threshold; process group stopped; partial worktree preserved\n'

root="$test_root/hang/.scratch"
wt="$test_root/hang/worktree"
prompt="$test_root/hang/brief.md"
key=test-after-zc-breaker
timeout 30 env -u WORKER_BACKEND ZF_ZCODE_BIN="$root/zc-src/bin/zcode" WORKER_SCRATCH_ROOT="$root" \
  WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  FAKE_ZC_MODE=success FAKE_LUNA_MODE=success bash "$worker_script" "$key" "$wt" "$prompt" \
  > "$test_root/after-zc-breaker.stdout" 2> "$test_root/after-zc-breaker.stderr"
[[ $(cat "$root/luna/$key/backend") == luna ]] || fail 'new automatic job ignored the open zc breaker'
printf 'PASS new jobs avoid zc while its breaker is open\n'

# The stall bound must exceed one health pass under host load (a pass that took over 1s read the first output after the gate as a stall).
run_case gated 0 gated success 5 25
[[ ! -e $CASE_DIR/failover && $(cat "$CASE_DIR/backend") == zc ]] || fail 'waiting at the capacity gate was treated as a stall'
printf 'PASS waiting at the capacity gate is not a stall\n'

run_case fatal 0 fatal success 8 4
fatal_dir=$CASE_DIR
assert_file_contains "$fatal_dir/failover" 'repeated AI_APICallError'
[[ -f "$test_root/fatal/.scratch/tmp/zc-breaker" ]] || fail 'fatal pattern did not open the zc breaker'
[[ $(cat "$fatal_dir/backend") == luna ]] || fail 'fatal case did not finish on luna'
assert_file_contains "$fatal_dir/briefs" 'Resume after backend failover'
printf 'PASS fatal stderr pattern -> immediate failover\n'

LUNA_AGE_ADMIT_SECONDS=0 run_case late-gate-session 0 gated success 5 25 zc gpt-6-luna '' '' '' 20
late_gate_dir=$CASE_DIR
[[ -s "$late_gate_dir/codex.pid" && $(cat "$late_gate_dir/rc") == 0 && ! -e "$late_gate_dir/failover" ]] || fail 'session gate override did not wait through late admission'
printf 'PASS session gate override admits after the default bound\n'
LUNA_AGE_ADMIT_SECONDS=0 run_case late-gate-default 75 gated success 1 10 zc gpt-6-luna
[[ $(cat "$CASE_DIR/rc") == 75 ]] || fail 'unset gate queue override changed the default timeout'
printf 'PASS unset session gate override keeps the default timeout\n'
for invalid_queue_seconds in 0 -5 abc 99999999999999999999; do
  LUNA_AGE_ADMIT_SECONDS=0 run_case "late-gate-invalid-$invalid_queue_seconds" 75 gated success 1 10 zc gpt-6-luna '' '' '' "$invalid_queue_seconds"
  [[ $(cat "$CASE_DIR/rc") == 75 ]] || fail "invalid queue override $invalid_queue_seconds did not keep the default timeout"
done
printf 'PASS invalid session gate overrides keep the default timeout\n'

LUNA_AGE_ADMIT_SECONDS=0 run_case queued 75 queued success 1 8
queued_dir=$CASE_DIR
assert_file_contains "$queued_dir/failover" 'queued at the capacity gate'
assert_file_contains "$test_root/queued.stderr" 'worker: queued at the capacity gate for 1s: no backend process started (BOX_ROOM_WHY=memory)'
[[ $(cat "$queued_dir/rc") == 75 && $(cat "$queued_dir/attempt-backend") == zc ]] || fail 'queue timeout did not end rc=75 on the first backend'
[[ ! -e "$test_root/queued/.scratch/tmp/zc-breaker" ]] || fail 'queue timeout opened the provider breaker'
[[ ! -s "$test_root/queued/.scratch/luna/rounds.log" ]] || fail 'gate timeout counted as a failed model round'
printf 'PASS never passing the capacity gate fails fast with a named reason\n'
run_case builtin 0 builtin_info success 8 4
builtin_dir=$CASE_DIR
[[ ! -e $builtin_dir/failover && $(cat "$builtin_dir/backend") == zc ]] || fail 'Built-in missing informational line caused failover'
run_case builtin-failure 1 builtin_fail success 8 4
[[ ! -e $CASE_DIR/failover ]] || fail 'Built-in missing was classified as fatal'
run_case builtin-noise 0 builtin_noise success 2 8
assert_file_contains "$CASE_DIR/failover" 'no progress'
printf 'PASS Built-in lines are neither fatal nor meaningful progress\n'

run_case quota 0 fatal_quota success 8 4
quota_dir=$CASE_DIR
assert_file_contains "$quota_dir/failover" 'authentication or quota error'
# 11-21 queue 899 (4): the matching line is quoted beside the reason, and the failed attempt's stderr survives
# under a per-attempt name even though the next attempt rewrites stderr.log.
assert_file_contains "$quota_dir/failover" 'evidence=stderr.log: AI request failed: insufficient_quota, rate limit exceeded'
quota_stderr_copy=''
for f in "$quota_dir"/stderr.zc.*.log; do [[ -f $f ]] && quota_stderr_copy=$f; done
[[ -n $quota_stderr_copy ]] || fail 'the failed zc attempt kept no per-attempt stderr copy'
assert_file_contains "$quota_stderr_copy" 'insufficient_quota'
[[ $(cat "$quota_dir/backend") == luna ]] || fail 'quota case did not finish on luna'
printf 'PASS auth/quota stderr pattern -> immediate failover with kept evidence\n'

run_case turn-failed 0 turn_failed success 8 4
turn_dir=$CASE_DIR
assert_file_contains "$turn_dir/failover" 'backend=zc failed; next=luna; reason=fatal stderr pattern: Turn execution failed'
[[ $(cat "$turn_dir/backend") == luna ]] || fail 'Turn execution failed did not fail over to luna'
[[ $(cat "$turn_dir/rc") == 0 ]] || fail 'Turn execution failed failover did not succeed'
[[ -f "$test_root/turn-failed/worktree/.partial-from-zc" ]] || fail 'Turn execution failed lost the partial worktree edit'
[[ -f "$test_root/turn-failed/worktree/fallback-saw-partial" ]] || fail 'luna fallback did not continue in the zc worktree'
[[ -f "$test_root/turn-failed/.scratch/tmp/zc-breaker" ]] || fail 'Turn execution failed did not open the zc breaker'
assert_file_contains "$turn_dir/last.md" 'success from luna'
printf 'PASS zc Turn execution failed -> luna failover with reason; partial worktree preserved\n'

# 11-21 queue 899 (5): a locked zcode database is transient contention, not a provider failure: retry zc once,
# touch no breaker, never start luna; a second locked failure gives up rc=75.
run_case zc-locked-retry 0 db_locked success 8 60 zc
locked_dir=$CASE_DIR
[[ $(cat "$locked_dir/rc") == 0 && $(cat "$locked_dir/backend") == zc && $(cat "$locked_dir/attempt-backend") == zc ]] ||
  fail 'a locked-database zc run did not retry zc to success'
[[ ! -e "$test_root/zc-locked-retry/.scratch/tmp/zc-breaker" ]] || fail 'a locked database opened the zc breaker'
assert_file_contains "$locked_dir/failover" 'locked database: waiting to retry zc'
assert_file_contains "$locked_dir/last.md" 'success from zc'
printf 'PASS a locked database retries zc once and touches no breaker\n'

run_case zc-locked-twice 75 db_locked:2 success 8 60 zc
locked_twice_dir=$CASE_DIR
[[ $(cat "$locked_twice_dir/rc") == 75 ]] || fail 'two locked failures did not end rc=75'
[[ $(cat "$locked_twice_dir/backend") == zc && $(cat "$locked_twice_dir/attempt-backend") == zc ]] || fail 'two locked failures started luna'
[[ ! -e "$test_root/zc-locked-twice/.scratch/tmp/zc-breaker" ]] || fail 'two locked failures opened the zc breaker'
assert_file_contains "$locked_twice_dir/failover" 'locked database twice: giving up'
assert_file_contains "$locked_twice_dir/failover" 'rc=75 reason=both backends failed: zc: fatal event pattern: turn.failed; zc retry after locked database: fatal event pattern: turn.failed'
printf 'PASS two locked failures give up rc=75 with no luna start and no breaker\n'

run_case models-manager-401 0 success models_manager_401 8 4 luna
[[ $(cat "$CASE_DIR/backend") == luna ]] || fail 'models_manager refresh 401 was treated as fatal'
[[ ! -e $CASE_DIR/failover ]] || fail 'models_manager refresh 401 started backend failover'
run_case router-tool-error-echo 0 success router_noise 8 4 luna
[[ $(cat "$CASE_DIR/backend") == luna ]] || fail 'a codex tool error echoing rate-limit text was treated as a quota error'
[[ ! -e $CASE_DIR/failover ]] || fail 'a codex tool error echo started backend failover'
printf 'PASS models_manager refresh 401 is ignored without hiding other fatal turn events\n'

run_case auth-turn-failed 75 success auth_turn_failed 8 30 luna
assert_file_contains "$CASE_DIR/failover" 'reason=fatal event pattern: turn.failed'
assert_file_contains "$CASE_DIR/failover" 'rc=75 reason=luna failed twice:'
[[ $(cat "$CASE_DIR/backend") == luna && $(cat "$CASE_DIR/attempt-backend") == luna ]] || fail 'authentication turn.failed selected zc instead of retrying luna'
printf 'PASS authentication turn.failed retries luna once after filtering models_manager stderr\n'

run_case gate-reloaded-sha 0 success gate_reload_sha 8 4 luna
[[ $(cat "$CASE_DIR/stderr.log") == 'luna: gate reloaded from /engine-versions/fa403a916061-9b307288bc7a-88271635b3c4-0c80b782d594/engine/bin/luna-capacity.sh' ]] || fail 'the gate-reloaded engine path was not the only stderr line'
[[ ! -e "$CASE_DIR/failover" && $(cat "$CASE_DIR/backend") == luna ]] || fail 'the gate-reloaded engine sha was treated as fatal'
printf 'PASS gate-reloaded engine sha is not fatal\n'

run_case http-403 75 success http_403 8 30 luna
assert_file_contains "$CASE_DIR/failover" 'reason=fatal stderr pattern: authentication or quota error'
assert_file_contains "$CASE_DIR/failover" 'evidence=stderr.log: HTTP 403 Forbidden'
assert_file_contains "$CASE_DIR/failover" 'rc=75 reason=luna failed twice:'
[[ $(cat "$CASE_DIR/backend") == luna && $(cat "$CASE_DIR/attempt-backend") == luna ]] || fail 'HTTP 403 selected zc instead of retrying luna'
printf 'PASS HTTP 403 remains fatal and retries luna once\n'

history=$'2026-11-09T00:00:00Z go1-9169 gpt-6-luna rc=1\n2026-11-09T01:00:00Z go2-9169 gpt-6-luna rc=75'
FAKE_RESULT_TERRA=model_not_found run_case terra-cache 0 success sequence 8 4 luna gpt-6-luna go3-9169 "$history"
[[ $(cat "$CASE_DIR/models") == $'gpt-6.1-terra\ngpt-6-luna' ]] || fail 'unsupported terra did not fall back to an allowed model'
model_cache="${CASE_DIR%/*}/model-not-found.cache"
assert_file_contains "$model_cache" 'gpt-6.1-terra'
cache_expiry=$(awk -F '\t' '$1 == "gpt-6.1-terra" { print $2 }' "$model_cache")
cache_now=$(date +%s)
[[ $cache_expiry =~ ^[0-9]+$ ]] || fail 'unsupported-model cache has no numeric expiry'
(( cache_expiry > cache_now && cache_expiry <= cache_now + 86400 )) || fail 'unsupported-model cache expiry is not within 24 hours'
run_case terra-cache 0 success success 8 4 luna gpt-6-luna go4-9169 "$history"
[[ $(cat "$CASE_DIR/models") == gpt-6-luna ]] || fail 'a cached model_not_found did not suppress terra escalation'
printf 'PASS model_not_found caches terra for 24 hours and suppresses later escalation\n'

run_case success 0 success success 2 6
success_dir=$CASE_DIR
[[ ! -e $success_dir/failover ]] || fail 'successful first backend recorded an unexpected failover'
[[ ! -e "$test_root/success/.scratch/tmp/zc-breaker" ]] || fail 'successful run opened the zc breaker'
[[ $(cat "$success_dir/backend") == zc ]] || fail 'successful run changed backend'
printf 'PASS success -> no failover\n'

run_case rm-f-style-refusal 0 success rm_f_refusal 8 6 luna
refusal_dir=$CASE_DIR
assert_file_contains "$refusal_dir/briefs.full" 'temporary files in the clone’s `tmp/` directory; remove a known file with `rm -- <file>`, or let the wrapper clean it'
assert_file_contains "$refusal_dir/worker-end.log" 'WORKER-END-REFUSALS key=test-rm-f-style-refusal rm_f_style_refusals=2'
printf 'PASS Codex refusal alternatives reach Luna and refusal count reaches worker-end\n'

run_case double 75 fatal fail 8 4
double_dir=$CASE_DIR
[[ $(cat "$double_dir/rc") == 75 ]] || fail 'double failure did not write rc=75'
assert_file_contains "${double_dir%/*}/rounds.log" 'test-double gpt-6-luna rc=75'
assert_file_contains "$double_dir/failover" 'repeated AI_APICallError'
assert_file_contains "$double_dir/failover" 'luna exited rc=1'
printf 'PASS both backends fail -> rc=75 with clear reason\n'

run_case luna-fatal 0 success fatal_once 8 4 luna
luna_dir=$CASE_DIR
assert_file_contains "$luna_dir/failover" 'repeated AI_APICallError'
[[ $(cat "$luna_dir/backend") == luna && $(wc -l < "$luna_dir/models") == 2 ]] || fail 'luna failure did not start one fresh luna session'
[[ -f "$test_root/luna-fatal/.scratch/tmp/luna-breaker" ]] || fail 'luna failure did not open the luna breaker'
printf 'PASS luna failure -> fresh luna session and luna breaker\n'

root="$test_root/luna-fatal/.scratch"
wt="$test_root/luna-fatal/worktree"
prompt="$test_root/luna-fatal/brief.md"
key=test-after-luna-breaker
timeout "${WORKER_TEST_RUN_TIMEOUT:-30}" env -u WORKER_BACKEND ZF_ZCODE_BIN="$root/zc-src/bin/zcode" WORKER_SCRATCH_ROOT="$root" \
  WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  FAKE_ZC_MODE=success FAKE_LUNA_MODE=success bash "$worker_script" "$key" "$wt" "$prompt" \
  > "$test_root/after-breaker.stdout" 2> "$test_root/after-breaker.stderr"
[[ $(cat "$root/luna/$key/backend") == luna ]] || fail 'unset WORKER_BACKEND selected zc for an open luna breaker'
printf 'PASS an open luna breaker does not select zcode\n'
rm -f "$root/tmp/luna-breaker"; touch "$root/tmp/zc-breaker"; key=test-zc-breaker
breaker_rc=0
timeout 30 env -u WORKER_BACKEND WORKER_SCRATCH_ROOT="$root" WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  FAKE_ZC_MODE=success FAKE_LUNA_MODE=success bash "$worker_script" "$key" "$wt" "$prompt" \
  > "$test_root/zc-breaker.stdout" 2> "$test_root/zc-breaker.stderr" || breaker_rc=$?
[[ $breaker_rc == 0 ]] || fail "open zc breaker worker returned rc=$breaker_rc: $(cat "$test_root/zc-breaker.stderr")"
[[ $(cat "$root/luna/$key/backend") == luna ]] || fail 'open zc breaker did not route to luna'
printf 'PASS open zc breaker routes to luna\n'

# Simulate lw stop: the worker and backend have different sessions/process groups.
root="$test_root/term/.scratch"; wt="$test_root/term/worktree"; prompt="$test_root/term/brief.md"; key=test-term
mkdir -p "$root/tmp" "$root/luna/$key" "$wt"
init_worker_repo "$wt"
printf 'stop this backend\n' > "$prompt"
d="$root/luna/$key"
setsid env WORKER_SCRATCH_ROOT="$root" WORKER_BACKEND=luna CODEX_MODEL=gpt-6.1-terra \
  WORKER_STALL_SECONDS=60 WORKER_HEALTH_INTERVAL_SECONDS=0.05 FAKE_LUNA_MODE=hang \
  bash "$worker_script" "$key" "$wt" "$prompt" > "$test_root/term.stdout" 2> "$test_root/term.stderr" &
worker_pid=$!
# codex.pid is written after the fake installed its TERM trap and its child touched hang-child-ready;
# TERM before that kills them by default, with no marker, and looks like a lost signal.
deadline=$((SECONDS + 30))
until [[ -s $d/codex.pid && -s $d/backend-run.pid && -s $d/hang-child.pid && -e $d/hang-child-ready ]] || (( SECONDS >= deadline )); do
  sleep 0.05
done
[[ -s $d/backend-run.pid && -s $d/hang-child.pid ]] || fail 'TERM fixture never started backend and child'
backend_pid=$(cat "$d/backend-run.pid"); child_pid=$(cat "$d/hang-child.pid")
[[ $worker_pid != "$backend_pid" ]] || fail 'backend was not in a separate session'
kill -TERM -- "-$worker_pid"
term_rc=0; wait "$worker_pid" || term_rc=$?
[[ $term_rc == 143 ]] || fail "TERM worker returned $term_rc instead of 143"
kill -0 "$backend_pid" 2>/dev/null && fail 'orphaned backend survived worker TERM'
kill -0 "$child_pid" 2>/dev/null && fail 'backend child survived worker TERM'
[[ -f $d/hang-terminated && -f $d/hang-child-terminated ]] || fail 'TERM did not reach entire backend group'
[[ ! -s "$root/luna/rounds.log" ]] || fail 'worker stop counted as a failed model round'
printf 'PASS worker TERM stops backend session and does not count a round\n'

make_fake_remote() {
  local remote=$1
  mkdir -p "$remote/proc/pressure" "$remote/bin" "$remote/home" "$remote/agent-home" "$remote/scopes" "$remote/roots"; ln -sfn "$(command -v node)" "$remote/bin/node"
  cat > "$remote/bin/unshare" <<'EOF'
#!/usr/bin/env bash
exit 73
EOF
  chmod +x "$remote/bin/unshare"
  printf '0.1 0.1 0.1 1/1 1\n' > "$remote/proc/loadavg"
  printf 'processor : 0\nprocessor : 1\nprocessor : 2\nprocessor : 3\n' > "$remote/proc/cpuinfo"
  printf 'MemAvailable: 16777216 kB\n' > "$remote/proc/meminfo"
  printf 'some avg10=10 avg60=20 avg300=20 total=1\n' > "$remote/proc/pressure/cpu"
  if [[ ! -x "$test_root/bin/ssh" ]]; then
    cat > "$test_root/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
connect_timeout=15
while [[ ${1:-} == -o ]]; do
  [[ ${2:-} != ConnectTimeout=* ]] || connect_timeout=${2#ConnectTimeout=}
  shift 2
done
host=${1:-}; shift || true
if [[ $host == unreachable ]]; then sleep "$connect_timeout"; exit 255; fi
if [[ -n ${ZF_TEST_REMOTE_TRANSFER_DELAY:-} && $* == *'tar -xf -'* ]]; then sleep "$ZF_TEST_REMOTE_TRANSFER_DELAY"; fi
if [[ -n ${ZF_TEST_REMOTE_PREPARE_DELAY:-} && $* == *remote-prepare* ]]; then sleep "$ZF_TEST_REMOTE_PREPARE_DELAY"; fi
remote=${ZF_TEST_REMOTE_ROOT:?}
cd "$remote"
unset AGENT_HOME ZF_HOME
export HOME="$remote/home" AGENT_HOME="$remote/agent-home" PATH="$remote/bin:/usr/bin:/bin"
export ZF_WORKER_REMOTE_PROC_ROOT="$remote/proc" ZF_TEST_REMOTE_ROOT="$remote"
export FAKE_REMOTE_CODEX_MODE="${ZF_TEST_REMOTE_CODEX_MODE:-success}"
unset ZCODE_BIN ZF_ZCODE_BIN   # a real ssh sends no caller env: the remote side resolves its own zcode
exec bash -c "$*"
EOF
    chmod +x "$test_root/bin/ssh"
  fi
  cat > "$remote/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
unit=
while (($#)); do
  case "$1" in
    --unit=*) unit=${1#--unit=} ;;
    --) shift; mkdir -p "$ZF_TEST_REMOTE_ROOT/scopes"; printf '%s\n' "$$" > "$ZF_TEST_REMOTE_ROOT/scopes/$unit.pid"; exec "$@" ;;
  esac
  shift
done
exit 2
EOF
  cat > "$remote/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$ZF_TEST_REMOTE_ROOT/systemctl.log"
# The remote side always calls --user (its account is never root: the probe refuses uid 0).
[[ ${1:-} != --user ]] || shift
action=${1:-}; unit=${3:-${2:-}}; unit=${unit%.scope}
pidfile="$ZF_TEST_REMOTE_ROOT/scopes/$unit.pid"
case "$action" in
  stop) pid=$(cat "$pidfile" 2>/dev/null || true); [[ ! $pid =~ ^[0-9]+$ ]] || kill -TERM "$pid" 2>/dev/null || true ;;
  is-active) pid=$(cat "$pidfile" 2>/dev/null || true); [[ $pid =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null ;;
  *) exit 0 ;;
esac
EOF
  cat > "$remote/bin/codex" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
# The probe's backend check runs `codex login status` (worker-remote.py BACKEND_CHECKS); answer it before the
# run-shaped parsing, or a hang-mode stub would touch the run markers and hang the check itself.
if [[ ${1:-} == login && ${2:-} == status ]]; then exit 0; fi
# Admission also runs one real `codex exec` probe (worker_remote_admission.LUNA_PROBE_PROMPT); it is not a run.
# Hang mode keeps it hanging: the stop case stops a worker that is still in admission.
if [[ ${1:-} == exec && ${2:-} == 'Reply with exactly: ok' && ${FAKE_REMOTE_CODEX_MODE:-success} != hang ]]; then exit 0; fi
output=
while (($#)); do
  if [[ $1 == -o && $# -gt 1 ]]; then output=$2; shift 2; else shift; fi
done
printf '%s\n' '{"type":"remote.event"}'
[[ -z $output ]] || printf 'remote last message\n' > "$output"
if [[ ${FAKE_REMOTE_CODEX_MODE:-success} == gate ]]; then
  touch "$ZF_TEST_REMOTE_ROOT/remote-gate-started"
  for attempt in {1..40}; do
    touch "$ZF_WORKER_GATE_HEARTBEAT_FILE"
    printf 'poll\n' >> "$ZF_TEST_REMOTE_ROOT/remote-gate-heartbeats"
    sleep 0.1
  done
fi
if [[ ${FAKE_REMOTE_CODEX_MODE:-success} == hang ]]; then
  touch "$ZF_TEST_REMOTE_ROOT/remote-codex-started"
  trap 'touch "$ZF_TEST_REMOTE_ROOT/remote-codex-stopped"; exit 143' TERM INT
  while :; do printf '%s\n' '{"type":"remote.progress"}'; read -r -t 0.05 _ || true; done
fi
EOF
  chmod +x "$remote/bin/systemd-run" "$remote/bin/systemctl" "$remote/bin/codex"
  cat > "$remote/bin/zcode" <<'EOF'
#!/usr/bin/env bash
# The probe's cheap check runs `zcode --version` and its login check sends one tiny prompt (worker-remote.py
# run_login_probe; a real `zcode --version` returns 0 with no login, so only a turn.completed stream proves it);
# a real run emits the stream-json close line bin/zc turns into last.md.
if [[ ${1:-} == --version ]]; then exit 0; fi
prompt=
while (($#)); do
  if [[ $1 == --prompt && $# -gt 1 ]]; then prompt=$2; shift 2; else shift; fi
done
if [[ $prompt == 'Reply with exactly: ok' ]]; then
  printf '%s\n' "$prompt" >> "$ZF_TEST_REMOTE_ROOT/zcode-probe.log"
  printf '%s\n' '{"type":"turn.completed"}'
  exit 0
fi
printf '%s\n' '{"type":"result","response":"remote zc stub ran"}'
EOF
  chmod +x "$remote/bin/zcode"
  if [[ ! -x "$test_root/bin/codex" ]]; then
    cat > "$test_root/bin/codex" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
output=
while (($#)); do
  if [[ $1 == -o && $# -gt 1 ]]; then output=$2; shift 2; else shift; fi
done
printf '%s\n' '{"type":"local.event"}'
printf 'local fallback\n' > "$output"
EOF
    chmod +x "$test_root/bin/codex"
  fi
}

seed_origin="$test_root/seed-origin.git"
seed_source="$test_root/seed-source"
seed_remote_root="$test_root/seed-remote/root"
mkdir -p "$seed_remote_root" "$seed_source/tools"
cp -p \
  "$script_dir/../../tools/configure-enforced-rules-merge.sh" \
  "$script_dir/../../tools/merge-enforced-rules.py" \
  "$seed_source/tools/"
git init --bare -q --initial-branch=main "$seed_origin"
git init -q --initial-branch=main "$seed_source"
git -C "$seed_source" config user.name test
git -C "$seed_source" config user.email test@example.invalid
printf 'first seed\n' > "$seed_source/content"
git -C "$seed_source" add content tools
git -C "$seed_source" commit -qm 'first seed'
git -C "$seed_source" remote add origin "$seed_origin"
git -C "$seed_source" push -qu origin main
prepare_seed_job() {
  local key=$1 target=$2 staging="$test_root/$1-staging"
  mkdir -p "$staging/untracked"
  : > "$staging/snapshot.bundle"
  : > "$staging/worktree.patch"
  python3 - "$staging/job.json" "$key" "$target" "$seed_origin" <<'PY'
import json, sys
path, key, target, origin = sys.argv[1:]
with open(path, "w") as stream:
    json.dump({"key": key, "branch": "main", "base_branch": "main", "origin": origin}, stream)
PY
  printf '%s\n' "$staging"
}
seed_staging=$(prepare_seed_job seed-one "$seed_remote_root/seed-one")
python3 "$script_dir/worker-remote.py" remote-prepare "$seed_staging" "$seed_remote_root/seed-one"
[[ $(git -C "$seed_remote_root/seed-one" show -s --format=%s HEAD) == 'first seed' ]] || fail 'fresh remote seed clone missed the origin commit'
merge_driver=$(git -C "$seed_remote_root/seed-one" config --local --get merge.rule-rows.driver)
[[ "$merge_driver" == *"merge-enforced-rules.py"*"%O %A %B" ]] || fail 'fresh remote clone lacks the enforced-rules merge driver'
seed_mirror=$(find "$seed_remote_root/.mirrors" -maxdepth 1 -type d -name '*.git' -print -quit 2>/dev/null || true)
[[ -n $seed_mirror ]] || fail 'remote prepare did not create a per-origin mirror'
printf 'second seed\n' >> "$seed_source/content"
git -C "$seed_source" commit -qam 'second seed'
git -C "$seed_source" push -qu origin main
seed_staging=$(prepare_seed_job seed-two "$seed_remote_root/seed-two")
python3 "$script_dir/worker-remote.py" remote-prepare "$seed_staging" "$seed_remote_root/seed-two"
[[ $(git --git-dir "$seed_mirror" rev-parse refs/heads/main) == "$(git -C "$seed_source" rev-parse HEAD)" ]] || fail 'remote mirror was not refreshed from its origin'
[[ $(git -C "$seed_remote_root/seed-two" show -s --format=%s HEAD) == 'second seed' ]] || fail 'fresh target did not use the refreshed remote seed'
printf 'PASS remote targets use a refreshed per-origin seed mirror\n'

remote_case="$test_root/remote-sync"; remote_root="$test_root/fake-remote-sync"
remote_scratch="$remote_case/.scratch"; remote_worktree="$remote_case/worktree"; remote_prompt="$remote_case/brief.md"
remote_home="$remote_case/home"; remote_agent_home="$remote_case/agent-home"
mkdir -p "$remote_scratch/tmp" "$remote_scratch/luna" "$remote_worktree" "$remote_home" "$remote_agent_home"
make_fake_remote "$remote_root"
init_worker_repo "$remote_worktree"
git -C "$remote_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
mkdir -p "$remote_agent_home/task-state/issue-3642" "$remote_agent_home/task-state/issue-9999"
cat > "$remote_agent_home/task-state/issue-3642/task.json" <<'EOF'
{"schema_version":1,"record_type":"task","id":"issue-3642","goal":"remote resume arrives","done_when":"remote prompt contains the transferred state","owner":"worker-3642","stage":"implement","blocker":"none","next_step":"verify remote input"}
EOF
cat > "$remote_agent_home/task-state/issue-9999/task.json" <<'EOF'
{"schema_version":1,"record_type":"task","id":"issue-9999","goal":"unrelated task must stay local","done_when":"unrelated work is done","owner":"worker-9999","stage":"implement","blocker":"none","next_step":"continue unrelated work"}
EOF
printf 'Issue: #3642\nremote sync brief\n' > "$remote_prompt"
remote_timeout=0
timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-30}" env ZF_WORKER_HOST=unreachable HOME="$remote_home" AGENT_HOME="$remote_agent_home" \
  ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" PATH="$test_root/bin:/usr/bin:/bin" \
  ZF_WORKER_HOSTS="remote-one" ZF_WORKER_REMOTE_ROOT="$remote_root/roots" ZF_TEST_REMOTE_ROOT="$remote_root" \
  ZF_WORKER_SSH_CONNECT_TIMEOUT=1 ZF_WORKER_SYNC_INTERVAL_SECONDS=0.05 WORKER_BACKEND=luna \
  WORKER_SCRATCH_ROOT="$remote_scratch" WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  FAKE_REMOTE_LUNA=1 REAL_LUNA_SCRIPT="$script_dir/luna" CODEX_MODEL=gpt-6-luna \
  bash "$worker_script" remote-sync "$remote_worktree" "$remote_prompt" \
  > "$remote_case.stdout" 2> "$remote_case.stderr" || remote_timeout=$?
[[ $remote_timeout == 0 ]] || fail "remote run returned rc=$remote_timeout: $(cat "$remote_case.stderr")"
remote_dir="$remote_scratch/luna/remote-sync"
assert_file_contains "$remote_dir/events.jsonl" 'remote.event'
assert_file_contains "$remote_dir/last.md" 'remote last message'
[[ $(cat "$remote_dir/rc") == 0 && -s "$remote_dir/codex.pid" ]] || fail 'remote run did not sync rc and codex.pid'
if grep -Eq 'matt-skills\.sh: No such file or directory|proc\.sh: No such file or directory' \
  "$remote_scratch/luna/remote-sync/backend-run.stderr.log"; then
  fail 'remote luna runtime is missing a required engine file'
fi
remote_task_root="$remote_root/roots/remote-sync/.git/zf-worker-scratch/tmp/remote-sync"
cmp -s "$remote_scratch/tmp/remote-sync/task-resume.md" "$remote_task_root/task-resume.md" \
  || fail 'remote luna did not consume the transferred task resume'
assert_file_contains "$remote_task_root/prompt-with-task-resume.md" 'goal: remote resume arrives'
assert_file_contains "$remote_task_root/prompt-with-task-resume.md" 'Issue: #3642'
assert_file_contains "$remote_task_root/prompt-with-task-resume.md" 'remote sync brief'
! grep -Fq 'unrelated task must stay local' "$remote_task_root/prompt-with-task-resume.md" \
  || fail 'remote luna received unrelated task state'
assert_file_contains "$remote_root/systemctl.log" 'set-property --runtime zf-remote.slice CPUWeight=20'
printf 'PASS remote run syncs events, last.md, rc and codex.pid\n'

gate_case="$test_root/remote-gate"; gate_scratch="$gate_case/.scratch"; gate_worktree="$gate_case/worktree"
gate_prompt="$gate_case/brief.md"; gate_home="$gate_case/home"; gate_agent_home="$gate_case/agent-home"
mkdir -p "$gate_scratch/tmp" "$gate_scratch/luna" "$gate_worktree" "$gate_home" "$gate_agent_home"
init_worker_repo "$gate_worktree"
git -C "$gate_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'remote gate heartbeat brief\n' > "$gate_prompt"
gate_rc=0
timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-30}" env HOME="$gate_home" AGENT_HOME="$gate_agent_home" \
  ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" PATH="$test_root/bin:/usr/bin:/bin" \
  ZF_WORKER_HOST=remote-one ZF_WORKER_REMOTE_ROOT="$remote_root/roots" ZF_TEST_REMOTE_ROOT="$remote_root" \
  ZF_TEST_REMOTE_CODEX_MODE=gate ZF_WORKER_SSH_CONNECT_TIMEOUT=1 ZF_WORKER_SYNC_INTERVAL_SECONDS=0.05 WORKER_BACKEND=luna \
  WORKER_SCRATCH_ROOT="$gate_scratch" WORKER_STALL_SECONDS=2 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  FAKE_REMOTE_LUNA=1 REAL_LUNA_SCRIPT="$script_dir/luna" CODEX_MODEL=gpt-6-luna \
  bash "$worker_script" remote-gate "$gate_worktree" "$gate_prompt" \
  > "$gate_case.stdout" 2> "$gate_case.stderr" || gate_rc=$?
[[ $gate_rc == 0 ]] || fail "remote test-gate heartbeat returned rc=$gate_rc: $(cat "$gate_case.stderr")"
[[ $(wc -l < "$remote_root/remote-gate-heartbeats") == 40 ]] || fail 'remote test gate did not refresh its heartbeat on every poll'
[[ ! -e "$gate_scratch/luna/remote-gate/test-gate-heartbeat" ]] || fail 'remote gate admission left a stale local heartbeat'
printf 'PASS remote test-gate heartbeat keeps the worker alive and is cleared on admission\n'

python3 - "$script_dir/worker-remote.py" "$test_root" <<'PY'
import importlib.util
import io
import sys
import tarfile
import tempfile
import time
from pathlib import Path
from types import SimpleNamespace

spec = importlib.util.spec_from_file_location("worker_remote", sys.argv[1])
worker_remote = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker_remote)
stale_mtime = int(time.time()) - 10
payload = io.BytesIO()
with tarfile.open(fileobj=payload, mode="w") as archive:
    for name, data, mtime in (
        ("test-gate-heartbeat.state", b"present", stale_mtime),
        ("test-gate-heartbeat", b"waiting", stale_mtime),
    ):
        member = tarfile.TarInfo(name)
        member.size = len(data)
        member.mtime = mtime
        archive.addfile(member, io.BytesIO(data))
worker_remote.remote_call = lambda *_args, **_kwargs: SimpleNamespace(
    returncode=0, stdout=payload.getvalue(), stderr=b""
)
with tempfile.TemporaryDirectory(dir=sys.argv[2]) as local_root:
    worker_remote.sync_remote("remote-one", "worker-remote.py", "/remote/output", local_root, (0, 0))
    heartbeat = Path(local_root) / "test-gate-heartbeat"
    if heartbeat.stat().st_mtime != stale_mtime or time.time() - heartbeat.stat().st_mtime < 2:
        raise SystemExit("remote sync made a stale gate heartbeat fresh")
print("PASS remote sync preserves stale gate-heartbeat timestamps")
PY

userbin_case="$test_root/remote-user-bin"; userbin_root="$test_root/fake-remote-user-bin"
userbin_scratch="$userbin_case/.scratch"; userbin_worktree="$userbin_case/worktree"; userbin_prompt="$userbin_case/brief.md"
userbin_home="$userbin_case/home"; userbin_agent_home="$userbin_case/agent-home"
mkdir -p "$userbin_scratch/tmp" "$userbin_scratch/luna" "$userbin_worktree" "$userbin_home" "$userbin_agent_home"
make_fake_remote "$userbin_root"
mkdir -p "$userbin_root/home/.local/bin"
mv "$userbin_root/bin/codex" "$userbin_root/home/.local/bin/codex"
init_worker_repo "$userbin_worktree"
git -C "$userbin_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'remote user bin brief\n' > "$userbin_prompt"
userbin_rc=0
timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-30}" env HOME="$userbin_home" AGENT_HOME="$userbin_agent_home" \
  ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" PATH="$test_root/bin:/usr/bin:/bin" \
  ZF_WORKER_HOST=remote-one ZF_WORKER_REMOTE_ROOT="$userbin_root/roots" ZF_TEST_REMOTE_ROOT="$userbin_root" \
  ZF_WORKER_SSH_CONNECT_TIMEOUT=1 ZF_WORKER_SYNC_INTERVAL_SECONDS=0.05 WORKER_BACKEND=luna \
  WORKER_SCRATCH_ROOT="$userbin_scratch" WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  FAKE_REMOTE_LUNA=1 REAL_LUNA_SCRIPT="$script_dir/luna" CODEX_MODEL=gpt-6-luna \
  bash "$worker_script" remote-user-bin "$userbin_worktree" "$userbin_prompt" \
  > "$userbin_case.stdout" 2> "$userbin_case.stderr" || userbin_rc=$?
[[ $userbin_rc == 0 ]] || fail "remote user-bin run returned rc=$userbin_rc: $(cat "$userbin_case.stderr")"
[[ $(cat "$userbin_scratch/luna/remote-user-bin/remote.host") == remote-one ]] || fail 'Codex in the remote user bin was not selected'
assert_file_contains "$userbin_scratch/luna/remote-user-bin/events.jsonl" 'remote.event'
printf 'PASS remote backend check and run find Codex in the user-local bin\n'

prepare_case="$test_root/remote-prepare-timeout"; prepare_root="$test_root/fake-remote-prepare-timeout"
prepare_scratch="$prepare_case/.scratch"; prepare_worktree="$prepare_case/worktree"; prepare_prompt="$prepare_case/brief.md"
prepare_home="$prepare_case/home"; prepare_agent_home="$prepare_case/agent-home"
mkdir -p "$prepare_scratch/tmp" "$prepare_scratch/luna" "$prepare_worktree" "$prepare_home" "$prepare_agent_home"
make_fake_remote "$prepare_root"
init_worker_repo "$prepare_worktree"
git -C "$prepare_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'remote prepare timeout brief\n' > "$prepare_prompt"
prepare_rc=0
timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-30}" env HOME="$prepare_home" AGENT_HOME="$prepare_agent_home" \
  ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" PATH="$test_root/bin:/usr/bin:/bin" \
  ZF_WORKER_HOST=remote-one ZF_WORKER_REMOTE_ROOT="$prepare_root/roots" ZF_TEST_REMOTE_ROOT="$prepare_root" \
  ZF_TEST_REMOTE_PREPARE_DELAY=1 ZF_WORKER_TRANSFER_TIMEOUT=0.1 ZF_WORKER_SSH_CONNECT_TIMEOUT=1 \
  WORKER_BACKEND=luna WORKER_SCRATCH_ROOT="$prepare_scratch" WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  FAKE_REMOTE_LUNA=1 REAL_LUNA_SCRIPT="$script_dir/luna" \
  bash "$worker_script" remote-prepare-timeout "$prepare_worktree" "$prepare_prompt" \
  > "$prepare_case.stdout" 2> "$prepare_case.stderr" || prepare_rc=$?
[[ $prepare_rc == 125 ]] || fail "remote prepare timeout returned rc=$prepare_rc instead of 125"
[[ ! -s "$prepare_scratch/luna/rounds.log" ]] || fail 'remote prepare timeout counted as a failed model round'
printf 'PASS remote prepare timeout does not count as a failed model round\n'

transfer_case="$test_root/remote-transfer-timeout"; transfer_root="$test_root/fake-remote-transfer-timeout"
transfer_scratch="$transfer_case/.scratch"; transfer_worktree="$transfer_case/worktree"; transfer_prompt="$transfer_case/brief.md"
transfer_home="$transfer_case/home"; transfer_agent_home="$transfer_case/agent-home"
mkdir -p "$transfer_scratch/tmp" "$transfer_scratch/luna" "$transfer_worktree" "$transfer_home" "$transfer_agent_home"
make_fake_remote "$transfer_root"
init_worker_repo "$transfer_worktree"
git -C "$transfer_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'remote transfer timeout brief\n' > "$transfer_prompt"
transfer_rc=0
timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-30}" env HOME="$transfer_home" AGENT_HOME="$transfer_agent_home" \
  ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" PATH="$test_root/bin:/usr/bin:/bin" \
  ZF_WORKER_HOST=remote-one ZF_WORKER_REMOTE_ROOT="$transfer_root/roots" ZF_TEST_REMOTE_ROOT="$transfer_root" \
  ZF_TEST_REMOTE_TRANSFER_DELAY=1 ZF_WORKER_TRANSFER_TIMEOUT=0.1 ZF_WORKER_SSH_CONNECT_TIMEOUT=1 \
  WORKER_BACKEND=luna WORKER_SCRATCH_ROOT="$transfer_scratch" WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  FAKE_REMOTE_LUNA=1 REAL_LUNA_SCRIPT="$script_dir/luna" \
  bash "$worker_script" remote-transfer-timeout "$transfer_worktree" "$transfer_prompt" \
  > "$transfer_case.stdout" 2> "$transfer_case.stderr" || transfer_rc=$?
[[ $transfer_rc == 125 ]] || fail "remote transfer timeout returned rc=$transfer_rc instead of 125"
[[ ! -s "$transfer_scratch/luna/rounds.log" ]] || fail 'remote transfer timeout counted as a failed model round'
printf 'PASS remote transfer timeout does not count as a failed model round\n'

unreachable_case="$test_root/remote-unreachable"; unreachable_root="$test_root/fake-remote-unreachable"
unreachable_scratch="$unreachable_case/.scratch"; unreachable_worktree="$unreachable_case/worktree"
unreachable_prompt="$unreachable_case/brief.md"; unreachable_home="$unreachable_case/home"
unreachable_agent_home="$unreachable_case/agent-home"
mkdir -p "$unreachable_scratch/tmp" "$unreachable_scratch/luna" "$unreachable_worktree" "$unreachable_home" "$unreachable_agent_home"
make_fake_remote "$unreachable_root"
init_worker_repo "$unreachable_worktree"
git -C "$unreachable_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'unreachable host brief\n' > "$unreachable_prompt"
printf 'MemAvailable: 6144000 kB\n' > "$unreachable_case/meminfo"
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$unreachable_case/psi"
remote_timeout=0
timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-30}" env HOME="$unreachable_home" AGENT_HOME="$unreachable_agent_home" \
  ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" PATH="$test_root/bin:/usr/bin:/bin" \
  ZF_WORKER_HOST=unreachable ZF_WORKER_REMOTE_ROOT="$unreachable_root/roots" ZF_TEST_REMOTE_ROOT="$unreachable_root" \
  ZF_WORKER_SSH_CONNECT_TIMEOUT=1 ZF_WORKER_SYNC_INTERVAL_SECONDS=0.05 WORKER_BACKEND=luna \
  WORKER_SCRATCH_ROOT="$unreachable_scratch" WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  LUNA_MIN=2 LUNA_PROC_MEMINFO="$unreachable_case/meminfo" LUNA_PROC_PSI_MEMORY="$unreachable_case/psi" \
  LUNA_WORKER_SLICE_DIR="$unreachable_case/no-slice" FAKE_REMOTE_LUNA=1 REAL_LUNA_SCRIPT="$script_dir/luna" \
  bash "$worker_script" remote-unreachable "$unreachable_worktree" "$unreachable_prompt" \
  > "$unreachable_case.stdout" 2> "$unreachable_case.stderr" || remote_timeout=$?
[[ $remote_timeout == 0 ]] || fail "unreachable host run returned rc=$remote_timeout: $(cat "$unreachable_case.stderr")"
[[ ! -e "$unreachable_root/roots/remote-unreachable" ]] || fail 'unreachable host started a remote clone'
assert_file_contains "$unreachable_scratch/luna/remote-unreachable/events.jsonl" 'local.event'
printf 'PASS unreachable host is skipped promptly and local capacity runs the worker\n'

stop_case="$test_root/remote-stop"; stop_root="$test_root/fake-remote-stop"
stop_scratch="$stop_case/.scratch"; stop_worktree="$stop_case/worktree"; stop_prompt="$stop_case/brief.md"
stop_home="$stop_case/home"; stop_agent_home="$stop_case/agent-home"
mkdir -p "$stop_scratch/tmp" "$stop_scratch/luna" "$stop_worktree" "$stop_home" "$stop_agent_home"
make_fake_remote "$stop_root"
init_worker_repo "$stop_worktree"
git -C "$stop_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'stop remote brief\n' > "$stop_prompt"
env HOME="$stop_home" AGENT_HOME="$stop_agent_home" ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" \
  PATH="$test_root/bin:/usr/bin:/bin" ZF_WORKER_HOST=remote-one ZF_WORKER_REMOTE_ROOT="$stop_root/roots" \
  ZF_TEST_REMOTE_ROOT="$stop_root" ZF_TEST_REMOTE_CODEX_MODE=hang ZF_WORKER_SSH_CONNECT_TIMEOUT=1 \
  ZF_WORKER_SYNC_INTERVAL_SECONDS=0.05 WORKER_BACKEND=luna WORKER_SCRATCH_ROOT="$stop_scratch" \
  WORKER_STALL_SECONDS=60 WORKER_HEALTH_INTERVAL_SECONDS=0.05 FAKE_REMOTE_LUNA=1 \
  REAL_LUNA_SCRIPT="$script_dir/luna" CODEX_MODEL=gpt-6-luna timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-60}" \
  bash "$worker_script" remote-stop "$stop_worktree" "$stop_prompt" > "$stop_case.stdout" 2> "$stop_case.stderr" &
stop_worker_pid=$!
deadline=$((SECONDS + 60))
until [[ -e "$stop_root/remote-codex-started" && -s "$stop_scratch/luna/remote-stop/remote.scope" ]] || (( SECONDS >= deadline )); do sleep 0.05; done
[[ -e "$stop_root/remote-codex-started" ]] || fail 'remote stop fixture did not start Codex'
stop_rc=0
env WORKER_SCRATCH_ROOT="$stop_scratch" ZF_WORKER_STOP_QUIET=0.1 ZF_TEST_WORKER_STOP_SCRIPT="$script_dir/worker-stop" \
  ZF_TEST_REMOTE_ROOT="$stop_root" PATH="$test_root/bin:/usr/bin:/bin" zf-stop remote-stop \
  > "$stop_case.stop.stdout" 2> "$stop_case.stop.stderr" || stop_rc=$?
[[ $stop_rc == 0 && -e "$stop_root/remote-codex-stopped" ]] || fail 'zf-stop did not stop the remote run'
assert_file_contains "$stop_root/systemctl.log" '--user stop zf-remote-'
wait "$stop_worker_pid" 2>/dev/null || :
[[ ! -s "$stop_scratch/luna/remote-stop/events.jsonl" ]] || fail 'zf-stop continued locally after stopping remote admission'
printf 'PASS zf-stop stops the remote scope\n'

# The probe refuses a host whose backend is unusable, whose load5 is over its core count, or whose ssh
# user is root; choose then falls back to local (the host probe owns backend + load + root checks).
refuse_case="$test_root/remote-probe-refuse"; refuse_root="$test_root/fake-remote-refuse"
mkdir -p "$refuse_case"
make_fake_remote "$refuse_root"
refuse_choose() {
  local name=$1 backend=$2
  env PATH="$test_root/bin:/usr/bin:/bin" ZF_WORKER_REMOTE_ROOT="$refuse_root/roots" \
    ZF_TEST_REMOTE_ROOT="$refuse_root" ZF_WORKER_HOST=host-a \
    python3 "$test_root/bin/worker-remote.py" choose "$backend" > "$refuse_case/$name.out" 2> "$refuse_case/$name.err" || true
}
rm -f "$refuse_root/bin/zcode"
refuse_choose missing-backend zc
[[ $(cat "$refuse_case/missing-backend.out") == local ]] || fail 'choose did not fall back to local without zcode'
assert_file_contains "$refuse_case/missing-backend.err" 'skipping host-a: zc backend unusable: zcode not found on the remote host'
printf '#!/bin/sh\nexit 3\n' > "$refuse_root/bin/zcode"
chmod +x "$refuse_root/bin/zcode"
refuse_choose version-fails zc
[[ $(cat "$refuse_case/version-fails.out") == local ]] || fail 'choose did not fall back to local when zcode --version fails'
assert_file_contains "$refuse_case/version-fails.err" 'skipping host-a: zc backend unusable: timeout 10 zcode --version returned rc=3'
make_fake_remote "$refuse_root"
printf '9.5 9.5 9.5 1/1 1\n' > "$refuse_root/proc/loadavg"
refuse_choose high-load zc
[[ $(cat "$refuse_case/high-load.out") == local ]] || fail 'choose did not fall back to local above the load bound'
assert_file_contains "$refuse_case/high-load.err" 'skipping host-a: load5 9.5 is above 4 cores x 1'
printf '0.1 0.1 0.1 1/1 1\n' > "$refuse_root/proc/loadavg"
mkdir -p "$refuse_root/proc/self"
printf 'Uid:\t0\t0\t0\t0\n' > "$refuse_root/proc/self/status"
refuse_choose root-user zc
[[ $(cat "$refuse_case/root-user.out") == local ]] || fail 'choose did not fall back to local for a root remote user'
assert_file_contains "$refuse_case/root-user.err" 'skipping host-a: remote user is root'
rm -rf "$refuse_root/proc/self"
refuse_choose admitted zc
[[ $(cat "$refuse_case/admitted.out") == host-a ]] || fail 'choose did not select a usable host with a runnable zcode'
assert_file_contains "$refuse_case/admitted.err" 'worker-host: selected'
# The run-side probe (command_run, the second probe) writes its refusal to the run's placement.log too.
printf '9.5 9.5 9.5 1/1 1\n' > "$refuse_root/proc/loadavg"
refuse_run_rc=0
env PATH="$test_root/bin:/usr/bin:/bin" ZF_WORKER_REMOTE_ROOT="$refuse_root/roots" \
  ZF_TEST_REMOTE_ROOT="$refuse_root" ZF_WORKER_HOST=host-a WORKER_SCRATCH_ROOT="$refuse_case/scratch" \
  python3 "$test_root/bin/worker-remote.py" run host-a refuse-load "$refuse_case" /dev/null '' zc \
  >/dev/null 2>"$refuse_case/load-run.err" || refuse_run_rc=$?
[[ $refuse_run_rc == 75 ]] || fail "load-refused run returned rc=$refuse_run_rc instead of 75"
assert_file_contains "$refuse_case/scratch/luna/refuse-load/placement.log" \
  'worker-host: skipping host-a: load5 9.5 is above 4 cores x 1'
printf '0.1 0.1 0.1 1/1 1\n' > "$refuse_root/proc/loadavg"
printf 'PASS probe refuses a missing backend, load5 over cores and a root user; choose falls back to local, and a refused run logs the reason to placement.log\n'

# WORKER_BACKEND=zc with an admitted host hands off to the helper: the remote side starts bin/zc, whose
# zcode stub result syncs back as last.md/events/rc/codex.pid beside the placement record.
zc_remote_case="$test_root/remote-zc"; zc_remote_root="$test_root/fake-remote-zc"
zc_scratch="$zc_remote_case/.scratch"; zc_worktree="$zc_remote_case/worktree"; zc_prompt_file="$zc_remote_case/brief.md"
zc_home="$zc_remote_case/home"; zc_agent_home="$zc_remote_case/agent-home"
mkdir -p "$zc_scratch/tmp" "$zc_scratch/luna" "$zc_scratch/zc-src/bin" "$zc_worktree" "$zc_home" "$zc_agent_home"
make_fake_remote "$zc_remote_root"
printf '#!/bin/sh\nexit 0\n' > "$zc_scratch/zc-src/bin/zcode"
chmod +x "$zc_scratch/zc-src/bin/zcode"
init_worker_repo "$zc_worktree"
git -C "$zc_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'remote zc brief\n' > "$zc_prompt_file"
zc_remote_rc=0
timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-60}" env ZF_WORKER_HOST=remote-one HOME="$zc_home" AGENT_HOME="$zc_agent_home" \
  ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" PATH="$test_root/bin:/usr/bin:/bin" \
  ZF_ZCODE_BIN="$zc_scratch/zc-src/bin/zcode" \
  ZF_WORKER_REMOTE_ROOT="$zc_remote_root/roots" ZF_TEST_REMOTE_ROOT="$zc_remote_root" \
  ZF_WORKER_SSH_CONNECT_TIMEOUT=1 ZF_WORKER_SYNC_INTERVAL_SECONDS=0.05 WORKER_BACKEND=zc \
  WORKER_SCRATCH_ROOT="$zc_scratch" WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  FAKE_REMOTE_ZC=1 REAL_ZC_SCRIPT="$script_dir/zc" \
  bash "$worker_script" remote-zc "$zc_worktree" "$zc_prompt_file" \
  > "$zc_remote_case.stdout" 2> "$zc_remote_case.stderr" || zc_remote_rc=$?
[[ $zc_remote_rc == 0 ]] || fail "remote zc run returned rc=$zc_remote_rc (details: $zc_remote_case.stderr)"
zc_dir="$zc_scratch/luna/remote-zc"
assert_file_contains "$zc_dir/last.md" 'remote zc stub ran'
assert_file_contains "$zc_dir/events.jsonl" '"type":"result"'
[[ $(cat "$zc_dir/rc") == 0 && -s "$zc_dir/codex.pid" ]] || fail 'remote zc run did not sync rc and codex.pid'
[[ $(cat "$zc_dir/remote.host") == remote-one ]] || fail 'remote zc run did not record the chosen host'
assert_file_contains "$zc_dir/placement.log" 'worker-host: selected'
assert_file_contains "$zc_remote_root/systemctl.log" 'set-property --runtime zf-remote.slice CPUWeight=20'
printf 'PASS WORKER_BACKEND=zc with an admitted host hands off and starts bin/zc on the remote side\n'

# `zcode --version` returns 0 on a host where zcode is installed but not logged in, so the zc probe proves the login
# with one prompt. A stub whose prompt answers turn.failed refuses the host: the skipping line names the probe, the
# run falls back to the local zc lane, and no zc breaker file appears (a refused probe is not a zc failure).
login_refused_case="$test_root/zc-login-refused"; login_refused_root="$test_root/fake-remote-zc-login-refused"
login_refused_scratch="$login_refused_case/.scratch"; login_refused_worktree="$login_refused_case/worktree"
login_refused_prompt="$login_refused_case/brief.md"; login_refused_home="$login_refused_case/home"
login_refused_agent_home="$login_refused_case/agent-home"
mkdir -p "$login_refused_scratch/tmp" "$login_refused_scratch/luna" "$login_refused_scratch/zc-src/bin" \
  "$login_refused_worktree" "$login_refused_home" "$login_refused_agent_home"
make_fake_remote "$login_refused_root"
cat > "$login_refused_root/bin/zcode" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == --version ]]; then exit 0; fi
printf '%s\n' '{"type":"turn.failed","error":{"code":"authentication_error","message":"Authentication failed (401)"}}'
EOF
chmod +x "$login_refused_root/bin/zcode"
printf '#!/bin/sh\nexit 0\n' > "$login_refused_scratch/zc-src/bin/zcode"
chmod +x "$login_refused_scratch/zc-src/bin/zcode"
init_worker_repo "$login_refused_worktree"
git -C "$login_refused_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'refused login brief\n' > "$login_refused_prompt"
login_refused_rc=0
  timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-60}" env ZF_WORKER_HOST=zc-login-refused HOME="$login_refused_home" \
  AGENT_HOME="$login_refused_agent_home" ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" \
  PATH="$test_root/bin:/usr/bin:/bin" ZF_ZCODE_BIN="$login_refused_scratch/zc-src/bin/zcode" \
  ZF_WORKER_REMOTE_ROOT="$login_refused_root/roots" ZF_TEST_REMOTE_ROOT="$login_refused_root" \
  ZF_WORKER_SSH_CONNECT_TIMEOUT=1 ZF_WORKER_SYNC_INTERVAL_SECONDS=0.05 WORKER_BACKEND=zc \
  WORKER_SCRATCH_ROOT="$login_refused_scratch" WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
  FAKE_ZC_MODE=success \
  bash "$worker_script" zc-login-refused "$login_refused_worktree" "$login_refused_prompt" \
  > "$login_refused_case.stdout" 2> "$login_refused_case.stderr" || login_refused_rc=$?
[[ $login_refused_rc == 0 ]] || fail "login-refused run returned rc=$login_refused_rc (details: $login_refused_case.stderr)"
login_refused_dir="$login_refused_scratch/luna/zc-login-refused"
[[ $(cat "$login_refused_dir/backend") == zc ]] || fail 'a refused login probe did not keep the run on the zc lane'
assert_file_contains "$login_refused_dir/placement.log" \
  'worker-host: skipping zc-login-refused: zcode login probe failed (turn.failed)'
assert_file_contains "$login_refused_dir/last.md" 'success from zc'
[[ ! -e "$login_refused_scratch/tmp/zc-breaker" ]] || fail 'a refused login probe wrote the zc breaker file'
printf 'PASS a login probe that answers turn.failed refuses the host, runs locally and writes no breaker\n'

# A passed login probe is cached per host (15 minutes): the choose probe and the run-side probe of one launch, plus
# a whole second launch inside the window, send exactly one prompt (the stub counts every prompt it answers).
login_ok_case="$test_root/zc-login-cache"; login_ok_root="$test_root/fake-remote-zc-login-cache"
login_ok_scratch="$login_ok_case/.scratch"; login_ok_worktree="$login_ok_case/worktree"
login_ok_prompt="$login_ok_case/brief.md"; login_ok_home="$login_ok_case/home"; login_ok_agent_home="$login_ok_case/agent-home"
mkdir -p "$login_ok_scratch/tmp" "$login_ok_scratch/luna" "$login_ok_scratch/zc-src/bin" \
  "$login_ok_worktree" "$login_ok_home" "$login_ok_agent_home"
make_fake_remote "$login_ok_root"
printf '#!/bin/sh\nexit 0\n' > "$login_ok_scratch/zc-src/bin/zcode"
chmod +x "$login_ok_scratch/zc-src/bin/zcode"
init_worker_repo "$login_ok_worktree"
git -C "$login_ok_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'cached login brief\n' > "$login_ok_prompt"
for key in zc-login-cache-a zc-login-cache-b; do
  login_ok_rc=0
  timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-60}" env ZF_WORKER_HOST=zc-login-ok HOME="$login_ok_home" \
    AGENT_HOME="$login_ok_agent_home" ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" \
    PATH="$test_root/bin:/usr/bin:/bin" ZF_ZCODE_BIN="$login_ok_scratch/zc-src/bin/zcode" \
    ZF_WORKER_REMOTE_ROOT="$login_ok_root/roots" ZF_TEST_REMOTE_ROOT="$login_ok_root" \
    ZF_WORKER_SSH_CONNECT_TIMEOUT=1 ZF_WORKER_SYNC_INTERVAL_SECONDS=0.05 WORKER_BACKEND=zc \
    WORKER_SCRATCH_ROOT="$login_ok_scratch" WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
    FAKE_REMOTE_ZC=1 REAL_ZC_SCRIPT="$script_dir/zc" \
    bash "$worker_script" "$key" "$login_ok_worktree" "$login_ok_prompt" \
    > "$login_ok_case.$key.stdout" 2> "$login_ok_case.$key.stderr" || login_ok_rc=$?
  [[ $login_ok_rc == 0 ]] || fail "cached-login run $key returned rc=$login_ok_rc (details: $login_ok_case.$key.stderr)"
done
[[ $(wc -l < "$login_ok_root/zcode-probe.log") == 1 ]] || fail 'the login prompt was not sent exactly once inside the cache window'
[[ $(awk '{print $2}' "$login_ok_scratch/tmp/zc-login/zc-login-ok") == ok ]] || fail 'the passed login probe was not cached'
assert_file_contains "$login_ok_scratch/luna/zc-login-cache-b/last.md" 'remote zc stub ran'
assert_file_contains "$login_ok_scratch/luna/zc-login-cache-b/placement.log" 'worker-host: selected'
printf 'PASS a passed login probe is cached: two launches, choose plus run-side probes, one prompt\n'

factory_remote_test="$test_root/factory-remote"
mkdir -p "$factory_remote_test"
factory_host="$factory_remote_test/host"
alpha_state="$factory_remote_test/alpha-state"
beta_state="$factory_remote_test/beta-state"
alpha_repo="$alpha_state/checkout"
beta_repo="$beta_state/checkout"
alpha_host_state="$alpha_state/hosts/host-one"
beta_host_state="$beta_state/hosts/host-one"
factory_registry="$factory_host/factories.json"
factory_prompt="$factory_remote_test/prompt.md"
shared_scratch="$factory_remote_test/shared-scratch"
mkdir -p "$factory_host" "$alpha_repo" "$beta_repo"
for factory_repo in "$alpha_repo" "$beta_repo"; do
  git -C "$factory_repo" init -q
  git -C "$factory_repo" config user.name factory-test
  git -C "$factory_repo" config user.email factory-test@example.invalid
  git -C "$factory_repo" commit --allow-empty -qm initial
done
git -C "$alpha_repo" remote add origin git@github.com:owner/alpha-target.git
git -C "$beta_repo" remote add origin git@github.com:owner/beta-target.git
jq -n --arg alpha "$alpha_state" --arg beta "$beta_state" \
  '{schema_version:1,factories:[
    {name:"alpha",target_repository:"owner/alpha-target",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"stable",state_root:$alpha,control_record:($alpha+"/PAUSE")},
    {name:"beta",target_repository:"owner/beta-target",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"candidate",state_root:$beta,control_record:($beta+"/PAUSE")}]}' \
  > "$factory_registry"
printf 'factory worker state\n' > "$factory_prompt"
factory_worker_rc=0
factory_worker_output="$(timeout "${WORKER_TEST_RUN_TIMEOUT:-60}" env -u ZF_FACTORY_NAME HOME="$test_root/home" AGENT_HOME="$factory_host" \
  ZF_HOST_ID=host-one ZF_FACTORY_CONFIG_FILE="$factory_registry" WORKER_SCRATCH_ROOT="$shared_scratch" \
  bash "$worker_script" missing-identity "$alpha_repo" "$factory_prompt" 2>&1)" || factory_worker_rc=$?
[[ "$factory_worker_rc" != 0 && "$factory_worker_output" == *'factory <unset>: identity is required'* ]] \
  || fail "worker accepted a missing factory identity: $factory_worker_output"
[[ ! -d "$shared_scratch" && ! -d "$alpha_host_state/scratch" ]] || fail 'a missing worker identity created scratch state'
git -C "$alpha_repo" remote set-url origin git@github.com:owner/beta-target.git
factory_worker_rc=0
factory_worker_output="$(timeout "${WORKER_TEST_RUN_TIMEOUT:-60}" env HOME="$test_root/home" AGENT_HOME="$factory_host" ZF_FACTORY_NAME=alpha \
  ZF_REPO=ZenoWangzy/zenoforge \
  ZF_HOST_ID=host-one ZF_FACTORY_CONFIG_FILE="$factory_registry" WORKER_SCRATCH_ROOT="$shared_scratch" \
  bash "$worker_script" alpha-mismatch "$alpha_repo" "$factory_prompt" 2>&1)" || factory_worker_rc=$?
[[ "$factory_worker_rc" != 0 && "$factory_worker_output" == *'factory alpha: target checkout does not match configured repository owner/alpha-target'* ]] \
  || fail "worker did not reject an identity-mismatched target before starting: $factory_worker_output"
[[ ! -d "$alpha_host_state/scratch" && ! -d "$shared_scratch" ]] || fail 'a mismatched worker target created scratch state'
git -C "$alpha_repo" remote set-url origin git@github.com:owner/alpha-target.git
for factory_name in alpha beta; do
  factory_state="$alpha_state"
  factory_repo="$alpha_repo"
  [[ "$factory_name" != beta ]] || { factory_state="$beta_state"; factory_repo="$beta_repo"; }
  if [[ "$factory_name" == beta ]]; then git -C "$factory_repo" remote set-url origin git@github.com:owner/beta-target.git; fi
  factory_worker_rc=0
  factory_worker_output="$(timeout "${WORKER_TEST_RUN_TIMEOUT:-60}" env HOME="$test_root/home" AGENT_HOME="$factory_host" \
    ZF_REPO=ZenoWangzy/zenoforge ZF_HOST_ID=host-one ZF_FACTORY_NAME="$factory_name" ZF_FACTORY_CONFIG_FILE="$factory_registry" \
    WORKER_SCRATCH_ROOT="$shared_scratch" WORKER_HEALTH_INTERVAL_SECONDS=0 \
    bash "$worker_script" "$factory_name-worker" "$factory_repo" "$factory_prompt" 2>&1)" || factory_worker_rc=$?
  [[ "$factory_worker_rc" != 0 && "$factory_worker_output" == *'invalid health timeout or interval'* ]] \
    || fail "$factory_name worker fixture did not stop after preparing its isolated state: $factory_worker_output"
  factory_host_state="$alpha_host_state"
  [[ "$factory_name" != beta ]] || factory_host_state="$beta_host_state"
  [[ -d "$factory_host_state/scratch/luna/$factory_name-worker" ]] || fail "$factory_name worker did not use its host identity scratch root"
done
[[ ! -d "$shared_scratch" ]] || fail 'configured factories reused caller scratch state'
remote_inner_root="$factory_remote_test/remote-inner"
remote_inner_rc=0
remote_inner_output="$(env -u ZF_FACTORY_CONFIG_FILE HOME="$test_root/home" AGENT_HOME="$remote_inner_root" ZF_FACTORY_NAME=alpha \
  ZF_WORKER_REMOTE_INNER=1 WORKER_SCRATCH_ROOT="$remote_inner_root/scratch" WORKER_HEALTH_INTERVAL_SECONDS=0 \
  bash "$worker_script" remote-inner "$alpha_repo" "$factory_prompt" 2>&1)" || remote_inner_rc=$?
[[ "$remote_inner_rc" != 0 && "$remote_inner_output" == *'invalid health timeout or interval'* ]] \
  || fail "remote worker did not keep its factory identity without the host registry: $remote_inner_output"
[[ "$(cat "$remote_inner_root/scratch/luna/remote-inner/placement.log")" == *'factory=alpha'* ]] \
  || fail 'remote worker placement log lost the factory identity'
default_remote_inner_root="$factory_remote_test/default-remote-inner"
default_remote_inner_rc=0
default_remote_inner_output="$(env HOME="$test_root/home" AGENT_HOME="$factory_host" ZF_FACTORY_CONFIG_FILE="$factory_registry" \
  ZF_FACTORY_NAME=default ZF_WORKER_REMOTE_INNER=1 WORKER_SCRATCH_ROOT="$default_remote_inner_root/scratch" \
  WORKER_HEALTH_INTERVAL_SECONDS=0 bash "$worker_script" default-remote-inner "$alpha_repo" "$factory_prompt" 2>&1)" \
  || default_remote_inner_rc=$?
[[ "$default_remote_inner_rc" != 0 && "$default_remote_inner_output" == *'invalid health timeout or interval'* ]] \
  || fail "default remote worker did not bypass the remote host registry: $default_remote_inner_output"
[[ "$(cat "$default_remote_inner_root/scratch/luna/default-remote-inner/placement.log")" == *'factory=default'* ]] \
  || fail 'default remote worker placement log changed its factory identity'
[[ -d "$default_remote_inner_root/scratch/factory-state/metrics/pending-units" && ! -d "$factory_host/metrics" ]] \
  || fail 'default remote worker ROI state was shared with the remote host'
python3 - "$script_dir/worker-remote.py" "$factory_remote_test" <<'PY'
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import sys

sys.path.insert(0, str(Path(sys.argv[1]).parent))
import worker_remote_login
spec = importlib.util.spec_from_file_location("worker_remote", sys.argv[1])
remote = importlib.util.module_from_spec(spec)
spec.loader.exec_module(remote)
root = Path(sys.argv[2])
os.environ["AGENT_HOME"] = str(root / "agent-home")
os.environ["ZF_FACTORY_CONFIG_FILE"] = str(root / "host/factories.json")
os.environ["WORKER_SCRATCH_ROOT"] = str(root / "scratch")
os.environ.pop("ZF_WORKER_REMOTE_INNER", None)
probes = []
worker_remote_login.run_probe = lambda host, remote_call, timeout: probes.append(host) or "ok"
os.environ.pop("ZF_FACTORY_NAME", None)
missing_scratch = root / "missing-identity-scratch"
os.environ["WORKER_SCRATCH_ROOT"] = str(missing_scratch)
try:
    remote.command_run("worker-a", "same-ticket", str(root), str(root / "prompt"), "", "luna", "")
except ValueError as error:
    assert "factory identity" in str(error)
else:
    raise AssertionError("remote run accepted a missing factory identity")
assert not missing_scratch.exists()
os.environ["WORKER_SCRATCH_ROOT"] = str(root / "scratch")
for name in ("alpha", "beta"):
    os.environ["ZF_FACTORY_NAME"] = name
    assert remote.probe_zc_login("worker-a") is None
assert probes == ["worker-a", "worker-a"]
assert (root / "scratch/tmp/zc-login/alpha/worker-a").is_file()
assert (root / "scratch/tmp/zc-login/beta/worker-a").is_file()
assert remote.scope_name("same-ticket", "alpha") != remote.scope_name("same-ticket", "beta")
os.environ["ZF_WORKER_REMOTE_INNER"] = "1"
os.environ["ZF_FACTORY_NAME"] = "alpha"
assert remote.factory_identity() == "alpha"
os.environ["ZF_FACTORY_NAME"] = "default"
assert remote.factory_identity() == "default"
os.environ.pop("ZF_WORKER_REMOTE_INNER")
remote.probe = lambda *args, **kwargs: (None, "load is above capacity")
os.environ["ZF_FACTORY_NAME"] = "alpha"
os.environ["ZF_WORKER_HOST"] = "worker-a"
chosen, placement = io.StringIO(), io.StringIO()
with contextlib.redirect_stdout(chosen), contextlib.redirect_stderr(placement):
    assert remote.command_choose("luna") == 0
assert chosen.getvalue().strip() == "local"
assert "factory=alpha" in placement.getvalue()
os.environ["ZF_FACTORY_NAME"] = "beta"
run_output = root / "run-scratch"
os.environ["WORKER_SCRATCH_ROOT"] = str(run_output)
with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
    assert remote.command_run("worker-a", "same-ticket", str(root), str(root / "prompt"), "", "luna", "") == 75
assert "factory=beta" in (run_output / "luna/same-ticket/placement.log").read_text()
PY

fallback_root="$factory_remote_test/fallback-scratch"
fallback_bin="$factory_remote_test/fallback-bin"
mkdir -p "$fallback_bin" "$fallback_root/luna/fallback-ticket"
cat > "$fallback_bin/python3" <<'PY'
#!/usr/bin/env bash
mkdir -p "$WORKER_SCRATCH_ROOT/luna/$4"
printf '%s\n' 'remote host refused' > "$WORKER_SCRATCH_ROOT/luna/$4/remote-refused"
exit 75
PY
chmod +x "$fallback_bin/python3"
fallback_rc=0
fallback_output="$(env PATH="$fallback_bin:/usr/bin:/bin" WORKER_SCRATCH_ROOT="$fallback_root" \
  ZF_WORKER_HOST=worker-a ZF_FACTORY_NAME=alpha bash -c \
  'set -uo pipefail; source "$1"; worker_remote_handoff luna "$WORKER_SCRATCH_ROOT/luna/fallback-ticket" fallback-ticket /tmp /dev/null "" ""' \
  _ "$script_dir/../lib.d/worker-remote-handoff.sh" 2>&1)" || fallback_rc=$?
[[ "$fallback_rc" == 1 && "$fallback_output" == *'factory=alpha'* ]] \
  || fail "remote fallback did not retain the selected factory identity: $fallback_output"
printf 'PASS remote placement caches, admission, refusal and fallback stay factory-scoped\n'

health_wake_root="$test_root/health-wake"
health_wake_bin="$health_wake_root/bin"
health_wake_worktree="$health_wake_root/worktree"
health_wake_scratch="$health_wake_root/.scratch"
health_wake_prompt="$health_wake_root/brief.md"
health_wake_key=health-wake
health_wake_started="$health_wake_root/health-sleep-started"
health_wake_sleep_pid="$test_root/health-sleep.pid"
mkdir -p "$health_wake_bin" "$health_wake_worktree" "$health_wake_scratch"
init_worker_repo "$health_wake_worktree"
git -C "$health_wake_worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf 'exit when the worker reaches its health interval wait\n' > "$health_wake_prompt"
cat > "$health_wake_bin/sleep" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == "$ZF_TEST_HEALTH_INTERVAL_SECONDS" ]]; then
  printf '%s\n' "$$" > "$ZF_TEST_HEALTH_SLEEP_PID"
  printf '%s\n' "$(/usr/bin/date +%s%N)" > "$ZF_TEST_HEALTH_SLEEP_STARTED"
fi
exec /usr/bin/sleep "$@"
EOF
chmod +x "$health_wake_bin/sleep"
health_wake_rc=0
timeout --signal=TERM --kill-after=1 "${WORKER_TEST_RUN_TIMEOUT:-30}" env -u ZF_ZCODE_BIN -u ZCODE_BIN \
  HOME="$test_root/home" AGENT_HOME="$test_root/agent-home" \
  ZF_ENGINE_DIR="$test_root" ZF_CONFIG_ROOT="$test_root/config-root" \
  PATH="$health_wake_bin:$test_root/bin:/usr/bin:/bin" \
  WORKER_SCRATCH_ROOT="$health_wake_scratch" WORKER_BACKEND=luna WORKER_STALL_SECONDS=120 \
  WORKER_HEALTH_INTERVAL_SECONDS=30 ZF_TEST_HEALTH_INTERVAL_SECONDS=30 \
  ZF_TEST_HEALTH_SLEEP_STARTED="$health_wake_started" ZF_TEST_HEALTH_SLEEP_PID="$health_wake_sleep_pid" \
  FAKE_LUNA_MODE=exit_during_health_interval FAKE_ZC_MODE=success \
  bash "$worker_script" "$health_wake_key" "$health_wake_worktree" "$health_wake_prompt" \
  > "$health_wake_root.stdout" 2> "$health_wake_root.stderr" || health_wake_rc=$?
[[ $health_wake_rc == 23 ]] || fail "backend exit during the health interval returned $health_wake_rc, expected 23"
[[ -s $health_wake_started && -s $health_wake_sleep_pid ]] || fail 'health wait fixture did not start its interval sleep'
health_wake_started_ns=$(cat "$health_wake_started")
health_wake_finished_ns=$(/usr/bin/date +%s%N)
health_wake_elapsed_ms=$(((health_wake_finished_ns - health_wake_started_ns) / 1000000))
(( health_wake_elapsed_ms < 2000 )) || fail "backend exit was detected after ${health_wake_elapsed_ms} ms"
[[ $(cat "$health_wake_scratch/luna/$health_wake_key/rc") == 23 ]] || fail 'worker did not persist the backend exit status'
rm -f "$health_wake_sleep_pid"
printf 'PASS backend exit during the health interval is detected within 2 seconds (%s ms)\n' "$health_wake_elapsed_ms"
