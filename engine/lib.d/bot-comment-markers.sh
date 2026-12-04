#!/usr/bin/env bash
BOT_COMMENT_MARKER_LEGACY='<!-- v''ecta-agent-comment -->'
BOT_COMMENT_MARKER_NEUTRAL='<!-- zf-agent-comment -->'

bot_comment_jq() {
  printf '%s\n%s' \
    'def is_bot_comment($body): ($body | contains($bot_marker_legacy)) or ($body | contains($bot_marker_neutral));' \
    "$1"
}
