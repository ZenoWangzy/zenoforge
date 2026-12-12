#!/usr/bin/env bash
set -uo pipefail

if (($# != 4)); then
  echo 'usage: pin-fail-triage.sh <engine-checkout> <failed-head> <pin-log> <pin-exit-code>' >&2
  exit 2
fi
engine=$1 head=$2 log=$3 pin_rc=$4
home=${ZF_AUTO_PIN_HOME:-$HOME/.zenoforge}
agent_home=${AGENT_HOME:-${ZF_HOME:-$HOME/.vecta-agent}}
state_home=${ZF_STATE_HOME:-${ZF_HOME:-$HOME/.zenoforge}/state}
alerts=${ZF_ALERTS_FILE:-$agent_home/logs/head-watch.alerts}
marker_alert_dir=$home/pin-fail-triage.marker-alerts
[[ ! -e $home/pin-fail-triage.stop ]] || exit 0
case $pin_rc in 0|2|75|124|137) exit 0 ;; esac
excluded() {
  grep -Eqi 'add this row|proposed host config row|rate limit|source checkout has changes|could not (read|inspect) zenoforge main CI runs|result=land-failed' "$1"
}
excluded "$log" && exit 0
repo=$(git -C "$engine" remote get-url origin | sed -E 's#^(https?://[^/]+/|[^@]+@[^:]+:)##; s#\.git$##')
pin_run_line=$(grep -F "PIN-ON-RED sha=$head workflow=engine-tests " "$log" | tail -n 1 || true)
if [[ -z $pin_run_line ]]; then pin_run_line=$(grep -F "PIN-ON-RED sha=$head " "$log" | tail -n 1 || true); fi
read -r pin_marker pin_sha_field pin_workflow_field pin_run_field _ <<<"$pin_run_line"
failure_workflow=${pin_workflow_field#workflow=}
failure_run_url=${pin_run_field#run=}
failure_run_id=${failure_run_url##*/}
defer_missing_marker() {
  local pinned='' alert_day pin_key state_file lock_fd
  echo "PIN-FAIL-REVERT-DEFERRED sha=$head reason=no-matching-failed-check-run"
  pinned=$(AGENT_HOME="$agent_home" ZF_STATE_HOME="$state_home" \
    bash "$engine/engine/engine-pin.sh" current 2>/dev/null) || pinned=''
  alert_day=$(date -u +%Y-%m-%d) || return 1
  if [[ $pinned =~ ^[0-9a-f]{40}$ ]]; then pin_key=$pinned; else pin_key=unavailable; fi
  mkdir -p "$marker_alert_dir" "$(dirname -- "$alerts")" || return 1
  find "$marker_alert_dir" -type f -mtime +7 -delete 2>/dev/null || :
  state_file=$marker_alert_dir/$alert_day.$pin_key
  exec {lock_fd}>"$state_file.lock" || return 1
  flock -x "$lock_fd" || return 1
  [[ -e $state_file ]] && return 0
  printf '%s PIN-FAIL-REVERT-DEFERRED %s main head=%s pinned=%s reason=no-matching-failed-check-run\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$repo" "$head" "${pinned:-unavailable}" >> "$alerts" || return 1
  : > "$state_file" || return 1
}
if [[ $pin_marker != PIN-ON-RED || $pin_sha_field != "sha=$head" \
  || ( $failure_workflow != engine-tests && $failure_workflow != cli-tests ) \
  || ! $failure_run_id =~ ^[1-9][0-9]*$ \
  || ! $failure_run_url =~ ^https://[^/[:space:]]+/.+/actions/runs/${failure_run_id}$ ]]; then
  defer_missing_marker || :
  exit 0
fi
( set -o noclobber; : > "$log.pin-fail-triaged" ) 2>/dev/null || exit 0
pinned=$(AGENT_HOME="$agent_home" ZF_STATE_HOME="$state_home" \
  bash "$engine/engine/engine-pin.sh" current 2>/dev/null) || pinned=''
alert() {
  mkdir -p "$(dirname -- "$alerts")" || return 1
  printf '%s %s %s main head=%s pinned=%s %s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$repo" "$head" "${pinned:-unavailable}" "$2" >> "$alerts"
}
no_culprit() { alert PIN-FAIL-NO-CULPRIT "$1"; exit 0; }
[[ "$head" =~ ^[0-9a-f]{40}$ ]] || no_culprit 'invalid failed head'
[[ "$pinned" =~ ^[0-9a-f]{40}$ ]] || no_culprit 'active engine pin unavailable in Zenoforge host state'
git -C "$engine" cat-file -e "$head^{commit}" 2>/dev/null || no_culprit 'failed engine commit unavailable'
git -C "$engine" merge-base --is-ancestor "$pinned" "$head" || no_culprit 'active pin is not an ancestor of failed head'
scratch=$(mktemp -d "${TMPDIR:-/tmp}/pin-fail-triage.XXXXXXXX") || no_culprit 'could not create temporary directory'
trap 'rm -rf -- "$scratch"' EXIT
if ! timeout --kill-after=5 60 git -C "$engine" rev-list --first-parent --reverse "$pinned..$head" > "$scratch/candidates"; then
  no_culprit 'could not list engine candidates'
fi
mapfile -t candidates < "$scratch/candidates"
shorts=$(printf '%.7s ' "${candidates[@]}")
((${#candidates[@]} > 0)) || no_culprit "no candidates: $shorts"
first_parent=$(git -C "$engine" rev-parse "${candidates[0]}^1" 2>/dev/null || :)
[[ "$first_parent" == "$pinned" ]] || no_culprit "active pin is not on first-parent history; candidates: $shorts"
((${#candidates[@]} <= 5)) || no_culprit "more than five candidates: $shorts"
evidence=$log pin_source=$log
culprit=''
if ((${#candidates[@]} == 1)); then
  if awk '/pin-vecta: refusing pin / { for (i=1; i<=NF; i++) if ($i ~ /^(build_status|check_status)=[0-9]+$/) { split($i,a,"="); if (a[2] != 0) found=1 } } END { exit !found }' "$log" \
    || grep -Eq '^pin-vecta: refusing pin .*override' "$log"; then
    culprit=${candidates[0]}
  fi
else
  for candidate in "${candidates[@]}"; do
    candidate_rc=0
    (cd "$engine" && timeout --kill-after=5 500 bash tools/pin-vecta.sh \
      "$candidate" "$state_home/engine-pin-configs/$candidate") > "$scratch/candidate.log" 2>&1 || candidate_rc=$?
    if ((candidate_rc != 0)); then
      case $candidate_rc in 2|75|124|137) no_culprit "candidate ${candidate:0:7} unavailable rc=$candidate_rc; candidates: $shorts" ;; esac
      excluded "$scratch/candidate.log" && no_culprit "candidate ${candidate:0:7} had an excluded refusal; candidates: $shorts"
      culprit=$candidate evidence=$scratch/candidate.log pin_source="pin-vecta output of candidate ${candidate:0:7}"
      break
    fi
  done
fi
[[ -n "$culprit" ]] || no_culprit "no failing engine candidate; candidates: $shorts"
refusal_hit=$(grep -n -F 'pin-vecta: refusing pin' "$evidence" | tail -n 1 || true)
refusal_no=${refusal_hit%%:*}
[[ $refusal_no =~ ^[1-9][0-9]*$ ]] || no_culprit "no pin refusal line; candidates: $shorts"
pin_refusal=$(sed -n "$((refusal_no > 1 ? refusal_no - 1 : 1)),${refusal_no}p" "$evidence")
(cd "$engine" && ZF_MAIN_RED_REVERT_HOME=${ZF_MAIN_RED_REVERT_HOME:-$home} timeout --kill-after=5 120 bash tools/main-red-revert.sh \
  --culprit "$culprit" --reason "engine pin preparation failed at $culprit" --last-pinned "$pinned" --failed-head "$head" \
  --workflow "$failure_workflow" --run-id "$failure_run_id" --run-url "$failure_run_url" --pin-source "$pin_source" --pin-refusal "$pin_refusal") \
  > "$scratch/revert.log" 2>&1 || {
    revert_rc=$?
    cat "$scratch/revert.log"
    context_line=$(awk -F '\t' '$1 == "MAIN-RED-FAILURE-CONTEXT" { line=$0 } END { print line }' "$scratch/revert.log")
    context_details=''
    if [[ -n $context_line ]]; then
      IFS=$'\t' read -r context_marker context_workflow context_url context_suite <<<"$context_line"
      if [[ $context_marker == MAIN-RED-FAILURE-CONTEXT && $context_workflow == "$failure_workflow" \
        && $context_url == "$failure_run_url" && -n $context_suite ]]; then
        context_details="; failed check $context_workflow; run $context_url; failed job/suite $context_suite"
      fi
    fi
    grep -q 'PIN-FAIL-' "$scratch/revert.log" || alert PIN-FAIL-REVERT-CONFLICT "culprit=$culprit$context_details revert unavailable rc=$revert_rc"
    exit 0
  }
if grep -Fq 'main-red-revert: failed check details unavailable for ' "$scratch/revert.log"; then
  rm -f -- "$log.pin-fail-triaged"
  cat "$scratch/revert.log"
  exit 0
fi
cat "$scratch/revert.log"
