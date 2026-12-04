#!/usr/bin/env bash
BOT_COMMENT_MARKER_LEGACY='<!-- vecta-agent-comment -->'
BOT_COMMENT_MARKER_NEUTRAL='<!-- zf-agent-comment -->'

is_bot_comment() {
  local body="${1:-}"
  [[ "$body" == *"$BOT_COMMENT_MARKER_LEGACY"* || "$body" == *"$BOT_COMMENT_MARKER_NEUTRAL"* ]]
}

bot_comment_jq() {
  printf '%s\n%s' \
    'def is_bot_comment($body): ($body | contains($bot_marker_legacy)) or ($body | contains($bot_marker_neutral));' \
    "$1"
}
