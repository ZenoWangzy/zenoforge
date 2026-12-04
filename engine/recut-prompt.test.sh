#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/" && pwd -P)/test-env.sh"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROMPT_CONTENT="$(cat "$SCRIPT_DIR/prompts/recut.md")"
PROMPT_ONE_LINE="$(printf '%s' "$PROMPT_CONTENT" | tr '\n' ' ' | tr -s ' ')"

assert_contains() {
  local label="$1" needle="$2"
  if [[ "$PROMPT_ONE_LINE" == *"$needle"* ]]; then
    echo "ok - $label"
  else
    echo "not ok - $label" >&2
    exit 1
  fi
}

assert_contains "recut child output adds Judge below each checkable criterion" 'For every child criterion a command can check, put an indented `Judge: <command>` line directly below it'
assert_contains "recut child output keeps criteria without a command" 'Keep a child criterion with no command check as a checklist row without `Judge`; do not refuse the parent for it'
