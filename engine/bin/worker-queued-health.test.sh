#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

engine_bin="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/worker-queued"
fixture_bin="$fixture/bin"
shim_bin="$fixture/shims"
scratch="$fixture/scratch"
agent_home="$fixture/agent-home"
home="$fixture/home"
key=queued-health
command_log="$fixture/commands.log"
capture="$fixture/capture"
capture_done="$fixture/capture-done"
first_sleep="$fixture/first-sleep"
backend_release="$fixture/backend-release"
worktree="$fixture/worktree"
prompt="$fixture/brief.md"

mkdir -p "$fixture_bin" "$shim_bin" "$fixture/config-root" "$scratch/tmp" "$agent_home" "$home" "$worktree"
cp "$engine_bin/worker" "$fixture_bin/worker"
cat > "$fixture/config.sh" <<'CONFIG'
zf_zcode_bin_argv() { return 0; }
CONFIG
cat > "$fixture_bin/luna" <<'BACKEND'
#!/usr/bin/env bash
set -uo pipefail
key=$1
d="${WORKER_SCRATCH_ROOT:?}/luna/$key"
: > "$d/gate-wait"
while [[ ! -e ${FAKE_CAPACITY_GATE_RELEASE_FILE:?} ]]; do read -r -t 0.05 _ || true; done
[[ ! -s "$d/codex.pid" ]] || exit 2
rm -f -- "$d/gate-wait"
BACKEND
chmod +x "$fixture_bin/luna"
printf 'Kind: read-only\nReport: %s/report.md\n' "$fixture" > "$prompt"

cat > "$shim_bin/command-shim" <<'SHIM'
#!/bin/bash
name=${0##*/}
gate_dir="${WORKER_SCRATCH_ROOT:?}/luna/${WORKER_HEALTH_KEY:?}"
if [[ -e ${WORKER_HEALTH_CAPTURE:-} && ! -e ${WORKER_HEALTH_CAPTURE_DONE:-} && -e "$gate_dir/gate-wait" ]]; then
  printf '%s\n' "$name" >> "$WORKER_HEALTH_COMMAND_LOG"
fi
if [[ $name == sleep && ${1:-} == 1 ]]; then
  if [[ ! -e ${WORKER_HEALTH_FIRST_SLEEP:-} ]]; then
    : > "$WORKER_HEALTH_FIRST_SLEEP"
    : > "$WORKER_HEALTH_CAPTURE"
  elif [[ -e ${WORKER_HEALTH_CAPTURE:-} && ! -e ${WORKER_HEALTH_CAPTURE_DONE:-} && -e "$gate_dir/gate-wait" ]]; then
    : > "$WORKER_HEALTH_CAPTURE_DONE"
    : > "$FAKE_CAPACITY_GATE_RELEASE_FILE"
  fi
fi
real_command=$(PATH=/usr/bin:/bin type -P "$name") || exit 127
exec "$real_command" "$@"
SHIM
chmod +x "$shim_bin/command-shim"
for command_name in awk bash cat date env find git grep head jq mkdir mkfifo mv node python3 readlink rm sed setsid sleep sort stat tail touch timeout wc; do
  if command -v "$command_name" >/dev/null 2>&1; then ln -s command-shim "$shim_bin/$command_name"; fi
done

rc=0
timeout --signal=TERM --kill-after=1 15 env \
  HOME="$home" AGENT_HOME="$agent_home" \
  ZF_ENGINE_DIR="$fixture" ZF_CONFIG_ROOT="$fixture/config-root" ZF_WORKER_HOST=local \
  WORKER_BACKEND=luna WORKER_SCRATCH_ROOT="$scratch" WORKER_STALL_SECONDS=30 \
  WORKER_HEALTH_INTERVAL_SECONDS=1 CODEX_MODEL=gpt-6-luna PATH="$shim_bin:/usr/bin:/bin" \
  WORKER_HEALTH_KEY="$key" WORKER_HEALTH_CAPTURE="$capture" \
  WORKER_HEALTH_CAPTURE_DONE="$capture_done" WORKER_HEALTH_FIRST_SLEEP="$first_sleep" \
  WORKER_HEALTH_COMMAND_LOG="$command_log" FAKE_CAPACITY_GATE_RELEASE_FILE="$backend_release" \
  bash "$fixture_bin/worker" "$key" "$worktree" "$prompt" \
  > "$fixture/stdout" 2> "$fixture/stderr" || rc=$?

[[ $rc == 0 ]] || { printf 'FAIL worker returned rc=%s\n' "$rc" >&2; exit 1; }
[[ -e "$first_sleep" && -e "$capture_done" ]] || { printf 'FAIL queued health iteration did not reach its measured wake\n' >&2; exit 1; }
[[ -s "$command_log" ]] || { printf 'FAIL queued health iteration did not record its sleep command\n' >&2; exit 1; }
while IFS= read -r command_name; do
  [[ $command_name == sleep ]] || { printf 'FAIL queued health iteration ran external command %s\n' "$command_name" >&2; exit 1; }
done < "$command_log"
[[ ! -e "$scratch/luna/$key/codex.pid" ]] || { printf 'FAIL queued backend created codex.pid\n' >&2; exit 1; }
printf 'PASS queued worker health wake runs only sleep while gate-wait is present and codex.pid is absent\n'
