#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

root="$MODEL_POLICY_TEST_REPO"
t="$test_env_root/model-guard"
fail() { printf 'auto-pin-model-guard.test.sh: %s\n' "$*" >&2; exit 1; }
export AGENT_HOME=$t/home ZF_STATE_HOME=$t/state ZF_ALERTS_FILE=$t/alerts ZF_AUTO_PIN_HOME=$t/ap
mkdir -p "$AGENT_HOME/versions/good" "$AGENT_HOME/versions/bad" "$ZF_STATE_HOME" "$ZF_AUTO_PIN_HOME"
printf 'AGENT_MODEL=codex:luna\n' > "$AGENT_HOME/versions/good/lib.sh"
printf 'echo "lib.sh: model policy cannot resolve the work role" >&2; return 1\n' > "$AGENT_HOME/versions/bad/lib.sh"
old=$(printf 'a%.0s' {1..40}) new=$(printf 'b%.0s' {1..40})
source "$root/tools/auto-pin.sh"

ln -sfn "$AGENT_HOME/versions/good" "$AGENT_HOME/engine-live"; echo "$new" > "$ZF_STATE_HOME/engine-pin"
auto_pin_model_guard "$new" "$AGENT_HOME/versions/bad" "$old" || fail 'a resolving engine was rolled back'
[[ $(readlink "$AGENT_HOME/engine-live") == "$AGENT_HOME/versions/good" ]] || fail 'a resolving engine-live moved'

ln -sfn "$AGENT_HOME/versions/bad" "$AGENT_HOME/engine-live"
! auto_pin_model_guard "$new" "$AGENT_HOME/versions/good" "$old" || fail 'an engine without a work model was kept'
[[ $(readlink "$AGENT_HOME/engine-live") == "$AGENT_HOME/versions/good" ]] || fail 'engine-live was not rolled back'
[[ $(cat "$ZF_STATE_HOME/engine-pin") == "$old" ]] || fail 'engine-pin was not rolled back'
grep -q "ENGINE-ROLLBACK sha=$new" "$ZF_ALERTS_FILE" || fail 'no ENGINE-ROLLBACK alert'
printf 'ok - auto-pin rolls back an engine that cannot resolve the work model\n'
