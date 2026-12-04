#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

engine_dir="$MAC_AUTOPILOT_ENV_ROOT/engine/mac-autopilot"
source "$engine_dir/scheduler.d/health-release.sh"

fail() { echo "ci-spend-log-retention.test.sh: $*" >&2; exit 1; }
fixture="$test_env_root/ci-spend-log-retention"
runtime="$fixture/runtime"
here="$fixture/health-code"
mkdir -p "$runtime" "$here" "$fixture/bin" "$fixture/repo"
printf 'fixture\n' > "$here/node_health.py"
printf 'fixture\n' > "$here/quota_spend.py"
printf 'fixture\n' > "$here/ci_spend.py"
cat > "$fixture/bin/python3" <<'PYTHON'
#!/usr/bin/env bash
if [[ "${1:-}" == "$HERE/ci_spend.py" ]]; then
  printf 'new sampler output\n'
fi
PYTHON
chmod +x "$fixture/bin/python3"

HERE="$here"
A="$runtime"
ROOT="$fixture/repo"
PAUSE_FILE="$fixture/PAUSE"
ZF_CI_SPEND_LOG_MAX_BYTES=20
PATH="$fixture/bin:$PATH"
export HERE A ROOT PAUSE_FILE ZF_CI_SPEND_LOG_MAX_BYTES PATH

printf 'active sampler output exceeds limit\n' > "$A/ci-spend.log"
printf 'previous generation\n' > "$A/ci-spend.log.1"
sleep 5 &
live_pid=$!
printf '%s\n' "$live_pid" > "$A/.ci-spend.pid"
run_node_health
[[ "$(cat "$A/ci-spend.log")" == 'active sampler output exceeds limit' ]] || fail 'a live sampler log was changed'
[[ "$(cat "$A/ci-spend.log.1")" == 'previous generation' ]] || fail 'a live sampler log was rotated'
kill "$live_pid" 2>/dev/null || :
wait "$live_pid" 2>/dev/null || :

sleep 0.05 &
completed_pid=$!
wait "$completed_pid"
printf '%s\n' "$completed_pid" > "$A/.ci-spend.pid"
printf 'completed sampler output exceeds limit\n' > "$A/ci-spend.log"
printf 'older generation\n' > "$A/ci-spend.log.1"
run_node_health
sampler_pid="$(cat "$A/.ci-spend.pid")"
wait "$sampler_pid"
[[ "$(cat "$A/ci-spend.log.1")" == 'completed sampler output exceeds limit' ]] || fail 'completed sampler output was not moved to one generation'
[[ "$(cat "$A/ci-spend.log")" == 'new sampler output' ]] || fail 'the new sampler did not write to the active log'
[[ ! -e "$A/ci-spend.log.2" ]] || fail 'rotation retained more than one generation'

printf '%s\n' 'ok - CI spend logs rotate only after the sampler completes'
