#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$test_env_root/multi-factory"
host_home="$fixture/host"
alpha_state="$fixture/alpha"
beta_state="$fixture/beta"
config="$host_home/factories.json"
export ZF_REPO=ZenoWangzy/zenoforge
mkdir -p "$host_home" "$alpha_state/checkout" "$beta_state/checkout"
for repo in alpha beta; do
  state="$fixture/$repo"
  git -C "$state/checkout" init -q
  git -C "$state/checkout" remote add origin "https://github.com/owner/$repo-target.git"
  ln -s "$engine" "$state/engine-live"
done
jq -n --arg alpha "$alpha_state" --arg beta "$beta_state" \
  '{schema_version:1,factories:[
    {name:"alpha",target_repository:"owner/alpha-target",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"candidate",state_root:$alpha,control_record:($alpha+"/PAUSE")},
    {name:"beta",target_repository:"owner/beta-target",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"stable",state_root:$beta,control_record:($beta+"/PAUSE")}
  ]}' > "$config"
factory_runtime() {
  env HOME="$HOME" AGENT_HOME="$host_home" ZF_HOST_ID="$2" ZF_FACTORY_CONFIG_FILE="$config" \
    ZF_FACTORY_NAME="$1" ZF_ENGINE_DIR="$engine" ZF_COORD=on \
    bash -c 'source "$1/mac-autopilot/runtime-env.sh"; state=active; [[ -e "$AUTOPILOT_PAUSE_FILE" ]] && state=paused; printf "%s|%s|%s|%s|%s|%s|%s\n" "$ZF_FACTORY_NAME" "$MAC_AUTOPILOT_ROOT" "$AUTOPILOT_PAUSE_FILE" "$MAC_AUTOPILOT_SUPERVISOR_DIR" "$MAC_AUTOPILOT_RUNTIME_DIR" "$ZF_ENGINE_LIVE" "$state"' _ "$engine"
}
factory_library() {
  env HOME="$HOME" AGENT_HOME="$host_home" ZF_HOST_ID="$2" ZF_FACTORY_CONFIG_FILE="$config" \
    ZF_FACTORY_NAME="$1" ZF_ENGINE_DIR="$engine" ZF_COORD=on MODEL_POLICY_SOURCE_CHECK_ONLY=1 \
    bash -c 'source "$1/lib.sh"; state=active; manual_pause_is_valid && state=paused; printf "%s|%s|%s|%s|%s|%s|%s|%s|%s\n" "$ZF_FACTORY_NAME" "$REPO_DIR" "$PAUSE_FILE" "$LOCK_FILE" "$MERGE_LOCK_FILE" "$COORD_DIR" "$(coord_issue_key 512)" "$(coord_unit_key issue-512)" "$state"' _ "$engine"
}
factory_feeder() {
  env HOME="$HOME" AGENT_HOME="$host_home" ZF_HOST_ID="$2" ZF_FACTORY_CONFIG_FILE="$config" \
    ZF_FACTORY_NAME="$1" ZF_ENGINE_DIR="$engine" FACTORY_LAUNCH_LOG="$fixture/launches.log" \
    bash -c 'source <(sed '\''/^tick=0/,$d'\'' "$1/factory/feeder.sh"); if [[ "${2:-}" == dispatch ]]; then dispatch_queued; else printf "%s|%s\n" "$F" "$S"; fi' _ "$engine" "${3:-}"
}
factory_watch() {
  env HOME="$HOME" AGENT_HOME="$host_home" ZF_HOST_ID="$2" ZF_FACTORY_CONFIG_FILE="$config" \
    ZF_FACTORY_NAME="$1" ZF_ENGINE_DIR="$engine" \
    bash -c 'source <(sed '\''/^while true/,$d'\'' "$1/factory/watch.sh"); watch_once' _ "$engine"
}
printf '%s\n' 'operator pause' > "$alpha_state/PAUSE"
alpha_one="$(factory_runtime alpha host-one)"
beta_one="$(factory_runtime beta host-one)"
alpha_two="$(factory_runtime alpha host-two)"
[[ "$alpha_one" == "alpha|$alpha_state/checkout|$alpha_state/PAUSE|$alpha_state/.scratch-supervisor|$alpha_state/hosts/host-one/.scratch-supervisor/autopi|$alpha_state/engine-live|paused" ]]
[[ "$beta_one" == "beta|$beta_state/checkout|$beta_state/PAUSE|$beta_state/.scratch-supervisor|$beta_state/hosts/host-one/.scratch-supervisor/autopi|$beta_state/engine-live|active" ]]
[[ "$alpha_two" == "alpha|$alpha_state/checkout|$alpha_state/PAUSE|$alpha_state/.scratch-supervisor|$alpha_state/hosts/host-two/.scratch-supervisor/autopi|$alpha_state/engine-live|paused" ]]
alpha_lib_one="$(factory_library alpha host-one)"
beta_lib_one="$(factory_library beta host-one)"
alpha_lib_two="$(factory_library alpha host-two)"
[[ "$alpha_lib_one" == "alpha|$alpha_state/checkout|$alpha_state/PAUSE|$alpha_state/lock|$alpha_state/merge-lock|$alpha_state/hosts/host-one/coord/claims|f-alpha-i-512|f-alpha-u-issue-512|paused" ]]
[[ "$beta_lib_one" == "beta|$beta_state/checkout|$beta_state/PAUSE|$beta_state/lock|$beta_state/merge-lock|$beta_state/hosts/host-one/coord/claims|f-beta-i-512|f-beta-u-issue-512|active" ]]
[[ "$alpha_lib_two" == "alpha|$alpha_state/checkout|$alpha_state/PAUSE|$alpha_state/lock|$alpha_state/merge-lock|$alpha_state/hosts/host-two/coord/claims|f-alpha-i-512|f-alpha-u-issue-512|paused" ]]
unlink "$alpha_state/PAUSE"
[[ "$(factory_runtime alpha host-one)" == "alpha|$alpha_state/checkout|$alpha_state/PAUSE|$alpha_state/.scratch-supervisor|$alpha_state/hosts/host-one/.scratch-supervisor/autopi|$alpha_state/engine-live|active" ]]
[[ "$(factory_library alpha host-one)" == "alpha|$alpha_state/checkout|$alpha_state/PAUSE|$alpha_state/lock|$alpha_state/merge-lock|$alpha_state/hosts/host-one/coord/claims|f-alpha-i-512|f-alpha-u-issue-512|active" ]]
[[ "$(factory_library beta host-one)" == "$beta_lib_one" ]]
alpha_feeder_one="$(factory_feeder alpha host-one)"
alpha_feeder_two="$(factory_feeder alpha host-two)"
beta_feeder_one="$(factory_feeder beta host-one)"
[[ "$alpha_feeder_one" == "$alpha_state/scratch/factory|$alpha_state/hosts/host-one/scratch" ]]
[[ "$alpha_feeder_two" == "$alpha_state/scratch/factory|$alpha_state/hosts/host-two/scratch" ]]
[[ "$beta_feeder_one" == "$beta_state/scratch/factory|$beta_state/hosts/host-one/scratch" ]]
for queue in "$alpha_state/scratch/factory" "$beta_state/scratch/factory"; do
  cat > "$queue/launch.sh" <<'EOF'
#!/usr/bin/env bash
if [[ "$ZF_FACTORY_NAME" == alpha && "$ZF_HOST_ID" == host-one ]]; then
  printf '%s|%s|%s\n' "$ZF_FACTORY_NAME" "$ZF_HOST_ID" "$2" >> "$FACTORY_LAUNCH_LOG.refused"
  exit 1
fi
printf '%s|%s|%s\n' "$ZF_FACTORY_NAME" "$ZF_HOST_ID" "$2" >> "$FACTORY_LAUNCH_LOG"
EOF
  chmod +x "$queue/launch.sh"
done
printf '%s\n' 'opt-i512 512 -' > "$alpha_state/scratch/factory/queue.txt"
printf '%s\n' 'opt-i512 512 -' > "$beta_state/scratch/factory/queue.txt"
touch "$alpha_state/scratch/factory/FEEDER-PAUSE"
factory_feeder beta host-one dispatch
[[ ! -s "$beta_state/scratch/factory/queue.txt" && "$(cat "$fixture/launches.log")" == 'beta|host-one|512' ]]
factory_feeder alpha host-one dispatch || :
[[ -s "$alpha_state/scratch/factory/queue.txt" ]]
rm "$alpha_state/scratch/factory/FEEDER-PAUSE"
factory_feeder alpha host-one dispatch || :
[[ -s "$alpha_state/scratch/factory/queue.txt" ]]
[[ "$(cat "$fixture/launches.log.refused")" == 'alpha|host-one|512' ]]
factory_feeder alpha host-two dispatch
[[ ! -s "$alpha_state/scratch/factory/queue.txt" ]]
[[ "$(wc -l < "$fixture/launches.log")" == 2 ]]
mkdir -p "$alpha_state/hosts/host-one/scratch/luna/opt-alpha-one" "$beta_state/hosts/host-one/scratch/luna/opt-beta-one"
for worker in "$alpha_state/hosts/host-one/scratch/luna/opt-alpha-one" "$beta_state/hosts/host-one/scratch/luna/opt-beta-one"; do
  printf '%s\n' 99999999 > "$worker/wrapper.pid"
  printf '%s\n' 0 > "$worker/rc"
  printf '%s\n' luna > "$worker/backend"
done
live_worker="$alpha_state/hosts/host-one/scratch/luna/opt-alpha-live"
mkdir -p "$live_worker"
printf '%s\n' "$BASHPID" > "$live_worker/wrapper.pid"
printf '%s\n' 0 > "$live_worker/rc"
printf '%s\n' luna > "$live_worker/backend"
tool_line='ERROR codex_core::tools::router: error=failed to parse function arguments: unknown field `text`, expected `title` or `options` at line 1 column 50'
question_worker="$alpha_state/hosts/host-one/scratch/luna/worker-question-parse"
mkdir -p "$question_worker"
printf '%s\n%s\n' "$tool_line" "$tool_line" > "$question_worker/stderr.log"
alpha_watch="$(factory_watch alpha host-one)"
beta_watch="$(factory_watch beta host-one)"
[[ "$alpha_watch" == *'EXIT factory=alpha opt-alpha-one rc=0 backend=luna'* && "$alpha_watch" != *opt-beta-one* ]]
[[ "$alpha_watch" == *'EXIT factory=alpha opt-alpha-live rc=0 backend=luna'* ]] || { printf '%s\n' 'factory watch waited for a live wrapper after rc was available' >&2; exit 1; }
[[ "$beta_watch" == *'EXIT factory=beta opt-beta-one rc=0 backend=luna'* && "$beta_watch" != *opt-alpha-one* ]]
[[ "$alpha_watch" == *"ALERT factory=alpha worker=worker-question-parse tool-line=$tool_line"* ]]
[[ "$(grep -Fc 'ALERT factory=alpha worker=worker-question-parse tool-line=' <<< "$alpha_watch")" == 1 ]]
alpha_watch_again="$(factory_watch alpha host-one)"
[[ "$alpha_watch_again" != *'tool-line='* ]]
worker_end_record='WORKER-END key=opt-alpha-live rc=0 processes_stopped=2 memory_freed_bytes=8192 stop_rc=0 scope_kept=0 run_pid=424242'
printf '%s\n' "$worker_end_record" > "$live_worker/worker-end.log"
alpha_watch_end="$(factory_watch alpha host-one)"
[[ "$alpha_watch_end" == *"$worker_end_record"* ]] || { printf '%s\n' 'factory watch missed the worker end record' >&2; exit 1; }
[[ "$(factory_watch alpha host-one)" != *"$worker_end_record"* ]] || { printf '%s\n' 'factory watch repeated a worker end record' >&2; exit 1; }
printf '%s\n' 'multi-factory.test.sh: pass'
