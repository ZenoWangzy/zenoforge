#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$ENGINE_DIR/lib.sh"
generated="$(bash "$HERE/gen-edges.sh")"
modeled="$(sed -n '/^Stages == /,/^}$/p' "$HERE/GitHubStageLabels.tla")"
[[ "$generated" == "$modeled" ]] || { diff <(printf '%s\n' "$generated") <(printf '%s\n' "$modeled"); exit 1; }
grep -Fq 'issue_transition "$n" "$to" "$reason" || return $?' "$ENGINE_DIR/bin/zf-issue-transition"
grep -Fq 'issue_transition "$@"' "$ENGINE_DIR/mac-autopilot/scheduler.d/lib-bridge.sh"
transition_order="$(awk '
  /^issue_transition\(\) \(/ { in_transition=1; next }
  in_transition && /state_lock_take "\$n" transition_lock_fd/ { lock=NR }
  in_transition && /before="\$\(state_read "\$n"\)"/ { printf "%s %s\n", lock, NR; found=1; exit }
  END { if (!found) exit 1 }
' "$ENGINE_DIR/lib.d/issue-state.sh")"
read -r lock_line read_line <<< "$transition_order"
[[ "$lock_line" =~ ^[0-9]+$ && "$read_line" =~ ^[0-9]+$ && "$lock_line" -lt "$read_line" ]]
grep -Fq 'for label in "${ALL_STATE_LABELS[@]}" on-hold tracker; do' "$ENGINE_DIR/lib.d/issue-state.sh"
grep -Fq 'concluded:conclude:deployed) add_labels=(released)' "$ENGINE_DIR/lib.d/issue-state.sh"
grep -Fq 'concluded:close-reconcile:deployed) add_labels=(released)' "$ENGINE_DIR/lib.d/issue-state.sh"
grep -Fq 'label.name=="on-hold" or .label.name=="concluded" or .label.name=="released"' "$ENGINE_DIR/issue-pipeline.sh"
grep -Fq 'label.name=="on-hold" or .label.name=="concluded" or .label.name=="released"' "$ENGINE_DIR/lib.d/supervisor-inbox.sh"
grep -Fq '.name == "concluded" or .name == "released"' "$ENGINE_DIR/lib.d/blockers.sh"
bash "$ENGINE_DIR/stage-label-writers.test.sh" >/dev/null
mkdir -p "$AGENT_HOME/live-labels"
GH_WRITES="$AGENT_HOME/gh-writes"
label_file() { printf '%s/live-labels/%s\n' "$AGENT_HOME" "$1"; }
roadmap_ensure_issue_parent() { :; }
ensure_state_labels() { :; }
issue_label_read_live() {
  local n="$1" file
  file="$(label_file "$n")"
  [[ -r "$file" ]] || return 1
  ISSUE_LABEL_VIEW_STATE[$n]=loaded
  ISSUE_LABEL_VIEW_LABELS[$n]="$(cat "$file")"
  ISSUE_LABEL_VIEW_AT[$n]="$SECONDS"
  ISSUE_LABEL_VIEW_ERROR[$n]=""
}
is_on_hold() { grep -Fxq on-hold "$(label_file "$1")" 2>/dev/null; }
guarded_write() {
  local n="$4" file arg label existing
  local -a current=() next=()
  file="$(label_file "$n")"
  [[ ! -r "$file" ]] || mapfile -t current < "$file"
  printf '%s\n' "$*" >> "$GH_WRITES"
  shift 4
  while (($#)); do
    arg="$1"
    shift
    case "$arg" in
      --remove-label)
        label="$1"
        shift
        next=()
        for existing in "${current[@]}"; do
          [[ "$existing" == "$label" ]] || next+=("$existing")
        done
        current=("${next[@]}")
        ;;
      --add-label)
        current+=("$1")
        shift
        ;;
    esac
  done
  printf '%s\n' "${current[@]}" > "$file"
}
seed_issue() {
  local n="$1" state="$2" label="$3"
  printf '%s\n' "$state" > "$AGENT_HOME/state/$n.json"
  printf '%s\n' "$label" > "$(label_file "$n")"
}
seed_issue 7301 '{"state":"awaiting-release"}' awaiting-release
issue_transition 7301 duplicate stale-issue-loop-write
stale_rc=0
issue_transition 7301 finish-first stale-unit-loop-write 2>"$AGENT_HOME/stale.err" || stale_rc=$?
[[ "$stale_rc" != 0 ]]
[[ "$(jq -r '.state' "$AGENT_HOME/state/7301.json")" == duplicate ]]
[[ "$(cat "$(label_file 7301)")" == duplicate ]]
[[ "$(grep -c 'gh issue edit 7301 ' "$GH_WRITES")" == 1 ]]
seed_issue 7302 '{"state":"awaiting-release"}' awaiting-release
issue_transition 7302 concluded conclude:deployed
deployed_labels="$(LC_ALL=C sort "$(label_file 7302)" | paste -sd, -)"
[[ "$(jq -r '.state' "$AGENT_HOME/state/7302.json")" == concluded ]]
[[ "$deployed_labels" == released ]]
printf 'RESULT transition-table: MATCHED\n'
printf 'RESULT unit-loop-writer: SHARED\n'
printf 'RESULT stale-unit-target: REFUSED\n'
printf 'RESULT deployed-close-labels: %s\n' "$deployed_labels"
