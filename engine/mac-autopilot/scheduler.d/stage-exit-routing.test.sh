#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../" && pwd -P)/test-env.sh"

engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
autopilot_dir="$engine_dir/mac-autopilot"
fixture="$test_env_root/stage-exit-routing"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$MAC_AUTOPILOT_SUPERVISOR_DIR/autopi"
export ZF_CONFIG_ROOT="$fixture/config"
export ZF_REPO="test/repo"
export STAGE_EXIT_GH_LOG="$fixture/gh.log"
ISSUE_STATE_DIR="$(test_state_dir_for "$AGENT_HOME" "$ZF_REPO")"
export ISSUE_STATE_DIR
mkdir -p "$MAC_AUTOPILOT_ROOT" "$MAC_AUTOPILOT_RUNTIME_DIR/alerts" "$ZF_CONFIG_ROOT" "$ISSUE_STATE_DIR"
cp "$autopilot_dir/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
jq '.switches["roadmap-order"] = false' "$engine_dir/model-policy.default.json" > "$AGENT_HOME/model-policy.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
: > "$STAGE_EXIT_GH_LOG"
cat > "$test_env_bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'gh %s\n' "$*" >> "$STAGE_EXIT_GH_LOG"
case "${1:-}:${2:-}" in
  label:list)
    printf '%s\n' needs-triage needs-info ready-for-agent ready-for-human needs-owner checks-blocked duplicate finish-first wontfix needs-advisor needs-recut awaiting-release awaiting-pipeline-sync awaiting-pipeline-health released concluded tracker
    ;;
  issue:list) : ;;
  issue:view)
    if [[ "$3" == 532[0-9] && "$*" == *"--json number,state,labels"* ]]; then
      if [[ "${STAGE_EXIT_REQUIRE_LOCK:-}" == 1 ]] && flock -n "$ISSUE_STATE_DIR/$3.json.lock" true; then exit 1; fi
      if [[ -n "${STAGE_EXIT_LIVE_LABELS:-}" ]]; then
        printf '{"number":%s,"state":"OPEN","labels":%s}\n' "$3" "$STAGE_EXIT_LIVE_LABELS"
      else
        printf '{"number":%s,"state":"OPEN","labels":[{"name":"%s"}]}\n' "$3" "${STAGE_EXIT_LIVE_STAGE:-needs-advisor}"
      fi
    elif [[ "$*" == *"--json number,labels"* ]]; then
      printf '{"number":%s,"labels":[{"name":"ready-for-agent"}]}\n' "$3"
    elif [[ "$*" == *"-q .labels[].name"* ]]; then
      printf '%s\n' ready-for-agent
    else
      printf '%s\n' '{"labels":[{"name":"ready-for-agent"}]}'
    fi
    ;;
  issue:edit) ;;
  api) printf '[]\n' ;;
  *) echo "unexpected fake gh call: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$test_env_bin/gh"

export AUTOPI_TEST_LIBRARY_ONLY=true
source "$autopilot_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

seed_ready() {
  printf '%s\n' '{"state":"ready-for-agent","state_changed_at":"2026-01-01T00:00:00Z"}' \
    > "$ISSUE_STATE_DIR/$1.json"
}
stage_exits() {
  local issue="$1" metrics="$AGENT_HOME/metrics/efficiency-$(date -u +%Y-%m).jsonl"
  [[ -f "$metrics" ]] || { printf '0\n'; return; }
  jq -sr --argjson issue "$issue" \
    '[.[] | select(.event_type == "stage-exited" and .issue == $issue and .stage == "ready-for-agent")] | length' \
    "$metrics"
}
stage_enters() {
  local issue="$1" stage="$2" metrics="$AGENT_HOME/metrics/efficiency-$(date -u +%Y-%m).jsonl"
  jq -sr --argjson issue "$issue" --arg stage "$stage" \
    '[.[] | select(.event_type == "stage-entered" and .issue == $issue and .stage == $stage)] | length' \
    "$metrics"
}
check_exit() {
  local issue="$1" target="$2" count
  count="$(stage_exits "$issue")"
  [[ "$count" == 1 ]] || { echo "not ok - #$issue -> $target wrote $count ready-for-agent stage-exited events" >&2; return 1; }
  [[ "$(stage_enters "$issue" "$target")" == 1 ]] \
    || { echo "not ok - #$issue transition did not enter $target once" >&2; return 1; }
  echo "ok - ready-for-agent -> $target writes one stage-exited event"
}

failures=0
seed_ready 5310
if ! scheduler_issue_transition 5310 tracker recut-parent-retired; then
  echo 'not ok - ready-for-agent -> tracker transition failed' >&2
  failures=$((failures + 1))
elif ! check_exit 5310 tracker; then
  failures=$((failures + 1))
fi

seed_ready 5311
if ! scheduler_route_to_recut 5311; then
  echo 'not ok - ready-for-agent -> needs-recut transition failed' >&2
  failures=$((failures + 1))
elif ! check_exit 5311 needs-recut; then
  failures=$((failures + 1))
fi
seed_ready 5320
export STAGE_EXIT_LIVE_STAGE=needs-advisor
if ! scheduler_issue_complete_aged_release 5320 123; then
  echo 'not ok - live stage reconciliation failed' >&2; failures=$((failures + 1))
elif ! jq -e '.state == "ready-for-agent"' "$ISSUE_STATE_DIR/5320.json" >/dev/null || grep -Fq 'issue edit 5320' "$STAGE_EXIT_GH_LOG"; then
  echo 'not ok - live stage reconciliation changed the later stage' >&2; failures=$((failures + 1))
fi
export STAGE_EXIT_LIVE_STAGE=awaiting-release
if ! scheduler_issue_complete_aged_release 5321 123; then
  echo 'not ok - advanced replacement blocked reservation recovery' >&2; failures=$((failures + 1))
elif [[ -e "$ISSUE_STATE_DIR/5321.json" ]] || grep -Fq 'issue edit 5321' "$STAGE_EXIT_GH_LOG"; then
  echo 'not ok - advanced replacement fabricated release state' >&2; failures=$((failures + 1))
fi
for terminal in released duplicate; do
  [[ "$terminal" != released ]] || terminal_issue=5322
  [[ "$terminal" != duplicate ]] || terminal_issue=5323
  export STAGE_EXIT_LIVE_LABELS="[{\"name\":\"concluded\"},{\"name\":\"$terminal\"}]"
  if ! scheduler_issue_complete_aged_release "$terminal_issue" 123; then
    echo "not ok - $terminal replacement blocked reservation recovery" >&2; failures=$((failures + 1))
  elif [[ -e "$ISSUE_STATE_DIR/$terminal_issue.json" ]] || grep -Fq "issue edit $terminal_issue" "$STAGE_EXIT_GH_LOG"; then
    echo "not ok - $terminal replacement fabricated terminal state" >&2; failures=$((failures + 1))
  fi
done
unset STAGE_EXIT_LIVE_LABELS
export STAGE_EXIT_LIVE_STAGE=ready-for-agent STAGE_EXIT_REQUIRE_LOCK=1
if ! scheduler_issue_complete_aged_release 5324 123; then
  echo 'not ok - runnable replacement reconciliation failed' >&2; failures=$((failures + 1))
elif ! jq -e '.state == "ready-for-agent"' "$ISSUE_STATE_DIR/5324.json" >/dev/null || grep -Fq 'issue edit 5324' "$STAGE_EXIT_GH_LOG"; then
  echo 'not ok - runnable replacement was not reconciled without a label write' >&2; failures=$((failures + 1))
fi
for terminal in concluded released; do
  [[ "$terminal" != concluded ]] || terminal_issue=5325
  [[ "$terminal" != released ]] || terminal_issue=5326
  export STAGE_EXIT_LIVE_STAGE="$terminal"
  if ! scheduler_issue_complete_aged_release "$terminal_issue" 123 || [[ -e "$ISSUE_STATE_DIR/$terminal_issue.json" ]]; then
    echo "not ok - $terminal replacement fabricated terminal evidence" >&2; failures=$((failures + 1))
  fi
done
export STAGE_EXIT_LIVE_STAGE=on-hold
if ! scheduler_issue_complete_aged_release 5327 123; then
  echo 'not ok - held replacement release failed' >&2; failures=$((failures + 1))
elif ! jq -e '.state == "ready-for-agent"' "$ISSUE_STATE_DIR/5327.json" >/dev/null || ! grep -Fq 'issue edit 5327' "$STAGE_EXIT_GH_LOG"; then
  echo 'not ok - held replacement was not released under the issue lock' >&2; failures=$((failures + 1))
fi
seed_ready 5329
if ! scheduler_issue_complete_aged_release 5329 123; then
  echo 'not ok - interrupted held replacement release failed' >&2; failures=$((failures + 1))
elif ! grep -Fq 'issue edit 5329' "$STAGE_EXIT_GH_LOG"; then
  echo 'not ok - interrupted held replacement was left on hold' >&2; failures=$((failures + 1))
fi
export STAGE_EXIT_LIVE_LABELS='[{"name":"on-hold"},{"name":"needs-advisor"}]'
if ! scheduler_issue_complete_aged_release 5328 123 || [[ -e "$ISSUE_STATE_DIR/5328.json" ]] || grep -Fq 'issue edit 5328' "$STAGE_EXIT_GH_LOG"; then
  echo 'not ok - later hold or stage was overwritten' >&2; failures=$((failures + 1))
fi
(( failures == 0 ))
