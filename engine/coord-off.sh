#!/usr/bin/env bash

COORD_DIR="${ZF_FACTORY_HOST_STATE_ROOT:-$AGENT_HOME}/coord/claims"
COORD_LEASE_SECONDS="${ZF_COORD_LEASE_SECONDS:-900}"
coord_remote_enabled() { return 1; }
coord_init() { return 0; }
coord_refresh() { return 0; }
coord_issue_key() {
  [[ "${1:-}" =~ ^[1-9][0-9]*$ ]] || return 2
  if [[ "${ZF_FACTORY_CONFIGURED:-0}" == 1 ]]; then
    [[ "${ZF_FACTORY_NAME:-}" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || return 2
    printf 'f-%s-i-%s\n' "$ZF_FACTORY_NAME" "$1"
  else
    printf 'issue-%s\n' "$1"
  fi
}
coord_unit_key() {
  [[ "${1:-}" =~ ^[A-Za-z0-9._-]+$ ]] || return 2
  if [[ "${ZF_FACTORY_CONFIGURED:-0}" == 1 ]]; then
    [[ "${ZF_FACTORY_NAME:-}" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || return 2
    printf 'f-%s-u-%s\n' "$ZF_FACTORY_NAME" "$1"
  else
    printf 'unit-%s\n' "$1"
  fi
}
coord_new_owner() { printf 'owner-off-%s-%s\n' "$BASHPID" "$RANDOM"; }
coord_read() { return 1; }
coord_acquire() { return 0; }
coord_lane_acquire() { return 0; }
coord_lane_release() { return 0; }
coord_lane_run() { [[ $# -ge 3 ]] || return 2; shift 2; COORD_LANE_BUSY=0; "$@"; }
coord_acquire_feeder() { coord_acquire "$1" "$2" feeder "$3" "$4" "$5"; }
coord_acquire_many() { return 0; }
coord_release() { return 0; }
coord_release_many() { return 0; }
coord_renew() { return 0; }
coord_assert_owned() { return 0; }
coord_assert_write_scope() { return 0; }
coord_remote_active() { return 1; }
coord_observer_snapshot_json() { printf '%s\n' '{"enabled":false,"status_readable":true,"claims_readable":true,"claims":[],"peers":[]}'; }
coord_event_claim() { return 0; }
coord_reap_expired() { return 0; }
coord_reconcile_systemd_workers() { return 0; }
coord_with_scheduler_lock() { "$@"; }
coord_with_ticket() { [[ $# -ge 3 && "${2:-}" == -- ]] || return 64; shift 2; "$@"; }
coord_enter() { return 0; }
coord_exit() { return 0; }
coord_issue_live_worker() { return 1; }
coord_place_candidate() { printf 'eligible\n'; }
coord_place_filter_issues_json() { printf '%s\n' "$1"; }
coord_process_start_ticks_into() {
  local pid="${1:-}"
  COORD_START_TICKS=""
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  declare -F pid_start_id_into >/dev/null || return 1
  pid_start_id_into "$pid" 2>/dev/null || return 1
  [[ "${PID_START_ID:-}" =~ ^[0-9]+$ ]] || return 1
  COORD_START_TICKS="$PID_START_ID"
}
coord_process_start_ticks() {
  coord_process_start_ticks_into "${1:-}" && printf '%s\n' "$COORD_START_TICKS"
}
effect_begin() { return 0; }
effect_complete() { return 0; }
effect_unknown() { return 0; }
effect_reconcile() { return 0; }
effect_claim_for() {
  local claim="${1:-}"
  [[ -n "$claim" ]] || return 2
  claim="${claim//[^A-Za-z0-9._-]/-}"
  printf 'effect-%s\n' "$claim"
}
effect_run() {
  [[ $# -ge 5 && "$4" == -- ]] || return 2
  shift 4
  "$@"
}
