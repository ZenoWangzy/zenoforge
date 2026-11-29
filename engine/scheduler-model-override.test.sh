#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/lib.d/scheduler-model-override.sh"
runtime="$test_env_root/scheduler-model"
mkdir -p "$runtime"
fail() { printf 'scheduler-model-override.test.sh: %s\n' "$*" >&2; exit 1; }

scheduler_model_publish "$runtime" gpt-6.1-terra || fail 'could not publish the scheduler model'
[[ "$(scheduler_model_read "$runtime")" == gpt-6.1-terra ]] || fail 'live scheduler model was not read'
jq '.start="stale"' "$runtime/scheduler-codex-model.json" > "$runtime/next.json"
mv "$runtime/next.json" "$runtime/scheduler-codex-model.json"
if scheduler_model_read "$runtime" >/dev/null; then fail 'a reused process identity was accepted'; fi
scheduler_model_publish "$runtime" gpt-6.1-terra
jq '.boot="stale"' "$runtime/scheduler-codex-model.json" > "$runtime/next.json"
mv "$runtime/next.json" "$runtime/scheduler-codex-model.json"
if scheduler_model_read "$runtime" >/dev/null; then fail 'a snapshot from a previous boot was accepted'; fi
scheduler_model_publish "$runtime" ''
empty_model="$(scheduler_model_read "$runtime")" || fail 'a live empty snapshot was rejected'
[[ -z "$empty_model" ]] || fail 'a removed override remained active'
printf '%s\n' 'scheduler-model-override.test.sh: PASS'
