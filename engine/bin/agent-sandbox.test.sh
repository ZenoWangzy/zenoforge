#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
runner="$repo/engine/bin/agent-sandbox-run"
retired_names=(agent-sandbox agent_sandbox_network agent_sandbox_state agent_sandbox_workspace)

for name in "${retired_names[@]}"; do
  path="engine/bin/$name.py"
  if [[ -e "$repo/$path" ]]; then
    printf 'retired sandbox file returned: %s\n' "$path" >&2
    exit 1
  fi
done

if matches="$(git -C "$repo" grep -nE 'agent-sandbox\.py|ZF_PUSH_SOCKET' -- engine ':(exclude,glob)engine/**/*.test.*' ':(exclude,glob)engine/eval/cases/**')"; then
  printf '%s\n' "$matches" >&2
  exit 1
else
  grep_status=$?
  [[ "$grep_status" -eq 1 ]] || exit "$grep_status"
fi

refusal_root="$test_env_root/agent-sandbox-refusals"
refusal_repo="$refusal_root/repo"
mkdir -p "$refusal_repo"
printf '%s\n' '#!/usr/bin/env bash' 'exit 126' > "$refusal_root/policy-denied"
chmod 755 "$refusal_root/policy-denied"
argument_marker='agent-sandbox-argument-2237'
environment_marker='agent-sandbox-environment-2237'
input_marker='agent-sandbox-input-2237'
assert_not_echoed() {
  local marker="$1" output="$2"
  if grep -Fq "$marker" <<< "$output"; then
    exit 1
  fi
}

input_output="$(printf '%s\n' "$input_marker" | "$runner" codex read "$refusal_repo" "" -- cat)"
[[ "$input_output" == "$input_marker" ]] || exit 1

status=0
policy_output="$(ZF_REFUSAL_ENV="$environment_marker" "$runner" codex read "$refusal_repo" "" -- "$refusal_root/policy-denied" "$argument_marker" 2>&1 >/dev/null)" || status=$?
[[ "$status" == 126 ]] || exit 1
grep -Fxq 'policy-denied' <<< "$policy_output"
assert_not_echoed "$argument_marker" "$policy_output"
assert_not_echoed "$environment_marker" "$policy_output"

status=0
missing_output="$(ZF_REFUSAL_ENV="$environment_marker" "$runner" codex read "$refusal_repo" "" -- agent-sandbox-command-missing-2237 "$argument_marker" 2>&1 >/dev/null)" || status=$?
[[ "$status" == 127 ]] || exit 1
grep -Fxq 'command-missing' <<< "$missing_output"
assert_not_echoed "$argument_marker" "$missing_output"
assert_not_echoed "$environment_marker" "$missing_output"

status=0
signal_output="$(ZF_REFUSAL_ENV="$environment_marker" "$runner" codex read "$refusal_repo" "" -- sh -c 'kill -TERM "$$"' "$argument_marker" 2>&1 >/dev/null)" || status=$?
[[ "$status" == 143 ]] || exit 1
grep -Fq 'child-signal' <<< "$signal_output"
grep -Fq '15' <<< "$signal_output"
assert_not_echoed "$argument_marker" "$signal_output"
assert_not_echoed "$environment_marker" "$signal_output"

status=0
ZF_SANDBOX_DIAGNOSTIC_LOG="$refusal_root/diagnostic" "$runner" codex read "$refusal_repo" "" -- sh -c 'kill -TERM "$$"' > "$refusal_root/stdout" 2> "$refusal_root/stderr" || status=$?
[[ "$status" == 143 ]] || exit 1
grep -Fxq 'child-signal 15' "$refusal_root/diagnostic"
[[ ! -s "$refusal_root/stderr" ]] || exit 1

printf '%s\n' 'agent-sandbox.test.sh: pass'
