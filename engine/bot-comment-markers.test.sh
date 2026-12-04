#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$SCRIPT_DIR/test-env.sh"
source "$SCRIPT_DIR/lib.d/bot-comment-markers.sh"

check() {
  local name="$1" body="$2" expected="$3" actual
  if is_bot_comment "$body"; then actual=true; else actual=false; fi
  if [[ "$actual" != "$expected" ]]; then
    printf 'not ok - %s (shell helper returned %s)\n' "$name" "$actual" >&2
    exit 1
  fi
  actual="$(jq -n --arg bot_marker_legacy "$BOT_COMMENT_MARKER_LEGACY" --arg bot_marker_neutral "$BOT_COMMENT_MARKER_NEUTRAL" \
    --arg body "$body" "$(bot_comment_jq 'is_bot_comment($body)')")"
  if [[ "$actual" != "$expected" ]]; then
    printf 'not ok - %s (jq helper returned %s)\n' "$name" "$actual" >&2
    exit 1
  fi
  printf 'ok - %s\n' "$name"
}

check 'legacy marker' "$BOT_COMMENT_MARKER_LEGACY" true
check 'neutral marker' "$BOT_COMMENT_MARKER_NEUTRAL" true
check 'both markers' "$BOT_COMMENT_MARKER_LEGACY $BOT_COMMENT_MARKER_NEUTRAL" true
check 'human comment without a marker' 'Please retry with the department key.' false
