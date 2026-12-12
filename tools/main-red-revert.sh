#!/usr/bin/env bash
# Stop: touch "${ZF_MAIN_RED_REVERT_HOME:-$HOME/.zenoforge}/main-red-revert.stop".
# Hold: a line "<sha-prefix> <who> <epoch-seconds>" in "${ZF_MAIN_RED_REVERT_HOME:-$HOME/.zenoforge}/main-red-revert.hold" makes it only alert for ZF_MAIN_RED_REVERT_HOLD_SECS (default 7200); malformed or expired lines are ignored. A hold is not a decision: once it expires or is released, the same red head is decided again.
set -euo pipefail
export ZF_GH_NO_CACHE=1
source "$(dirname -- "${BASH_SOURCE[0]}")/../engine/lib.d/transport.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/../engine/lib.d/main-red.sh"

home=${ZF_MAIN_RED_REVERT_HOME:-$HOME/.zenoforge}
LOG_DIR=${LOG_DIR:-${AGENT_HOME:-$home}/logs}
declare -F guarded_write >/dev/null || guarded_write() { "$@"; }
declare -F guarded_issue_comment >/dev/null || guarded_issue_comment() { printf '%s\n' "$2" | gh issue comment "$1" --repo "$REPO" --body-file -; }
[[ -e $home/main-red-revert.stop ]] && { echo "main-red-revert: stop file present, nothing done"; exit 0; }
state=$home/main-red-revert.last
hold_alerted=$home/main-red-revert.hold-alerted
rerun_state=$home/main-red-revert.reruns
newer_rerun_state=$home/main-red-revert.newer-reruns
failed_rerun_state=$home/main-red-revert.failed-reruns
flaky_state=$home/main-red-revert.flaky
verdict_dispatch_state=$home/main-red-revert.verdict-dispatches
run_log_state=$home/main-red-revert.run.last
wait_newer_alert_state=$home/main-red-revert.wait-newer.last
alerts=${ZF_ALERTS_FILE:-${AGENT_HOME:-$home}/logs/head-watch.alerts}
dry=0 repo='' workflow=engine-tests branch=main pin_culprit='' reason='' pinned='' failed_head='' id='' pin_run_url='' run_url='' failure_job_or_suite='' failure_head_sha='' failure_context_loaded=0 pin_refusal='' pin_source=''
while (($#)); do
  case $1 in
    --dry-run) dry=1; shift ;;
    --repo) repo=$2; shift 2 ;;
    --workflow) workflow=$2; shift 2 ;;
    --branch) branch=$2; shift 2 ;;
    --culprit) pin_culprit=$2; shift 2 ;;
    --reason) reason=$2; shift 2 ;;
    --last-pinned) pinned=$2; shift 2 ;;
    --failed-head) failed_head=$2; shift 2 ;;
    --run-id) id=$2; shift 2 ;;
    --run-url) pin_run_url=$2; shift 2 ;;
    --pin-refusal) pin_refusal=$2; shift 2 ;;
    --pin-source) pin_source=$2; shift 2 ;;
    *) echo "usage: main-red-revert.sh [--dry-run] [--repo <owner/name>] [--workflow engine-tests] [--branch main]" >&2; exit 2 ;;
  esac
done
# Default repo comes from the clone's origin, so no repository name is written in the script.
repo=${repo:-$(git remote get-url origin | sed -E 's#^(https?://[^/]+/|[^@]+@[^:]+:)##; s#\.git$##')}
REPO=${REPO:-$repo}
export REPO
ZF_REPO_DIR="$(git rev-parse --show-toplevel)"
ZF_ENGINE_DIR="${ZF_ENGINE_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../engine" && pwd -P)}"
ZF_REPO="$REPO"
export ZF_REPO_DIR ZF_ENGINE_DIR ZF_REPO
if [[ -z "$pin_culprit" ]]; then source "$ZF_ENGINE_DIR/lib.sh"; fi

alert() { # <NAME> <details>: echoed always, appended to the alerts file unless dry run
  local name=$1 details=$2 line
  if [[ -n $pin_culprit ]]; then
    case $name in
      MAIN-RED-NO-CULPRIT) name=PIN-FAIL-NO-CULPRIT ;;
      MAIN-RED-FIX-IN-PROGRESS) name=PIN-FAIL-FIX-IN-PROGRESS ;;
      MAIN-RED-REVERT-CONFLICT) name=PIN-FAIL-REVERT-CONFLICT ;;
      MAIN-CI-AUTO-REVERT) name=PIN-FAIL-AUTO-REVERT ;;
    esac
    details="head=$failed_head pinned=$pinned $details"
  fi
  if ((failure_context_loaded)); then
    details+="; failed check $workflow; run $run_url; failed job/suite $failure_job_or_suite"
  fi
  line="$name $repo $branch $details"
  echo "$line"
  ((dry)) && return 0
  mkdir -p "$(dirname -- "$alerts")"
  if [[ $name == MAIN-RED-WAIT-NEWER ]]; then
    mkdir -p "$home"
    [[ -f $wait_newer_alert_state && $(<"$wait_newer_alert_state") == "$line" ]] && return 0
  fi
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $line" >>"$alerts"
  if [[ $name == MAIN-RED-WAIT-NEWER ]]; then printf '%s\n' "$line" >"$wait_newer_alert_state"; fi
}
decided() {
  ((dry)) || {
    if declare -F cleanup_completed_verdicts >/dev/null; then cleanup_completed_verdicts || exit 1; fi
    mkdir -p "$home"
    if [[ -n $pin_culprit ]]; then echo "$culprit" >>"$state"; else echo "${decision_sha:-$head}" >"$state"; fi
  }
}
open_conflict_issue() (
  local title="Main-red revert conflict: $culprit" existing_issues issue_number issue_body created_url conflict_list lock_fd
  mkdir -p "$home" || return 1
  exec {lock_fd}>"$home/main-red-revert.issue.lock" || return 1
  flock -x "$lock_fd" || return 1
  existing_issues=$(gh issue list -R "$repo" --state open --search "$culprit" --limit 100 --json number,title) || return 1
  issue_number=$(jq -r --arg title "$title" '[.[] | select(.title == $title)][0].number // empty' <<<"$existing_issues")
  if [[ -z $issue_number ]]; then
    conflict_list="  - ${conflict_paths//$'\n'/$'\n'  - }"
    issue_body=$(cat <<EOF
The automatic revert of a main-red culprit conflicted with later changes.

Culprit SHA: $culprit
Failed workflow: $workflow
Failed run: $id
Current main SHA: $head
Conflicting paths:
$conflict_list
EOF
)
    created_url=$(gh issue create -R "$repo" --title "$title" --label bug --label ready-for-agent --label auto-filed --body "$issue_body") || return 1
    issue_number=${created_url##*/}
  fi
  [[ $issue_number =~ ^[1-9][0-9]*$ ]] || return 1
  printf '%s\n' "$issue_number"
)
open_teammate_issue() (
  local title="Main-red teammate report: $culprit" existing_issues issue_number created_url lock_fd
  mkdir -p "$home" || return 1
  exec {lock_fd}>"$home/main-red-revert.issue.lock" || return 1
  flock -x "$lock_fd" || return 1
  existing_issues=$(gh issue list -R "$repo" --state open --search "$culprit" --limit 100 --json number,title) || return 1
  issue_number=$(jq -r --arg title "$title" '[.[] | select(.title == $title)][0].number // empty' <<<"$existing_issues")
  if [[ -z $issue_number ]]; then
    created_url=$(gh issue create -R "$repo" --title "$title" --label bug --label auto-filed --label session-owned \
      --assignee "$culprit_author" --body "$teammate_issue_body") || return 1
    issue_number=${created_url##*/}
  else
    gh issue edit "$issue_number" -R "$repo" --body "$teammate_issue_body" --add-label bug --add-label auto-filed \
      --add-label session-owned --add-assignee "$culprit_author" >/dev/null || return 1
  fi
  [[ $issue_number =~ ^[1-9][0-9]*$ ]] || return 1
  printf '%s\n' "$issue_number"
)
failed_files() {
  local log
  log=$(gh run view "$1" --repo "$repo" ${2:+--attempt "$2"} --log-failed 2>/dev/null) || return 1
  printf '%s\n' "$log" | sed -nE 's/.*FAIL ([^[:space:]]+) rc=[0-9]+.*/\1/p' | sort -u
}
failed_identity() {
  local files
  files=$(failed_files "$@" 2>/dev/null) || files=
  printf '%s\n' "${files:-<no named test>}"
}
record_flaky() {
  local id=$1 requested=$2 attempt=$3 cc=$4 test
  shift 4
  ((dry)) && return 0
  mkdir -p "$home"
  for test in "$@"; do
    printf '%s %s flaky %s run %s attempt %s failed, run %s attempt %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$repo" "$test" \
      "$id" "$requested" "$id" "$attempt" "$cc" >>"$flaky_state"
  done
}
resolve_failed_reruns() {
  local id requested run_json st cc attempt
  local -a keep=() orig=()
  [[ -f $failed_rerun_state ]] || return 0
  ((dry)) && return 0
  while read -r id requested; do
    [[ $id =~ ^[1-9][0-9]*$ && $requested =~ ^[1-9][0-9]*$ ]] || continue
    run_json=$(gh run view "$id" --repo "$repo" --json status,conclusion,attempt 2>/dev/null) || { keep+=("$id $requested"); continue; }
    st=$(jq -r '.status // ""' <<<"$run_json")
    cc=$(jq -r '.conclusion // ""' <<<"$run_json")
    attempt=$(jq -r '.attempt // 1' <<<"$run_json")
    if [[ $st == completed && $cc == success ]] && ((attempt > requested)); then
      mapfile -t orig < <(cat "$home/main-red-revert.rerun-$id.tests" 2>/dev/null)
      record_flaky "$id" "$requested" "$attempt" success "${orig[@]}"
    else
      keep+=("$id $requested")
    fi
  done <"$failed_rerun_state"
  : >"$failed_rerun_state"
  ((${#keep[@]})) && printf '%s\n' "${keep[@]}" | tail -n 30 >>"$failed_rerun_state"
  return 0
}
rerun_gate() {
  local run_json st cc attempt requested orig new common
  local -a gone=()
  local tests=$home/main-red-revert.rerun-$id.tests
  run_json=$(gh run view "$id" --repo "$repo" --json status,conclusion,attempt 2>/dev/null) \
    || { echo "main-red-revert: run $id unavailable before any revert; no revert"; exit 0; }
  st=$(jq -r '.status // ""' <<<"$run_json")
  cc=$(jq -r '.conclusion // ""' <<<"$run_json")
  attempt=$(jq -r '.attempt // 1' <<<"$run_json")
  requested=$(awk -v run_id="$id" '$1 == run_id { a = $2 } END { print a }' "$failed_rerun_state" 2>/dev/null || true)
  if [[ -z $requested ]] && ((attempt == 1)); then
    if ((dry)); then echo "WOULD-RERUN-FAILED $id ${culprit:0:7}"; exit 0; fi
    mkdir -p "$home"
    failed_identity "$id" >"$tests"
    gh run rerun "$id" --repo "$repo" --failed >/dev/null || { echo "main-red-revert: rerun request failed for run $id; retrying next tick"; exit 0; }
    printf '%s %s\n' "$id" "$attempt" >>"$failed_rerun_state"
    echo "rerunning the failed jobs of run $id before any revert of ${culprit:0:7}"
    exit 0
  fi
  if [[ $st != completed ]] || { [[ -n $requested ]] && ((attempt <= requested)); }; then
    echo "waiting for the rerun of run $id ($st, attempt $attempt)"; exit 0
  fi
  if [[ -n $requested ]]; then orig=$(cat "$tests" 2>/dev/null || true); else requested=$((attempt - 1)); orig=$(failed_identity "$id" "$requested"); fi
  new=$(failed_identity "$id")
  common=$(comm -12 <(sort -u <<<"$orig") <(sort -u <<<"$new"))
  if [[ $cc == failure && -n $common ]]; then return 0; fi
  if [[ $cc != success && $cc != failure ]]; then
    alert MAIN-RED-NO-CULPRIT "rerun of run $id ended $cc; culprit ${culprit:0:7} not reverted"; decided; exit 0
  fi
  if [[ $cc == failure ]]; then mapfile -t gone < <(comm -23 <(sort -u <<<"$orig") <(sort -u <<<"$new")); else mapfile -t gone < <(sort -u <<<"$orig"); fi
  record_flaky "$id" "$requested" "$attempt" "$cc" "${gone[@]}"
  decided; exit 0
}
load_failure_context() {
  local run_id=$1 expected_sha=${failure_head_sha:-${decision_sha:-$failed_head}} run_json suites job_names
  local -a suite_list=()
  [[ $run_id =~ ^[1-9][0-9]*$ && $workflow =~ ^[A-Za-z0-9_.-]+$ && $expected_sha =~ ^[0-9a-f]{40}$ ]] || return 1
  run_json=$(gh run view "$run_id" --repo "$repo" --json url,headSha,conclusion,name,jobs 2>/dev/null) || return 1
  jq -e --arg sha "$expected_sha" --arg check "$workflow" \
    '.headSha == $sha and .conclusion == "failure" and .name == $check and (.url | type == "string" and startswith("https://"))' \
    <<<"$run_json" >/dev/null || return 1
  run_url=$(jq -er '.url' <<<"$run_json") || return 1
  [[ -z $pin_run_url || $run_url == "$pin_run_url" ]] || return 1
  suites=$(failed_files "$run_id") || suites=
  if [[ -n $suites ]]; then
    mapfile -t suite_list <<<"$suites"
    failure_job_or_suite=$(printf '%s, ' "${suite_list[@]}")
    failure_job_or_suite=${failure_job_or_suite%, }
  else
    job_names=$(jq -er '[.jobs[]? | select(.conclusion == "failure") | .name | select(type == "string" and length > 0)] | unique | join(", ") | select(length > 0)' <<<"$run_json") || return 1
    failure_job_or_suite=$(tr '\r\n\t' '   ' <<<"$job_names")
  fi
  [[ -n $failure_job_or_suite ]] || return 1
  failure_context_loaded=1
}

git fetch -q --no-tags origin "+refs/heads/$branch:refs/remotes/origin/$branch"
head=$(git rev-parse "origin/$branch")
if [[ -n $pin_culprit ]]; then
  state=$home/pin-fail-revert.decided
  hold_alerted=$home/pin-fail-revert.hold-alerted
  culprit=$(git rev-parse --verify -q "$pin_culprit^{commit}") || { alert MAIN-RED-NO-CULPRIT "culprit $pin_culprit is unavailable"; exit 0; }
  [[ -n $reason && $pinned =~ ^[0-9a-f]{40}$ && $failed_head =~ ^[0-9a-f]{40}$ ]] \
    && git merge-base --is-ancestor "$failed_head" "$head" \
    && git merge-base --is-ancestor "$culprit" "$failed_head" \
    || { alert MAIN-RED-NO-CULPRIT "culprit $culprit is not in the failed main history"; exit 0; }
  [[ ! -f $state ]] || ! grep -Fxq "$culprit" "$state" || { echo "already decided for ${culprit:0:7}"; exit 0; }
  good=$pinned
else
runs=$(gh run list -R "$repo" --branch "$branch" --workflow "$workflow" --limit 30 --json headSha,status,conclusion,databaseId,createdAt,attempt)
# Newest run on a commit: sets st, cc (conclusion) and id; st=none when the commit has no run.
read_run() {
  local mode=${2:-all} filter=${3:-none} run_data=${4:-$runs}
  IFS='|' read -r st cc id run_sha run_attempt <<<"$(jq -r --arg s "$1" --arg m "$mode" --arg f "$filter" '[.[] | select(($s == "" or .headSha == $s) and ($m == "all" or .status == "completed") and ($f != "ignore-cancelled" or .conclusion != "cancelled"))] | sort_by(.createdAt) | last // empty | "\(.status)|\(.conclusion // "")|\(.databaseId)|\(.headSha)|\(.attempt // 1)"' <<<"$run_data")" || true
  [[ -n ${st:-} ]] || st=none
  [[ ${run_attempt:-} =~ ^[1-9][0-9]*$ ]] || run_attempt=1
}
read_verdict_run() {
  local sha=$1 ref="zf-verdict/$1" run_data
  run_data=$(gh run list -R "$repo" --branch "$ref" --workflow "$workflow" --limit 10 --json headSha,status,conclusion,databaseId,createdAt,attempt) || return 1
  verdict_run_count=$(jq --arg s "$sha" '[.[] | select(.headSha == $s)] | length' <<<"$run_data") || return 1
  read_run "$sha" all none "$run_data"
}
forget_verdict_dispatch() {
  local sha=$1 ref="zf-verdict/$1" state_tmp
  if git ls-remote --exit-code --heads origin "refs/heads/$ref" >/dev/null 2>&1; then
    git push -q origin --delete "$ref" || return 1
  fi
  if [[ -f $verdict_dispatch_state ]]; then
    state_tmp=$verdict_dispatch_state.tmp
    grep -Fxv "$sha" "$verdict_dispatch_state" >"$state_tmp" || :
    mv -- "$state_tmp" "$verdict_dispatch_state"
  fi
}
record_verdict_dispatch() {
  local sha=$1
  mkdir -p "$home"
  if [[ ! -f $verdict_dispatch_state ]] || ! grep -Fxq "$sha" "$verdict_dispatch_state"; then
    printf '%s\n' "$sha" >>"$verdict_dispatch_state"
  fi
  tail -n 30 "$verdict_dispatch_state" >"$verdict_dispatch_state.tmp"
  mv -- "$verdict_dispatch_state.tmp" "$verdict_dispatch_state"
}
cleanup_completed_verdicts() {
  local sha
  local -a dispatched=()
  ((dry)) && return 0
  [[ -f $verdict_dispatch_state ]] || return 0
  mapfile -t dispatched <"$verdict_dispatch_state"
  for sha in "${dispatched[@]}"; do
    [[ $sha =~ ^[0-9a-f]{40}$ ]] || continue
    read_verdict_run "$sha" || return 1
    if [[ $st == completed && ( $cc == success || $cc == failure ) ]]; then
      forget_verdict_dispatch "$sha" || return 1
    fi
  done
}
dispatch_verdict() {
  local sha=$1 ref="zf-verdict/$1"
  git push -q origin "$sha:refs/heads/$ref" || { echo "main-red-revert: could not push verdict ref $ref" >&2; return 1; }
  gh workflow run "$workflow" --repo "$repo" --ref "$ref" >/dev/null || { echo "main-red-revert: could not dispatch $workflow for $sha" >&2; return 1; }
  record_verdict_dispatch "$sha"
  echo "MAIN-RED-VERDICT-DISPATCH $repo $branch candidate $sha ref $ref"
}
await_candidate_verdict() {
  local sha=$1
  read_verdict_run "$sha"
  if [[ $st == completed && ( $cc == success || $cc == failure ) ]]; then
    ((dry)) || record_verdict_dispatch "$sha"
    return 0
  fi
  if [[ $st != none && $st != completed ]]; then
    echo "waiting for the dispatched run of ${sha:0:7} ($st)"
    exit 0
  fi
  if [[ $st == none && -f $verdict_dispatch_state ]] && grep -Fxq "$sha" "$verdict_dispatch_state"; then
    echo "waiting for the dispatched verdict of ${sha:0:7}"
    exit 0
  fi
  if [[ $st == completed && $verdict_run_count -ge 2 ]]; then
    if ((dry)); then echo "WOULD-STOP-DISPATCH $sha"; exit 0; fi
    alert MAIN-RED-NO-CULPRIT "candidate ${sha:0:7} has no usable verdict after $verdict_run_count dispatched runs"
    forget_verdict_dispatch "$sha" || { echo "main-red-revert: could not delete verdict ref zf-verdict/$sha" >&2; exit 1; }
    decided
    exit 0
  fi
  if ((dry)); then echo "WOULD-DISPATCH $sha"; exit 0; fi
  dispatch_verdict "$sha" || exit 1
  exit 0
}
main_red_failure_message() {
  local log line
  log=$(gh run view "$1" --repo "$repo" --log-failed 2>/dev/null) || return 1
  line=$(grep -m1 -E 'not ok - |AssertionError|Error:' <<<"$log" || true)
  [[ -n $line ]] || line=$(grep -m1 -E 'FAIL .* rc=[0-9]+' <<<"$log" || true)
  [[ -n $line ]] || return 1
  if [[ $line == *"not ok - "* ]]; then line="not ok - ${line#*not ok - }"; fi
  line=$(tr '\r\t' '  ' <<<"$line")
  printf '%s\n' "${line:0:500}"
}
has_new_failed_files() {
  local parent_files=$1 current_files=$2 missing added
  [[ -n $parent_files && -n $current_files ]] || return 1
  missing=$(comm -23 <(printf '%s\n' "$parent_files") <(printf '%s\n' "$current_files"))
  added=$(comm -13 <(printf '%s\n' "$parent_files") <(printf '%s\n' "$current_files"))
  [[ -z $missing && -n $added ]]
}
has_new_failed_files_in_runs() {
  local parent_files current_files
  parent_files=$(failed_files "$1") || return 2
  current_files=$(failed_files "$2") || return 2
  [[ -n $parent_files && -n $current_files ]] || return 2
  has_new_failed_files "$parent_files" "$current_files"
}
related_sources_for_tests() {
  local root
  root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
  node --input-type=module - "$root/engine/focused-test-paths.mjs" "$@" <<'NODE'
import { pathToFileURL } from "node:url";
const { RELATED_TESTS } = await import(pathToFileURL(process.argv[2]));
const failedTests = new Set(process.argv.slice(3));
for (const [source, tests] of RELATED_TESTS) {
  if (tests.some((test) => failedTests.has(test))) process.stdout.write(`${source}\n`);
}
NODE
}
wait_newer() {
  local commit=$1 reason=${2:-} state requested_attempt
  read_run "$commit"
  state="$st${cc:+ $cc}"
  alert MAIN-RED-WAIT-NEWER "red run ${decision_sha:0:7} may be fixed by newer commit ${commit:0:7} while its run is $state${reason:+; $reason}"
  if [[ $st == completed && $cc == cancelled && $id =~ ^[1-9][0-9]*$ ]]; then
    requested_attempt=
    if [[ -f $newer_rerun_state ]]; then
      requested_attempt=$(awk -v run_id="$id" '$1 == run_id { attempt = $2 } END { print attempt }' "$newer_rerun_state")
    fi
    if [[ -n $requested_attempt ]]; then
      if [[ ! $requested_attempt =~ ^[1-9][0-9]*$ ]]; then
        echo "main-red-revert: invalid newer rerun state for run $id" >&2
        exit 1
      fi
      if ((run_attempt <= requested_attempt)); then
        echo "waiting for the rerun of ${commit:0:7} (attempt $((requested_attempt + 1)))"
      fi
      exit 0
    fi
    if ((dry)); then echo "WOULD-RERUN $id $commit"; exit 0; fi
    mkdir -p "$home"
    if gh run rerun "$id" --repo "$repo" >/dev/null; then
      printf '%s %s\n' "$id" "$run_attempt" >>"$newer_rerun_state"
      tail -n 30 "$newer_rerun_state" >"$newer_rerun_state.tmp"
      mv -- "$newer_rerun_state.tmp" "$newer_rerun_state"
      alert MAIN-RED-RERUN "run $id commit $commit red run $decision_sha"
    else
      echo "main-red-revert: rerun request failed for run $id; retrying next tick"
    fi
  fi
  exit 0
}

read_run "$head"
run_verdict="$repo|$branch|$workflow|$head|${id:-}|$st|${cc:-}"
if ((dry)) || [[ ! -f $run_log_state ]] || [[ $(<"$run_log_state") != "$run_verdict" ]]; then
  echo "HEAD ${head:0:7} run: $st${cc:+ $cc}"
  if ((!dry)); then
    mkdir -p "$home"
    printf '%s\n' "$run_verdict" >"$run_log_state"
  fi
fi
resolve_failed_reruns
read_run "" completed ignore-cancelled
[[ $st == completed ]] || { echo "no completed main run, nothing to do"; exit 0; }
decision_sha=$run_sha
decision_run_id=$id
echo "NEWEST-COMPLETED ${decision_sha:0:7} run: completed${cc:+ $cc}"
[[ $cc == failure ]] || { cleanup_completed_verdicts || exit 1; echo "main is not red, nothing to do"; exit 0; }
[[ $decision_sha =~ ^[0-9a-f]{40}$ ]] || { alert MAIN-RED-NO-CULPRIT "completed red run has no commit"; decided; exit 0; }
[[ -f $state && $(cat "$state") == "$decision_sha" ]] && { cleanup_completed_verdicts || exit 1; echo "already decided for ${decision_sha:0:7}"; exit 0; }
if ! git merge-base --is-ancestor "$decision_sha" "$head"; then
  alert MAIN-RED-NO-CULPRIT "red run ${decision_sha:0:7} is no longer on $branch"
  decided
  exit 0
fi
mapfile -t run_commits < <(jq -r '[.[] | .headSha | select(type == "string")] | unique[]' <<<"$runs")
waiting_commits=()
for c in "${run_commits[@]}"; do
  [[ $c =~ ^[0-9a-f]{40}$ && $c != "$decision_sha" ]] || continue
  git merge-base --is-ancestor "$decision_sha" "$c" || continue
  git merge-base --is-ancestor "$c" "$head" || continue
  read_run "$c"
  if [[ $st != none && ( $st != completed || $cc == cancelled ) ]]; then
    waiting_commits+=("$c")
  fi
done
if ((${#waiting_commits[@]})); then
  failed_test_text=
  if ! failed_test_text=$(failed_files "$decision_run_id") || [[ -z $failed_test_text ]]; then
    for newer in "${waiting_commits[@]}"; do
      parent=$(git rev-parse --verify -q "$newer^1" 2>/dev/null || :)
      [[ -n $parent ]] || continue
      if ! git diff --quiet --no-renames "$parent" "$newer"; then
        wait_newer "$newer" "failed test paths unavailable"
      fi
    done
  else
    mapfile -t failed_test_paths <<<"$failed_test_text"
    related_source_text=$(related_sources_for_tests "${failed_test_paths[@]}") || {
      echo "main-red-revert: could not map failed test files to sources" >&2
      exit 1
    }
    relevant_paths=("${failed_test_paths[@]}")
    if [[ -n $related_source_text ]]; then
      mapfile -t related_source_paths <<<"$related_source_text"
      relevant_paths+=("${related_source_paths[@]}")
    fi
    for newer in "${waiting_commits[@]}"; do
      parent=$(git rev-parse --verify -q "$newer^1" 2>/dev/null || :)
      [[ -n $parent ]] || continue
      mapfile -t changed_paths < <(git diff --no-renames --name-only "$parent" "$newer")
      for changed in "${changed_paths[@]}"; do
        for relevant in "${relevant_paths[@]}"; do
          case $changed in
            $relevant)
              wait_newer "$newer"
              ;;
          esac
        done
      done
    done
  fi
fi

mapfile -t hist < <(git rev-list --first-parent -n 31 "$decision_sha")
good=
culprit=
for ((i = 1; i < ${#hist[@]}; i++)); do
  read_run "${hist[i]}" completed
  [[ $st == completed && $cc == success ]] && { good=${hist[i]}; break; }
done
parent=$(git rev-parse --verify -q "$decision_sha^1" 2>/dev/null || :)
if [[ -n $parent ]]; then
  read_run "$parent" completed
  if [[ $st == completed && $cc == failure ]]; then
    parent_id=$id
    current_id=$decision_run_id
    delta_status=0
    has_new_failed_files_in_runs "$parent_id" "$current_id" || delta_status=$?
    if [[ -z $good ]] && ((delta_status == 0)); then
      culprit=$decision_sha
      id=$decision_run_id
    elif ((delta_status == 1)); then
      echo "red run ${decision_sha:0:7} adds no failing files over ${parent:0:7}; nothing to do"
      decided
      exit 0
    fi
  fi
fi
if [[ -z $culprit ]]; then
  if [[ -n $good ]]; then
    mapfile -t cands < <(git rev-list --first-parent --reverse "$good..$decision_sha")
  else
    mapfile -t cands < <(git rev-list --first-parent --reverse -n 31 "$decision_sha")
  fi
  for c in "${cands[@]}"; do
    read_run "$c" completed
    if [[ $st != completed || ( $cc != success && $cc != failure ) ]]; then
      read_run "$c"
      if [[ $st != none && $st != completed ]]; then echo "waiting for the run of ${c:0:7} ($st)"; exit 0; fi
      if [[ $st == completed && $cc != cancelled && $cc != success && $cc != failure ]]; then
        await_candidate_verdict "$c"
      fi
      if [[ -f $verdict_dispatch_state ]] && grep -Fxq "$c" "$verdict_dispatch_state"; then
        await_candidate_verdict "$c"
      fi
    fi
    if [[ $st == completed && $cc == success ]]; then good=$c; continue; fi
    if [[ $st == completed && $cc == failure ]]; then
      candidate_id=$id
      candidate_parent=$(git rev-parse --verify -q "$c^1" 2>/dev/null || :)
      st=none cc='' id=''
      if [[ -n $candidate_parent ]]; then
        read_run "$candidate_parent"
        if [[ $st != completed || ( $cc != success && $cc != failure ) ]]; then
          if [[ $st != none && $st != completed ]]; then echo "waiting for the parent run of ${c:0:7} ($st)"; exit 0; fi
          await_candidate_verdict "$candidate_parent"
        fi
      fi
      if [[ $st == completed && $cc == success ]]; then
        culprit=$c
        good=$candidate_parent
        id=$candidate_id
        break
      fi
      if [[ $st == completed && $cc == failure ]]; then
        if has_new_failed_files_in_runs "$id" "$candidate_id"; then
          culprit=$c
          id=$candidate_id
          break
        fi
        continue
      fi
      alert MAIN-RED-NO-CULPRIT "commit ${c:0:7} has no completed parent verdict before red ${decision_sha:0:7}; candidates: $(printf '%.7s ' "${cands[@]}")"
      decided; exit 0
    fi
    if [[ $st == none ]]; then read_run "$c"; fi
    [[ $st == none ]] && continue
    if [[ $st != completed ]]; then echo "waiting for the run of ${c:0:7} ($st)"; exit 0; fi
    if [[ $cc == cancelled && $id =~ ^[1-9][0-9]*$ ]]; then
      requested_attempt=
      if [[ -f $rerun_state ]]; then
        requested_attempt=$(awk -v run_id="$id" '$1 == run_id { print $2; exit }' "$rerun_state")
      fi
      if [[ -n $requested_attempt ]]; then
        if [[ ! $requested_attempt =~ ^[1-9][0-9]*$ ]]; then
          echo "main-red-revert: invalid rerun state for run $id" >&2
          exit 1
        fi
        if ((run_attempt <= requested_attempt)); then
          echo "waiting for the rerun of ${c:0:7} (attempt $((requested_attempt + 1)))"
          exit 0
        fi
      else
        if ((dry)); then echo "WOULD-RERUN $id $c"; exit 0; fi
        mkdir -p "$home"
        if gh run rerun "$id" --repo "$repo" >/dev/null; then
          printf '%s %s\n' "$id" "$run_attempt" >>"$rerun_state"
          alert MAIN-RED-RERUN "run $id commit $c red run $decision_sha"
        else
          echo "main-red-revert: rerun request failed for run $id; retrying next tick"
        fi
        exit 0
      fi
    fi
    alert MAIN-RED-NO-CULPRIT "red run $decision_sha was not reverted: commit ${c:0:7} has no usable completed run ($st${cc:+ $cc}); candidates: $(printf '%.7s ' "${cands[@]}")"
    decided; exit 0
  done
fi
fi
[[ -n $culprit ]] || { alert MAIN-RED-NO-CULPRIT "no new failing commit before ${decision_sha:0:7}"; decided; exit 0; }
if [[ -n ${decision_run_id:-} && $culprit == "${decision_sha:-}" ]]; then id=$decision_run_id; fi
git merge-base --is-ancestor "$culprit" "$head" || { alert MAIN-RED-NO-CULPRIT "culprit ${culprit:0:7} is no longer on $branch"; decided; exit 0; }
subject=$(git log -1 --format=%s "$culprit")
later=$(git log --format='%s%n%b' "$culprit..$head")
if [[ $subject == Revert* ]]; then
  alert MAIN-RED-NO-CULPRIT "culprit ${culprit:0:7} is a revert: $subject"; decided; exit 0
fi
if grep -Fq -e "Revert \"$subject\"" -e "$culprit" <<<"$later"; then
  alert MAIN-RED-NO-CULPRIT "culprit ${culprit:0:7} is already reverted on $branch"; decided; exit 0
fi
if [[ -z $pin_culprit ]]; then
  if ! culprit_author=$(gh api "repos/$repo/commits/$culprit" --jq '.author.login // empty'); then
    echo "main-red-revert: waiting for GitHub author lookup for culprit ${culprit:0:7}"
    exit 0
  fi
  if [[ -z $culprit_author ]]; then
    echo "main-red-revert: waiting for GitHub author identity for culprit ${culprit:0:7}"
    exit 0
  fi
  repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
  priority_file=${HAND_PRIORITY_STATE:-}
  if [[ -z $priority_file ]]; then
    priority_root=${ZF_CONFIG_ROOT:-${ZF_REPO_DIR:-$repo_root}/.zenoforge}
    priority_file=$priority_root/state/hand-priority.json
    [[ -r $priority_file ]] || priority_file=${ZF_ENGINE_DIR:-$repo_root/engine}/state/hand-priority.json
  fi
  if [[ ! -r $priority_file ]] || ! jq -e 'type == "object" and (.teammate_pr_authors | type == "array") and all(.teammate_pr_authors[]; type == "string")' \
    "$priority_file" >/dev/null 2>&1; then
    echo "main-red-revert: waiting for teammate author policy for culprit ${culprit:0:7}"
    exit 0
  fi
  if jq -e --arg author "$culprit_author" --arg owner "${repo%%/*}" '
    ($author | ascii_downcase) as $author
    | ($owner | ascii_downcase) as $owner
    | $author != "" and ($author == $owner or any(.teammate_pr_authors[]; ascii_downcase == $author))
  ' "$priority_file" >/dev/null 2>&1; then
    if ((dry)); then echo "WOULD-REPORT-TEAMMATE $culprit @$culprit_author"; exit 0; fi
    failure_message=$(main_red_failure_message "$id") || failure_message="No failure message was present in workflow run #$id."
    teammate_issue_body=$(cat <<EOF
The attributed main-red commit was authored by a teammate. The automatic revert was skipped.

Commit: [$culprit](https://github.com/$repo/commit/$culprit)
Subject: $subject
Author: @$culprit_author
Red check: [workflow $workflow, run #$id](https://github.com/$repo/actions/runs/$id)
Failing message: $failure_message
EOF
)
    if ! teammate_issue=$(open_teammate_issue); then
      alert MAIN-RED-TEAMMATE "culprit $culprit author @$culprit_author; issue open or update failed"
      exit 1
    fi
    alert MAIN-RED-TEAMMATE "culprit $culprit author @$culprit_author $subject; not reverted; issue #$teammate_issue; workflow $workflow run $id"
    decided
    exit 0
  fi
fi
# Someone is fixing the culprit: a fresh claim line in the hold file, or an open PR that names it.
hold_file=$home/main-red-revert.hold
hold_shown=$hold_file; [[ $hold_shown == "$HOME"/* ]] && hold_shown="~${hold_shown#"$HOME"}"
claimhint="; to fix a commit yourself next time claim it first: echo \"${culprit:0:7} <you> \$(date +%s)\" >> $hold_shown"
holder="$(main_red_revert_claim_holder "$culprit")" || {
  claim_status=$?
  ((claim_status == 1)) || exit "$claim_status"
}
if [[ -z $holder ]]; then
  if ! open_prs=$(gh pr list -R "$repo" --state open --search "${culprit:0:7}" --json number,headRefName 2>/dev/null); then
    if [[ -n $pin_culprit ]]; then
      alert MAIN-RED-NO-CULPRIT "could not check open PRs for culprit ${culprit:0:7}"
      decided; exit 0
    fi
    pr=
  else
    generated_revert_head="agent/main-red-revert-${culprit:0:12}"
    pr=$(jq -r --arg generated "$generated_revert_head" \
      '[.[] | select(.headRefName != $generated)][0].number // empty' <<<"$open_prs" 2>/dev/null) || pr=
  fi
  if [[ -n $pr ]]; then holder="PR #$pr"; fi
fi
if [[ -n $holder ]]; then
  if ((dry)); then echo "WOULD-HOLD $culprit $holder"; exit 0; fi
  hold_key="$culprit $holder"
  if [[ ! -f $hold_alerted || $(<"$hold_alerted") != "$hold_key" ]]; then
    if [[ -n $pin_culprit ]]; then
      alert MAIN-RED-FIX-IN-PROGRESS "culprit ${culprit:0:7} $subject is being fixed by $holder; not reverted"
    else
      alert MAIN-RED-FIX-IN-PROGRESS "culprit ${culprit:0:7} $subject is being fixed by $holder; not reverted. If the fix does not land, the claim expiring or being removed lets the next pass revert this head"
    fi
    mkdir -p "$home"; printf '%s\n' "$hold_key" >"$hold_alerted"
  fi
  exit 0
fi
[[ -n $pin_source ]] || rerun_gate
if ((dry)); then echo "WOULD-REVERT $culprit $subject"; exit 0; fi
rm -f "$hold_alerted"
if [[ -n $pin_culprit ]]; then failure_head_sha=$failed_head; else failure_head_sha=$culprit; fi
if ! load_failure_context "$id"; then
  echo "main-red-revert: failed check details unavailable for $workflow run ${id:-unknown}; no revert"
  exit 0
fi
printf 'MAIN-RED-FAILURE-CONTEXT\t%s\t%s\t%s\n' "$workflow" "$run_url" "$failure_job_or_suite"

mapfile -t added_suites < <(
  git diff --no-renames --diff-filter=A --name-only "$culprit^1" "$culprit" -- engine/ |
    while IFS= read -r path; do
      rel=${path#engine/}
      [[ $path == engine/* && $rel =~ (\.test\.(sh|mjs)$|(^|/)test-[^/]+\.sh$) ]] && printf '%s\n' "$rel"
    done | LC_ALL=C sort -u
)
wt=$(mktemp -d "${TMPDIR:-/tmp}/main-red-revert.XXXXXX")/wt
trap 'git worktree remove --force "$wt" 2>/dev/null || true; rm -rf -- "$(dirname -- "$wt")"' EXIT
git worktree add -q --detach "$wt" "origin/$branch"
mflag=
if (($(git rev-list --parents -n 1 "$culprit" | wc -w) > 2)); then mflag=1; fi # merge commit: revert against its first parent
if ! git -C "$wt" revert --no-commit ${mflag:+-m 1} "$culprit" >/dev/null 2>&1; then
  conflict_paths=$(git -C "$wt" diff --name-only --diff-filter=U | LC_ALL=C sort -u)
  git -C "$wt" revert --abort >/dev/null 2>&1 || true
  if [[ -n $pin_culprit ]]; then
    alert MAIN-RED-REVERT-CONFLICT "revert of ${culprit:0:7} ($subject) conflicts with later commits"
  elif [[ -n $conflict_paths ]]; then
    if ! conflict_issue=$(open_conflict_issue); then
      alert MAIN-RED-REVERT-CONFLICT "revert of ${culprit:0:7} ($subject) conflicts with later commits; agent-ready recovery issue creation failed"
      exit 1
    fi
    alert MAIN-RED-REVERT-CONFLICT "revert of ${culprit:0:7} ($subject) conflicts with later commits; recovery issue #$conflict_issue is open"
  else
    alert MAIN-RED-REVERT-CONFLICT "revert of ${culprit:0:7} ($subject) could not be applied"
  fi
  decided; exit 0
fi
retirement_suites=()
for rel in "${added_suites[@]}"; do
  [[ -e $wt/engine/$rel || -L $wt/engine/$rel ]] || retirement_suites+=("$rel")
done
pr_number=
if ((${#retirement_suites[@]})); then
  pr_number=$(sed -nE 's/.*\(#([0-9]+)\).*/\1/p' <<<"$subject" | head -1)
  if [[ -z $pr_number ]]; then
    pr_number=$(gh api "repos/$repo/commits/$culprit/pulls" --jq '.[0].number // empty' 2>/dev/null || :)
  fi
  if [[ ! $pr_number =~ ^[0-9]+$ ]]; then
    alert MAIN-RED-NO-CULPRIT "could not identify the PR number for suite-adding culprit ${culprit:0:7}"
    decided
    exit 0
  fi
fi
if [[ -n $pin_culprit ]]; then
printf 'Revert "%s"\n\nAutomatic revert: %s; last pinned %s; failed head %s.\n\nThis reverts commit %s.\n' \
  "$subject" "$reason" "$pinned" "$failed_head" "$culprit" | git -C "$wt" commit -q -F -
else
printf 'Revert "%s"\n\nAutomatic revert: %s on %s failed at %s (run %s); last green %s.\nRe-land with a fix.\n\nThis reverts commit %s.\n' \
  "$subject" "$workflow" "$branch" "${culprit:0:7}" "$id" "${good:0:7}" "$culprit" | git -C "$wt" commit -q -F -
fi
revert_sha=$(git -C "$wt" rev-parse HEAD)
if ((${#retirement_suites[@]})); then
  retired_file=engine/publish-preflight/retired-suites.txt
  mkdir -p "$wt/$(dirname -- "$retired_file")"
  revert_date=$(git -C "$wt" show -s --format=%cs "$revert_sha")
  for rel in "${retirement_suites[@]}"; do
    printf '%s reverted with #%s by %s (%s); returns with the redo\n' \
      "$rel" "$pr_number" "${revert_sha:0:8}" "$revert_date" >>"$wt/$retired_file"
  done
  git -C "$wt" add -- "$retired_file"
  git -C "$wt" commit -q -m 'Retire suites removed by automatic revert'
fi
revert_branch="agent/main-red-revert-${culprit:0:12}"
remote_revert="$(git -C "$wt" ls-remote --heads origin "refs/heads/$revert_branch")" \
  || { alert MAIN-RED-REVERT-CONFLICT "could not check revert branch for ${culprit:0:7}"; exit 1; }
remote_revert_sha="${remote_revert%%$'\t'*}"
if [[ -n "$remote_revert_sha" ]]; then
  git -C "$wt" fetch -q origin "refs/heads/$revert_branch:refs/remotes/origin/$revert_branch" \
    || { alert MAIN-RED-REVERT-CONFLICT "could not fetch existing revert branch for ${culprit:0:7}"; exit 1; }
  existing_revert_message="$(git -C "$wt" show -s --format=%B "refs/remotes/origin/$revert_branch")" || existing_revert_message=''
  if ! grep -Fxq "This reverts commit $culprit." <<<"$existing_revert_message"; then
    alert MAIN-RED-REVERT-CONFLICT "existing revert branch does not revert ${culprit:0:7}"
    exit 1
  fi
  git -C "$wt" checkout -q --detach "refs/remotes/origin/$revert_branch" \
    || { alert MAIN-RED-REVERT-CONFLICT "could not reuse existing revert branch for ${culprit:0:7}"; exit 1; }
  revert_sha="$remote_revert_sha"
else
  git -C "$wt" switch -q -c "$revert_branch" || { alert MAIN-RED-REVERT-CONFLICT "could not prepare revert branch for ${culprit:0:7}"; exit 1; }
  push_stderr=$(dirname -- "$wt")/push.stderr
  for attempt in 1 2 3; do
    if git -C "$wt" push -q -u origin "$revert_branch" 2>"$push_stderr"; then
      cat "$push_stderr" >&2
      break
    fi
    if ((attempt < 3)) && agent_transport_is_transient "$(<"$push_stderr")"; then
      echo "git push: transient failure; retrying after ${attempt}s backoff (attempt $((attempt + 1))/3)" >&2
      sleep "$attempt"
    else
      cat "$push_stderr" >&2
      alert MAIN-RED-REVERT-CONFLICT "push of revert branch for ${culprit:0:7} failed"; [[ -z $pin_culprit ]] || decided; exit 0
    fi
  done
fi
actual_revert_sha="$(git -C "$wt" log --format=%H --grep="This reverts commit $culprit." -1 HEAD 2>/dev/null)" \
  || { alert MAIN-RED-REVERT-CONFLICT "could not identify the revert commit for ${culprit:0:7}"; exit 1; }
[[ "$actual_revert_sha" =~ ^[0-9a-f]{40}$ ]] \
  || { alert MAIN-RED-REVERT-CONFLICT "revert commit unavailable for ${culprit:0:7}"; exit 1; }
pr_number=$(gh pr list -R "$repo" --head "$revert_branch" --state open --json number -q '.[0].number // empty' 2>/dev/null || true)
pr_title="Revert ${subject} after ${workflow} failure"
pr_body_file="$(dirname -- "$wt")/revert-pr-body.md"
pr_opened=0 pr_body_changed=0 pr_action=''
if [[ -n $pin_culprit ]]; then
  pr_title="Revert ${subject} after engine pin preparation failure"
  pr_intro="Automated revert: engine pin preparation (pin dry run) failed at ${culprit:0:7}; last pinned ${pinned:0:7}, failed head ${failed_head:0:7}."
  pr_evidence="Pin refusal from $pin_source:
$(sed 's/^/> /' <<<"$pin_refusal")"
else
  pr_intro="Automated revert after $workflow failed at ${culprit:0:7}."
  failing_line=$(main_red_failure_message "$id") || failing_line='none in the failed run log'
  pr_evidence="Failing log line: $failing_line"
fi
cat >"$pr_body_file" <<EOF
$pr_intro

Failed check: $workflow
Run URL: $run_url
Failed run: #$id
Failed job or suite: $failure_job_or_suite
$pr_evidence

This reverts commit $culprit.

## prior-art

no external prior art: this PR reverts the commit identified by the failed workflow.
EOF
if [[ ! $pr_number =~ ^[1-9][0-9]*$ ]]; then
  pr_url=$(gh pr create -R "$repo" --base "$branch" --head "$revert_branch" --title "$pr_title" --body-file "$pr_body_file") \
    || { alert MAIN-RED-REVERT-CONFLICT "could not open revert PR for ${culprit:0:7}"; exit 1; }
  pr_number=${pr_url##*/}
  pr_opened=1 pr_body_changed=1
else
  existing_pr_body=$(gh pr view "$pr_number" -R "$repo" --json body --jq .body 2>/dev/null) \
    || { alert MAIN-RED-REVERT-CONFLICT "could not read revert PR #$pr_number for ${culprit:0:7}"; exit 1; }
  if [[ -z $existing_pr_body ]]; then
    existing_pr_body=$(<"$pr_body_file")
    pr_body_changed=1
  fi
  if [[ $existing_pr_body != *'## prior-art'* ]]; then
    existing_pr_body+=$'\n\n## prior-art\n\nno external prior art: this PR reverts the commit identified by the failed workflow.'
    pr_body_changed=1
  fi
  if [[ $existing_pr_body != *"Failed check: $workflow"* || $existing_pr_body != *"Run URL: $run_url"* \
    || $existing_pr_body != *"Failed job or suite: $failure_job_or_suite"* ]]; then
    {
      printf '%s\n\n' "$existing_pr_body"
      printf '### Additional failure context\n\nFailed check: %s\nRun URL: %s\nFailed job or suite: %s\n' \
        "$workflow" "$run_url" "$failure_job_or_suite"
    } >"$pr_body_file"
    pr_body_changed=1
  else
    printf '%s\n' "$existing_pr_body" >"$pr_body_file"
  fi
  if ((pr_body_changed)); then
    gh pr edit "$pr_number" -R "$repo" --body-file "$pr_body_file" \
      || { alert MAIN-RED-REVERT-CONFLICT "could not update revert PR #$pr_number for ${culprit:0:7}"; exit 1; }
  fi
fi
[[ $pr_number =~ ^[1-9][0-9]*$ ]] || { alert MAIN-RED-REVERT-CONFLICT "revert PR number unavailable for ${culprit:0:7}"; exit 1; }
if [[ -z "$pin_culprit" ]]; then
  incident_issue="$(main_red_ticket_for_culprit "$culprit" "$subject" "$repo" 2>/dev/null || true)"
  if [[ "$incident_issue" =~ ^[1-9][0-9]*$ ]]; then
    if ! main_red_reopen_ticket "$incident_issue" "$culprit" "$failure_head_sha" "$id" \
        "PR #$pr_number" "$actual_revert_sha" "$workflow" "$failure_job_or_suite"; then
      alert MAIN-RED-REVERT-CONFLICT "could not record the incident class on issue #$incident_issue for ${culprit:0:7}"
      exit 1
    fi
  fi
fi
if ((pr_opened || pr_body_changed)); then
  if ((pr_opened)); then pr_action=opened; else pr_action=updated; fi
  if [[ -n $pin_culprit ]]; then
    alert MAIN-CI-AUTO-REVERT "culprit $culprit $subject; revert PR #$pr_number $pr_action at ${revert_sha:0:7}"
  else
    alert MAIN-CI-AUTO-REVERT "culprit ${culprit:0:7} $subject; revert PR #$pr_number $pr_action at ${revert_sha:0:7}$claimhint"
  fi
fi
decided
