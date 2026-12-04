#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
target="$test_env_root/target"
runtime="$test_env_root/scheduler"
mkdir -p "$target/.zenoforge" "$runtime"
cp "$engine/mac-autopilot/config.template.json" "$runtime/config.json"
printf '%s\n' '{"release":{"runner":"runner.sh"}}' > "$target/.zenoforge/release.json"
printf '%s\n' '#!/usr/bin/env bash' 'printf "release-ok\n"' > "$target/runner.sh"
chmod +x "$target/runner.sh"
export ZF_REPO_DIR="$target" ZF_CONFIG_ROOT="$target/.zenoforge"
export MAC_AUTOPILOT_ROOT="$target" MAC_AUTOPILOT_RUNTIME_DIR="$runtime"

fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
run_wrapped() (
  if [[ -f "$AGENT_HOME/env" ]]; then set -a; source "$AGENT_HOME/env"; set +a; fi
  "$@"
)
run_config() { bash -c 'source "$1/config.sh" || exit 1; printf "config-ok\n"' _ "$engine"; }
run_lib() { bash -c 'source "$1/lib.sh" || exit 1; printf "lib-ok\n"' _ "$engine"; }
run_scheduler() { AUTOPI_TEST_LIBRARY_ONLY=true bash "$engine/mac-autopilot/scheduler.sh"; }
run_release() { bash "$engine/run-release.sh"; }
expect_refused() {
  local label="$1" output status=0; shift
  output="$(run_wrapped "$@" 2>&1)" || status=$?
  [[ "$status" != 0 ]] || fail "$label accepted a model setting in the credentials env"
  [[ "$output" == *'credentials env'* && "$output" == *'AGENT_MODEL'* && "$output" == *'model-policy.json'* ]] \
    || fail "$label did not explain how to fix the credentials env: $output"
  [[ "$output" != *'private-test-value'* ]] || fail "$label exposed a credentials value"
}
expect_allowed() {
  local label="$1" output; shift
  output="$(run_wrapped "$@" 2>&1)" || fail "$label rejected a credentials env without model settings: $output"
}

for assignment in \
  'AGENT_MODEL=private-test-value' \
  '  export AGENT_MODEL_REVIEW=private-test-value' \
  'export AGENT_MODEL_RETRY=' \
  "export OTHER=private-test-value AGENT_MODEL=$MODEL_POLICY_TEST_WORK_IDENTITY" \
  'declare -x AGENT_MODEL_ADVISOR=private-test-value' \
  'export OTHER=private-test-value; AGENT_MODEL_REVIEW=private-test-value' \
  'if true; then export AGENT_MODEL_RETRY=private-test-value; fi' \
  'export OTHER=private-test-value && AGENT_MODEL_RETRY=private-test-value'; do
  printf '%s\n' "$assignment" > "$AGENT_HOME/env"
  for entry in run_config run_lib run_scheduler run_release; do
    expect_refused "$entry ($assignment)" "$entry"
  done
done

printf '%s\n' \
  '# AGENT_MODEL=ignored' \
  'export SERVICE_TOKEN="private-test-value; AGENT_MODEL=inside-value"' \
  'export AGENT_MODELISH=allowed' > "$AGENT_HOME/env"
for entry in run_config run_lib run_scheduler run_release; do
  expect_allowed "$entry" "$entry"
done
printf 'credentials-model-policy.test.sh: PASS\n'
