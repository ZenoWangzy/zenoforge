#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TEST_ROOT" "$test_env_root"' EXIT
AGENT_HOME="$TEST_ROOT/agent-home"
AGENT_DISPATCH_DIR="$AGENT_HOME/hand-dispatch"
AGENT_DISPATCH_LOG_DIR="$AGENT_HOME/logs/hand-dispatch"
mkdir -p "$AGENT_DISPATCH_DIR" "$AGENT_DISPATCH_LOG_DIR"
export AGENT_HOME AGENT_DISPATCH_DIR AGENT_DISPATCH_LOG_DIR

FAILED=0
expect_file() {
  local path="$1"
  if [[ -f "$path" ]]; then
    printf 'ok - kept %s\n' "${path##*/}"
  else
    printf 'not ok - missing %s\n' "$path"
    FAILED=1
  fi
}
expect_missing() {
  local path="$1"
  if [[ ! -e "$path" ]]; then
    printf 'ok - removed %s\n' "${path##*/}"
  else
    printf 'not ok - still present %s\n' "$path"
    FAILED=1
  fi
}
timestamp() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
write_run() {
  local id="$1" status="$2" finished_at="$3"
  local log_file="$AGENT_DISPATCH_LOG_DIR/$id.log"
  printf 'log\n' > "$log_file"
  printf 'pending log\n' > "$AGENT_DISPATCH_LOG_DIR/.dispatch-$id.log"
  printf 'rendered prompt\n' > "$AGENT_DISPATCH_LOG_DIR/.dispatch-$id.prompt"
  jq -n --arg id "$id" --arg status "$status" --arg finished_at "$finished_at" \
    --arg log_file "$log_file" \
    '{id:$id,status:$status,log_file:$log_file} + (if $finished_at == "" then {} else {finished_at:$finished_at} end)' \
    > "$AGENT_DISPATCH_DIR/$id.json"
}

now="$(date +%s)"
write_run old-terminal exited "$(timestamp "$((now - 31 * 86400))")"
write_run recent-terminal killed "$(timestamp "$((now - 29 * 86400))")"
write_run active running ""

"$ENGINE_DIR/dispatch-codex.sh" --prune-completed-artifacts

expect_missing "$AGENT_DISPATCH_LOG_DIR/old-terminal.log"
expect_missing "$AGENT_DISPATCH_LOG_DIR/.dispatch-old-terminal.log"
expect_missing "$AGENT_DISPATCH_LOG_DIR/.dispatch-old-terminal.prompt"
expect_file "$AGENT_DISPATCH_LOG_DIR/recent-terminal.log"
expect_file "$AGENT_DISPATCH_LOG_DIR/.dispatch-recent-terminal.log"
expect_file "$AGENT_DISPATCH_LOG_DIR/.dispatch-recent-terminal.prompt"
expect_file "$AGENT_DISPATCH_LOG_DIR/active.log"
expect_file "$AGENT_DISPATCH_LOG_DIR/.dispatch-active.log"
expect_file "$AGENT_DISPATCH_LOG_DIR/.dispatch-active.prompt"
expect_file "$AGENT_DISPATCH_DIR/old-terminal.json"
expect_file "$AGENT_DISPATCH_DIR/recent-terminal.json"
expect_file "$AGENT_DISPATCH_DIR/active.json"

if (( FAILED )); then
  exit 1
fi
