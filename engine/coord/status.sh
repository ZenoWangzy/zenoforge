#!/usr/bin/env bash
# Host status record and `status show` (DISTRIBUTED.md 4.9). A record is worker.json: proto, host, instance,
# heartbeat_at, draining and caps. Publishing it to refs/status/<host> is K2; this reads records from a directory.
# Usage: status.sh show <dir>   (dir holds one <host>.json per host)

coord_provider_account_tag() {
  case "${1:-}" in
    codex) printf '%s\n' "${ZF_PROVIDER_ACCOUNT_codex:-}" ;;
    claude) printf '%s\n' "${ZF_PROVIDER_ACCOUNT_claude:-}" ;;
    zcode) printf '%s\n' "${ZF_PROVIDER_ACCOUNT_zcode:-}" ;;
    web-advisor-provider) printf '%s\n' "${ZF_PROVIDER_ACCOUNT_web_advisor_provider:-}" ;;
    *) return 1 ;;
  esac
}

coord_provider_quota_markers() {
  case "${1:-}" in
    codex)
      printf '%s\n' "${CODEX_EXHAUSTED_MARKER_FILE:-${AGENT_HOME:?}/codex-exhausted-until}"
      printf '%s\n' "${CODEX_UNAVAILABLE_MARKER_FILE:-${AGENT_HOME:?}/codex-unavailable-until}"
      ;;
    claude) printf '%s\n' "${CLAUDE_EXHAUSTED_MARKER_FILE:-${AGENT_HOME:?}/claude-exhausted-until}" ;;
    zcode) printf '%s\n' "${ZCODE_EXHAUSTED_MARKER_FILE:-${AGENT_HOME:?}/zcode-exhausted-until}" ;;
    web-advisor-provider) printf '%s\n' "${WEB_ADVISOR_PROVIDER_EXHAUSTED_MARKER_FILE:-${AGENT_HOME:?}/web-advisor-provider-exhausted-until}" ;;
    *) return 1 ;;
  esac
}

coord_provider_quota_status_json() {
  local now cooldown_file runtime providers='{}' provider account marker raw until cooldown_unknown=false state snapshot pct reset stop
  local -a markers=()
  if declare -F coord_now_s >/dev/null 2>&1; then now="$(coord_now_s)" || return 3; else now="$(date +%s)" || return 3; fi
  [[ "$now" =~ ^[0-9]+$ ]] || return 3
  runtime="${MAC_AUTOPILOT_RUNTIME_DIR:-${MAC_AUTOPILOT_SUPERVISOR_DIR:-${ZF_REPO_DIR:-${AGENT_HOME:-$HOME}/.scratch-supervisor}/autopi}}"
  cooldown_file="${ZF_COORD_COOLDOWN_FILE:-$runtime/cooldown.json}"
  if [[ -e "$cooldown_file" ]] && ! jq -e 'type == "object"' "$cooldown_file" >/dev/null 2>&1; then cooldown_unknown=true; fi
  for provider in codex claude zcode web-advisor-provider; do
    account="$(coord_provider_account_tag "$provider")" || return 3
    until=0
    state=ok
    [[ "$cooldown_unknown" != true ]] || state=unknown
    mapfile -t markers < <(coord_provider_quota_markers "$provider")
    for marker in "${markers[@]}"; do
      [[ -e "$marker" ]] || continue
      if [[ ! -r "$marker" ]]; then state=unknown; continue; fi
      raw="$(cat -- "$marker" 2>/dev/null || true)"
      if [[ "$raw" =~ ^[0-9]+$ ]]; then
        if (( raw > until )); then until="$raw"; fi
      else
        state=unknown
      fi
    done
    if [[ -e "$cooldown_file" && "$cooldown_unknown" != true ]]; then
      raw="$(jq -r --arg provider "$provider" 'if has($provider) then .[$provider] else 0 end' "$cooldown_file" 2>/dev/null || true)"
      if [[ "$raw" =~ ^[0-9]+$ ]]; then
        if (( raw > until )); then until="$raw"; fi
      else
        state=unknown
      fi
    fi
    if [[ "$provider" == claude || "$provider" == codex ]]; then
      if [[ "$provider" == claude ]]; then
        snapshot="${CLAUDE_QUOTA_SNAPSHOT_FILE:-${AGENT_HOME:-$HOME/.zenoforge}/claude-quota.json}"
        stop="${CLAUDE_WEEK_STOP_PCT:-95}"
      else
        snapshot="${CODEX_QUOTA_SNAPSHOT_FILE:-${AGENT_HOME:-$HOME/.zenoforge}/codex-quota.json}"
        stop="${CODEX_WEEK_STOP_PCT:-101}"
      fi
      if [[ -e "$snapshot" ]]; then
        pct="$(jq -r '.week_pct // empty' "$snapshot" 2>/dev/null || true)"
        reset="$(jq -r '.week_reset // empty' "$snapshot" 2>/dev/null || true)"
        if [[ "$pct" =~ ^[0-9]+([.][0-9]+)?$ && "$reset" =~ ^[0-9]+$ && "$stop" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
          if awk -v pct="$pct" -v stop="$stop" 'BEGIN { exit !(pct >= stop) }' && (( reset > now && reset > until )); then until="$reset"; fi
        else
          state=unknown
        fi
      fi
    fi
    (( until <= now )) || state=cooling
    providers="$(jq -cn --slurpfile providers <(printf '%s\n' "$providers") --arg provider "$provider" --arg account "$account" --arg state "$state" --argjson until "$until" \
      '$providers[0] + {($provider):{account:$account,state:$state,until:$until}}')" || return 3
  done
  jq -cn --slurpfile providers <(printf '%s\n' "$providers") '{providers:$providers[0]}'
}

# status_record <host> <instance> <heartbeat_at> <caps-json>: print one worker.json record only with coordination on.
status_record() {
  [[ ${ZF_COORD:-off} == on ]] || return 0
  local quota="${5:-}"
  [[ -n "$quota" ]] || quota="$(coord_provider_quota_status_json)" || return 3
  jq -n --arg host "$1" --arg instance "$2" --arg at "$3" \
    --slurpfile caps <(printf '%s\n' "$4") --slurpfile quota <(printf '%s\n' "$quota") \
    '{proto: 1, host: $host, instance: $instance, heartbeat_at: $at, draining: false, caps: $caps[0], quota:$quota[0]}'
}

# status_show <dir>: one line per host record, sorted by host.
status_show() {
  local -a files=("$1"/*.json)
  [[ -e ${files[0]} ]] || return 0
  printf '%-10s %-10s %-7s %-7s %5s %8s %-20s %s\n' HOST INSTANCE OS ARCH CPUS MEM_MB HEARTBEAT CLI
  jq -r '[.host, .instance, .caps.os, .caps.arch, (.caps.cpus | tostring), (.caps.mem_mb | tostring), .heartbeat_at,
          ([.caps.cli | to_entries[] | select(.value == "ok") | .key] | join(",") | if . == "" then "-" else . end)] | @tsv' \
    "${files[@]}" | sort | while IFS=$'\t' read -r host instance os arch cpus mem heartbeat cli; do
    printf '%-10s %-10s %-7s %-7s %5s %8s %-20s %s\n' "$host" "$instance" "$os" "$arch" "$cpus" "$mem" "$heartbeat" "$cli"
  done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  case ${1:-} in
    show) status_show "${2:?usage: status.sh show <dir>}" ;;
    *) echo "usage: status.sh show <dir>" >&2; exit 2 ;;
  esac
fi
