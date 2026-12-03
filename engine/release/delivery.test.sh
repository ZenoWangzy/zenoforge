#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/release-runner-delivery.XXXXXX")"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "$3: expected <$2>, got <$1>"; }

repo="$tmp/repo"
agent_home="$tmp/agent"
mkdir -p "$repo/.zenoforge/state" "$agent_home/state"
printf '%s\n' '{"teammate_pr_authors":["alice"]}' > "$agent_home/state/hand-priority.json"
printf '%s\n' '{"teammate_pr_authors":[]}' > "$repo/.zenoforge/state/hand-priority.json"
export ZF_ENGINE_DIR="$root/engine" ZF_REPO_DIR="$repo" ZF_CONFIG_ROOT="$repo/.zenoforge" ZF_PACK_DIR="" \
  AGENT_HOME="$agent_home" REPO=example-org/product
cat > "$repo/.zenoforge/release.json" <<'JSON'
{"release":{"deployHost":"deploy.example.invalid","imageRegistry":"registry.example.invalid","infraWorkflowRepository":"example/build-tools","infraBuildWorkflow":"build-images.yml","infraWorkflowRunUrl":"https://build.example.invalid/runs","productionUrl":"https://service.example.invalid"}}
JSON
source "$root/engine/release/runner.sh"
release_runner_load_config
declare -F remote_up >/dev/null || fail 'release delivery helper is missing'

REMOTE_TRACE="$tmp/ssh.trace"
SLEEP_TRACE="$tmp/sleep.trace"
REMOTE_CALLS=0
SSH_FIRST_RC=0
SSH_SECOND_RC=0
run_list='[]'
gh() {
  [[ "$1" == api ]] || fail "unexpected GitHub call: $*"
  if [[ " $* " == *' --slurp '* ]]; then
    printf '[{"workflow_runs":%s}]\n' "$(jq -c '[.[] | {status, id:.databaseId, created_at:.createdAt, triggering_actor:.actor}]' <<< "$run_list")"
  else
    printf '%s\n' "$run_list"
  fi
}
ssh() {
  REMOTE_CALLS=$((REMOTE_CALLS + 1))
  printf '%s\n' "$@" >> "$REMOTE_TRACE"
  if ((REMOTE_CALLS == 1)); then return "$SSH_FIRST_RC"; fi
  return "$SSH_SECOND_RC"
}
sleep() { printf '%s\n' "$1" >> "$SLEEP_TRACE"; }

: > "$REMOTE_TRACE"
: > "$SLEEP_TRACE"
run_list='[{"status":"in_progress","databaseId":801,"createdAt":"2026-12-03T00:00:00Z","actor":{"login":"alice"}}]'
if output="$(remote_up 'compose up' 2>&1)"; then fail 'a teammate release started before the production command must stop it'; else rc=$?; fi
assert_eq "$rc" 75 'teammate release status'
assert_eq "$REMOTE_CALLS" 0 'teammate release remote call count'
[[ "$output" == *'run=801 teammate release'* ]] || fail "teammate skip line omitted the run id: $output"

run_list='[]'
: > "$REMOTE_TRACE"
: > "$SLEEP_TRACE"
remote_up 'compose up'
assert_eq "$REMOTE_CALLS" 1 'successful command call count'
expected=$'-o\nConnectTimeout=15\n-o\nServerAliveInterval=15\n-o\nServerAliveCountMax=4\ndeploy.example.invalid\ncompose up'
assert_eq "$(cat "$REMOTE_TRACE")" "$expected" 'remote command arguments'

: > "$REMOTE_TRACE"
: > "$SLEEP_TRACE"
REMOTE_CALLS=0 SSH_FIRST_RC=255 SSH_SECOND_RC=0 RELEASE_SSH_RETRY_WAIT=1 DEPLOY_TRANSPORT_DROP=0
remote_up 'compose up' 2> "$tmp/retry.err"
assert_eq "$REMOTE_CALLS" 2 'retry call count'
assert_eq "$(cat "$SLEEP_TRACE")" 1 'retry wait'
[[ "$DEPLOY_TRANSPORT_DROP" == 0 ]] || fail 'successful retry was recorded as a repeated drop'
grep -Fq 'retrying once' "$tmp/retry.err" || fail 'retry message was missing'

: > "$REMOTE_TRACE"
: > "$SLEEP_TRACE"
REMOTE_CALLS=0 SSH_FIRST_RC=255 SSH_SECOND_RC=255 DEPLOY_TRANSPORT_DROP=0
if remote_up 'compose up' 2> "$tmp/repeated-drop.err"; then fail 'repeated transport drop unexpectedly succeeded'; else rc=$?; fi
assert_eq "$rc" 255 'repeated transport drop status'
assert_eq "$DEPLOY_TRANSPORT_DROP" 1 'repeated transport drop flag'
assert_eq "$REMOTE_CALLS" 2 'repeated transport drop call count'

: > "$REMOTE_TRACE"
: > "$SLEEP_TRACE"
REMOTE_CALLS=0 SSH_FIRST_RC=42 SSH_SECOND_RC=0 DEPLOY_TRANSPORT_DROP=0
if remote_up 'compose up'; then fail 'non-transport command failure unexpectedly succeeded'; else rc=$?; fi
assert_eq "$rc" 42 'non-transport failure status'
assert_eq "$REMOTE_CALLS" 1 'non-transport failure call count'
[[ ! -s "$SLEEP_TRACE" ]] || fail 'non-transport failure retried'

printf 'PASS: delivery uses the configured host and retries one transport drop\n'
