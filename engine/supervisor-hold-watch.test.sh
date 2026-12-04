#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
work="$TMPDIR/watch"
mkdir -p "$work/autopi"
: > "$work/inbox"
: > "$work/autopi/release-train.log"
: > "$work/autopi/scheduler.log"
export WATCH_FIXTURE="$work"
node() {
  case "${1:-}" in
    -)
      if [[ "${2:-}" == */lib/config.cjs ]]; then
        printf "W_autopi='%s/autopi'\nW_inbox='%s/inbox'\nW_pause='%s/pause'\n" "$WATCH_FIXTURE" "$WATCH_FIXTURE" "$WATCH_FIXTURE"
        printf '%s\n' "W_release_events='FAILED'" "W_inbox_events='unrelated'" "W_units_pattern='never'" "W_tick_seconds='9999999999'" "W_cpu_high='101'" "W_cpu_low='-1'" "W_memory_min='0'" "W_alert_seconds='9999999999'" "W_temp_root='/tmp'" "W_temp_min='0'" "W_chrome_endpoint='unused'" "W_chrome_patterns='one two'" "W_chrome_limits='1 4'" "W_chrome_label='unused'" "W_interval='1'" "W_ready_stuck_minutes='30'" "W_no_output_hours='24'"
      fi
      ;;
    *) : ;;
  esac
}
sleep() {
  if [[ ! -e "$WATCH_FIXTURE/sent" ]]; then
    printf '%s\n' '2026-01-01T00:00:00Z hold-recheck issue=#501: re-check the condition' >> "$WATCH_FIXTURE/inbox"
    touch "$WATCH_FIXTURE/sent"
  else
    exit 0
  fi
}
export -f node sleep
bash "$(dirname -- "${BASH_SOURCE[0]}")/supervisor/watch/pipe-watch.sh" > "$work/output" 2>/dev/null
grep -Fq 'inbox: 2026-01-01T00:00:00Z hold-recheck issue=#501:' "$work/output"
