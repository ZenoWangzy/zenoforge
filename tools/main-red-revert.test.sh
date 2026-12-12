#!/usr/bin/env bash
set -euo pipefail
# tools/main-red-revert.sh against a local bare origin and a fake gh that prints a fixture run list; no network.
# shellcheck disable=SC1091 # test-env.sh is repo-relative
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/engine/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
script=$here/main-red-revert.sh
tmp=$(mktemp -d "${TMPDIR:-/tmp}/main-red-revert-test.XXXXXX") # test-env removes its TMPDIR on exit
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
if [[ "$1" == api ]]; then
  [[ "${COMMIT_AUTHOR_API_FAIL:-0}" != 1 ]] || exit 1
  case "$2" in
    repos/*/commits/*/pulls) exit 0 ;;
    repos/*/commits/*) printf '%s\n' "$COMMIT_AUTHOR_LOGIN"; exit 0 ;;
  esac
fi
if [[ "$1 $2" == "issue list" ]]; then
  search=''
  while (($#)); do
    case $1 in
      --search) search=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  jq --arg search "$search" '[.[] | select((.title + " " + .body) | contains($search))]' "$ISSUES_JSON"
  exit 0
fi
if [[ "$1 $2" == "issue create" ]]; then
  title='' body='' assignee='' labels=()
  while (($#)); do
    case $1 in
      --title) title=$2; shift 2 ;;
      --body) body=$2; shift 2 ;;
      --label) labels+=("$2"); shift 2 ;;
      --assignee) assignee=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  number=$(jq 'length + 1' "$ISSUES_JSON")
  label_json=$(printf '%s\n' "${labels[@]}" | jq -Rsc 'split("\n")[:-1]')
  assignee_json=$(jq -cn --arg assignee "$assignee" 'if $assignee == "" then [] else [$assignee] end')
  item=$(jq -cn --argjson number "$number" --arg title "$title" --arg body "$body" --argjson labels "$label_json" --argjson assignees "$assignee_json" \
    '{number:$number,title:$title,body:$body,labels:$labels,assignees:$assignees}')
  jq --argjson item "$item" '. + [$item]' "$ISSUES_JSON" >"$ISSUES_JSON.next"
  mv -- "$ISSUES_JSON.next" "$ISSUES_JSON"
  printf 'https://github.com/test/zenoforge/issues/%s\n' "$number"
  exit 0
fi
if [[ "$1 $2" == "issue edit" ]]; then
  number=$3; shift 3
  body='' body_file='' assignee='' labels=()
  while (($#)); do
    case $1 in
      -R|--repo) shift 2 ;;
      --body) body=$2; shift 2 ;;
      --body-file) body_file=$2; shift 2 ;;
      --add-label) labels+=("$2"); shift 2 ;;
      --add-assignee) assignee=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  [[ -z "$body_file" ]] || body=$(<"$body_file")
  label_json=$(printf '%s\n' "${labels[@]}" | jq -Rsc 'split("\n")[:-1]')
  jq --argjson number "$number" --arg body "$body" --arg assignee "$assignee" --argjson labels "$label_json" \
    'map(if .number == $number then .body=(if $body == "" then (.body // "") else $body end) | .labels=((.labels // []) + $labels | unique) | .assignees=((.assignees // []) + (if $assignee == "" then [] else [$assignee] end) | unique) else . end)' \
    "$ISSUES_JSON" >"$ISSUES_JSON.next"
  mv -- "$ISSUES_JSON.next" "$ISSUES_JSON"
  exit 0
fi
if [[ "$1 $2" == "issue view" ]]; then
  number=$3
  if [[ " $* " == *" --json state,body "* ]]; then
    jq -c --argjson number "$number" '[.[] | select(.number == $number)][0] // {state:"OPEN",body:""} | {state:(.state // "OPEN"),body:(.body // "")}' "$ISSUES_JSON"
  else
    jq -r --argjson number "$number" '[.[] | select(.number == $number)][0].state // "OPEN"' "$ISSUES_JSON"
  fi
  exit 0
fi
if [[ "$1 $2" == "issue reopen" ]]; then
  number=$3
  jq --argjson number "$number" 'map(if .number == $number then .state="OPEN" else . end)' \
    "$ISSUES_JSON" >"$ISSUES_JSON.next"
  mv -- "$ISSUES_JSON.next" "$ISSUES_JSON"
  exit 0
fi
if [[ "$1 $2" == "issue comment" ]]; then
  body_file=''
  previous=''
  for arg in "$@"; do
    [[ "$previous" != --body-file ]] || body_file="$arg"
    previous="$arg"
  done
  [[ -z "$body_file" ]] || cat "$body_file" >> "$ISSUE_COMMENTS"
  exit 0
fi
if [[ "$1 $2" == "pr list" ]]; then # head lookups use a number fixture; culprit searches use PR JSON
  is_head_lookup=0
  for arg in "$@"; do [[ $arg != --head ]] || is_head_lookup=1; done
  if ((is_head_lookup)); then
    if [[ -f $PR_FIXTURE ]]; then cat "$PR_FIXTURE"; fi
  elif [[ -f $PR_CLAIM_FIXTURE ]]; then
    cat "$PR_CLAIM_FIXTURE"
  fi
  exit 0
fi
if [[ "$1 $2" == "pr edit" ]]; then
  number=$3; shift 3
  body_file=''
  while (($#)); do
    case $1 in
      -R) shift 2 ;;
      --body-file) body_file=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  body=$(<"$body_file")
  jq --arg number "$number" --arg body "$body" 'if .number == $number then .body=$body else . end' \
    "$PR_CREATED" >"$PR_CREATED.next"
  mv -- "$PR_CREATED.next" "$PR_CREATED"
  exit 0
fi
if [[ "$1 $2" == "pr view" ]]; then
  jq -r '.body // ""' "$PR_CREATED"
  exit 0
fi
if [[ "$1 $2" == "pr create" ]]; then
  title='' base='' head='' body_file=''
  while (($#)); do
    case $1 in
      --title) title=$2; shift 2 ;;
      --base) base=$2; shift 2 ;;
      --head) head=$2; shift 2 ;;
      --body-file) body_file=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  number=${PR_NUMBER:-77}
  body=$(<"$body_file")
  jq -cn --arg number "$number" --arg title "$title" --arg base "$base" --arg head "$head" --arg body "$body" \
    '{number:$number,title:$title,base:$base,head:$head,body:$body}' > "$PR_CREATED"
  printf '%s\n' "$number" > "$PR_FIXTURE"
  jq -cn --argjson number "$number" --arg head "$head" '[{number:$number,headRefName:$head}]' > "$PR_CLAIM_FIXTURE"
  printf 'https://github.com/test/zenoforge/pull/%s\n' "$number"
  exit 0
fi
if [[ "$1 $2" == "run view" ]]; then
  run_id=$3 want_json=0
  for arg in "$@"; do [[ $arg != --json ]] || want_json=1; done
  if ((want_json)); then
    jq --argjson id "$run_id" '[.[] | select(.databaseId == $id)][0] | {url,headSha,status,conclusion,attempt,name,jobs}' "$RUNS_JSON"
    [[ ${LOG_FAILED_FAIL_AFTER_JSON:-0} != 1 ]] || : >"$RUN_FAIL_LOG_ONCE"
  elif [[ -e $RUN_FAIL_LOG_ONCE ]]; then
    rm -f "$RUN_FAIL_LOG_ONCE"
    exit 1
  elif [[ -f $RUN_LOGS/$run_id ]]; then
    cat "$RUN_LOGS/$run_id"
  fi
  exit 0
fi
if [[ "$1 $2" == "run rerun" ]]; then
  printf 'run rerun %s\n' "$3" >>"$RERUN_LOG"
  if [[ " $* " == *" --failed "* && -n ${RERUN_OUTCOME:-} ]]; then # the failed-job rerun finishes at once with RERUN_OUTCOME
    jq --argjson id "$3" --arg cc "$RERUN_OUTCOME" \
      'map(if .databaseId == $id and .conclusion == "failure" then .attempt += 1 | .status = "completed" | .conclusion = $cc else . end)' \
      "$RUNS_JSON" >"$RUNS_JSON.next"
    mv -- "$RUNS_JSON.next" "$RUNS_JSON"
  fi
  exit 0
fi
if [[ "$1 $2" == "workflow run" ]]; then
  shift 2
  workflow=$1
  shift
  ref=''
  while (($#)); do
    case $1 in
      --ref) ref=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  printf '%s %s\n' "$workflow" "$ref" >>"$DISPATCH_LOG"
  sha=${ref#zf-verdict/}
  run_id=$(jq 'length + 99' "$VERDICT_RUNS_JSON")
  jq --arg sha "$sha" --arg ref "$ref" --arg workflow "$workflow" --argjson run_id "$run_id" \
    '. + [{headSha:$sha,headBranch:$ref,status:"queued",conclusion:null,name:$workflow,databaseId:$run_id,attempt:1,createdAt:("2026-12-03T00:00:" + (($run_id % 60) | tostring) + "Z")}]' \
    "$VERDICT_RUNS_JSON" >"$VERDICT_RUNS_JSON.next"
  mv -- "$VERDICT_RUNS_JSON.next" "$VERDICT_RUNS_JSON"
  exit 0
fi
if [[ "$1 $2" == "run list" ]]; then
  ref='' workflow=''
  while (($#)); do
    case $1 in
      --branch) ref=$2; shift 2 ;;
      --workflow) workflow=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  printf '%s %s\n' "$workflow" "$ref" >> "$RUN_LIST_LOG"
  if [[ $ref == zf-verdict/* ]]; then
    jq --arg workflow "$workflow" '[.[] | select(.name == $workflow)]' "$VERDICT_RUNS_JSON"
  else
    jq --arg workflow "$workflow" '[.[] | select(.name == $workflow)]' "$RUNS_JSON"
  fi
  exit 0
fi
echo "fake gh: unexpected $*" >&2
exit 1
GH
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"
failures=0

case_dir() { # <name>: fresh bare origin and a clone to run the script in
  local d=$tmp/$1
  mkdir -p "$d"
  git init -q --bare "$d/origin.git"
  git clone -q "$d/origin.git" "$d/work" 2>/dev/null
  git -C "$d/work" checkout -q -B main
  mkdir -p "$d/logs"
  bare=$d/origin.git work=$d/work
  export RUNS_JSON=$d/runs.json VERDICT_RUNS_JSON=$d/verdict-runs.json DISPATCH_LOG=$d/dispatch.log RUN_LIST_LOG=$d/run-list.log RUN_WORKFLOW=engine-tests RUN_LOGS=$d/logs RUN_FAIL_LOG_ONCE=$d/fail-log-once RERUN_LOG=$d/reruns.log PR_FIXTURE=$d/pr.txt PR_CLAIM_FIXTURE=$d/pr-claim.txt PR_CREATED=$d/pr-created.json ISSUES_JSON=$d/issues.json ISSUE_COMMENTS=$d/issue-comments ZF_MAIN_RED_REVERT_HOME=$d/home ZF_ALERTS_FILE=$d/alerts.log
  export HAND_PRIORITY_STATE=$d/hand-priority.json COMMIT_AUTHOR_LOGIN=factory-bot COMMIT_AUTHOR_API_FAIL=0 RERUN_OUTCOME=failure
  jq '.teammate_pr_authors=["teammate-a"]' "$here/../engine/state/hand-priority.json" >"$HAND_PRIORITY_STATE"
  : >"$RERUN_LOG"
  : >"$DISPATCH_LOG"
  : >"$RUN_LIST_LOG"
  printf '[]\n' >"$VERDICT_RUNS_JSON"
  printf '[]\n' >"$ISSUES_JSON"
  : >"$ISSUE_COMMENTS"
}
put() { # <file> <content> <subject> -> pushes one commit to origin main, prints its sha
  printf '%s\n' "$2" >"$work/$1"
  git -C "$work" add -A
  if (($# >= 4)); then git -C "$work" commit -q -m "$3" -m "$4"; else git -C "$work" commit -q -m "$3"; fi
  git -C "$work" push -q origin HEAD:main
  git -C "$work" rev-parse HEAD
}
runs() { # <sha:status:conclusion:id:attempt>..., oldest first; written newest first, as gh prints them
  local items=() a sha st cc id attempt i=0
  for a in "$@"; do
    IFS=: read -r sha st cc id attempt <<<"$a"
    attempt=${attempt:-1}
    i=$((i + 1))
    items=("$(jq -cn --arg sha "$sha" --arg status "$st" --arg conclusion "$cc" --argjson id "$id" --argjson attempt "$attempt" \
      --arg url "https://github.com/test/zenoforge/actions/runs/$id" --arg name "$RUN_WORKFLOW" \
      --arg created_at "2026-11-19T00:00:$(printf %02d "$i")Z" \
      '{headSha:$sha,status:$status,conclusion:$conclusion,databaseId:$id,attempt:$attempt,createdAt:$created_at,url:$url,name:$name,jobs:(if $conclusion == "failure" then [{name:($name + " / fixture"),conclusion:"failure"}] else [] end)}')" "${items[@]}")
    if [[ $cc == failure ]]; then printf 'FAIL engine/mac-autopilot/main-red-bisect.test.sh rc=1\n' >"$RUN_LOGS/$id"; fi
  done
  printf '%s\n' "${items[@]}" | jq -s . >"$RUNS_JSON"
}
failed_files() {
  local id=$1
  shift
  printf 'FAIL %s rc=1\n' "$@" >"$RUN_LOGS/$id"
}
complete_verdicts() {
  local conclusion=$1 id
  shift
  while IFS= read -r id; do failed_files "$id" "$@"; done < <(
    jq -r --arg cc "$conclusion" '.[] | select(.status == "queued" and $cc == "failure") | .databaseId' "$VERDICT_RUNS_JSON")
  jq --arg cc "$conclusion" 'map(if .status == "queued" then .status = "completed" | .conclusion = $cc else . end)' \
    "$VERDICT_RUNS_JSON" >"$VERDICT_RUNS_JSON.next"
  mv -- "$VERDICT_RUNS_JSON.next" "$VERDICT_RUNS_JSON"
}
run() { # [script args] -> out, rc; a tick that requests a failed-job rerun is followed by one tick that decides
  local first
  rc=0; out=$(cd "$work" && bash "$script" --repo test/zenoforge "$@" 2>&1) || rc=$?
  if [[ $out == *"rerunning the failed jobs of run"* ]]; then
    first=$out
    rc=0; out=$(cd "$work" && bash "$script" --repo test/zenoforge "$@" 2>&1) || rc=$?
    out=$first$'\n'$out
  fi
}
run_push_failure() {
  local fake_bin=${work%/work}/bin
  mkdir -p "$fake_bin"
  export REAL_GIT PUSH_ATTEMPTS PUSH_SLEEPS PUSH_FAILURES PUSH_ERROR
  REAL_GIT=$(command -v git)
  PUSH_ATTEMPTS=${work%/work}/push-attempts PUSH_SLEEPS=${work%/work}/push-sleeps
  PUSH_FAILURES=$1 PUSH_ERROR=$2
  : >"$PUSH_ATTEMPTS"
  : >"$PUSH_SLEEPS"
  cat >"$fake_bin/git" <<'GIT'
#!/usr/bin/env bash
if [[ ${1:-} == -C && ${3:-} == push ]]; then
  printf 'push\n' >>"$PUSH_ATTEMPTS"
  if (( $(wc -l <"$PUSH_ATTEMPTS") <= PUSH_FAILURES )); then
    printf '%s\n' "$PUSH_ERROR" >&2
    exit 1
  fi
fi
exec "$REAL_GIT" "$@"
GIT
  cat >"$fake_bin/sleep" <<'SLEEP'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$PUSH_SLEEPS"
SLEEP
  chmod +x "$fake_bin/git" "$fake_bin/sleep"
  PATH="$fake_bin:$PATH" run
}
revert_ref() { git -C "$bare" for-each-ref --format='%(refname:short)' 'refs/heads/agent/main-red-revert-*' | head -1; }
origin_file_is() { local ref; ref="$(revert_ref)"; [[ -n "$ref" && $(git -C "$bare" show "$ref:$1") == "$2" ]]; }
origin_file_absent() { local ref; ref="$(revert_ref)"; [[ -n "$ref" ]] && ! git -C "$bare" cat-file -e "$ref:$1" 2>/dev/null; }
head_is() { [[ $(git -C "$bare" rev-parse main) == "$1" ]]; }
alert_has() { [[ -f $ZF_ALERTS_FILE ]] && grep -q " $1 " "$ZF_ALERTS_FILE"; }
no_conflict_alert() { ! alert_has MAIN-RED-REVERT-CONFLICT; }
no_alerts() { [[ ! -f $ZF_ALERTS_FILE ]]; }
no_revert_branch() { [[ -z "$(revert_ref)" ]]; }
no_flaky() { [[ ! -s $ZF_MAIN_RED_REVERT_HOME/main-red-revert.flaky ]]; }
subject_is() { local ref; ref="$(revert_ref)"; [[ -n "$ref" && $(git -C "$bare" log -1 --format=%s "$ref") == "$1" ]]; }
pr_created_for_main() { jq -e --arg head "$(revert_ref)" --arg body_marker '## prior-art' '.base == "main" and .head == $head and (.body | contains($body_marker))' "$PR_CREATED" >/dev/null 2>&1; }
pr_body_has_failure_context() { jq -e '.body | contains("Failed run: #2") and contains("Failed job or suite: engine/mac-autopilot/main-red-bisect.test.sh") and contains("Failing log line: FAIL engine/mac-autopilot/main-red-bisect.test.sh rc=1")' "$PR_CREATED" >/dev/null 2>&1; }
alert_count_is() { [[ $(wc -l <"$ZF_ALERTS_FILE") -eq $1 ]]; }
rerun_count_is() { [[ $(grep -Fxc "run rerun $1" "$RERUN_LOG" || true) -eq $2 ]]; }
not_decided() { [[ ! -f $ZF_MAIN_RED_REVERT_HOME/main-red-revert.last ]] || ! grep -Fxq "$1" "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.last"; }
issue_count_is() { [[ $(jq 'length' "$ISSUES_JSON") -eq $1 ]]; }
issue_has_label() { jq -e --arg label "$1" 'any(.[]; any(.labels[]?; . == $label))' "$ISSUES_JSON" >/dev/null; }
issue_body_contains() { jq -e --arg expected "$1" 'any(.[]; .body | contains($expected))' "$ISSUES_JSON" >/dev/null; }
issue_comments_contains() { grep -Fq "$1" "$ISSUE_COMMENTS"; }
issue_comments_missing() { ! grep -Fq "$1" "$ISSUE_COMMENTS"; }
issue_lacks_label() { ! jq -e --arg label "$1" 'any(.[]; any(.labels[]?; . == $label))' "$ISSUES_JSON" >/dev/null; }
dispatch_count_is() { [[ $(grep -Fxc "$1" "$DISPATCH_LOG" || true) -eq $2 ]]; }
verdict_ref_exists() { git -C "$bare" show-ref --verify --quiet "refs/heads/zf-verdict/$1"; }
verdict_ref_absent() { ! git -C "$bare" show-ref --verify --quiet "refs/heads/zf-verdict/$1"; }
issue_has_assignee() { jq -e --arg assignee "$1" 'any(.[]; any(.assignees[]?; . == $assignee))' "$ISSUES_JSON" >/dev/null; }
dry_left_nothing() { [[ ! -e $ZF_MAIN_RED_REVERT_HOME/main-red-revert.last ]] && no_alerts; }
exit_is() { [[ $rc -eq $1 ]]; }
no_output() { ! grep -q "$1" <<<"$out"; }
check() { # <name> <command...>
  local name=$1; shift
  if "$@"; then echo "ok - $name"; else echo "not ok - $name"; while IFS= read -r l; do echo "    $l"; done <<<"$out"; failures=$((failures + 1)); fi
}

case_dir a
g=$(put a.txt good green); b=$(put a.txt bad "break the build")
runs "$g:completed:success:1" "$b:completed:failure:2"
run
check "(a) exit 0" exit_is 0
check "(a) revert PR has the green content" origin_file_is a.txt good
check "(a) revert commit has the Revert subject" subject_is 'Revert "break the build"'
check "(a) alert MAIN-CI-AUTO-REVERT written" alert_has MAIN-CI-AUTO-REVERT
check "(a) main remains red until the PR is merged" head_is "$b"
check "(a) PR uses main and includes prior art" pr_created_for_main
check "(a) PR body names the failed run, job and log line" pr_body_has_failure_context

case_dir cli
RUN_WORKFLOW=cli-tests
g=$(put a.txt good green); candidate=$(put notes.txt docs "candidate with no run"); b=$(put a.txt bad "break the CLI tests")
runs "$g:completed:success:1" "$b:completed:failure:3"
failed_files 3 tools/cli.test.sh
run --workflow cli-tests
check "(cli) searches main history with cli-tests" grep -Fqx 'cli-tests main' "$RUN_LIST_LOG"
check "(cli) searches candidate verdicts with cli-tests" grep -Fqx "cli-tests zf-verdict/$candidate" "$RUN_LIST_LOG"
check "(cli) dispatches the candidate verdict with cli-tests" dispatch_count_is "cli-tests zf-verdict/$candidate" 1
check "(cli) does not dispatch an engine-tests verdict" test "$(wc -l < "$DISPATCH_LOG")" -eq 1

# (b) two red commits: the older failed run is the culprit, the newer commit stays
case_dir b
g=$(put a.txt good green); b1=$(put a.txt bad "break a"); b2=$(put b.txt bad "break b")
runs "$g:completed:success:1" "$b1:completed:failure:2" "$b2:completed:failure:3"
failed_files 2 engine/first.test.sh
failed_files 3 engine/first.test.sh engine/second.test.sh
run
check "(b) exit 0" exit_is 0
check "(b) older red commit reverted" origin_file_is a.txt good
check "(b) newer red commit kept" origin_file_is b.txt bad

# (c) a cancelled parent run is rerun once and attribution waits for its verdict
case_dir c
g=$(put a.txt good green); put notes.txt docs "run cancelled before merged PR" >/dev/null
m=$(put events.txt merged 'Merge pull request #2342 from test/factory-events')
b=$(put a.txt bad "post-merge red")
runs "$g:completed:success:1" "$m:completed:cancelled:3:1" "$b:completed:failure:4"
run
check "(c) exit 0" exit_is 0
check "(c) asks GitHub once to rerun the cancelled parent run" rerun_count_is 3 1
check "(c) logs one MAIN-RED-RERUN line naming the run and commit" test "$(grep -Fc "MAIN-RED-RERUN test/zenoforge main run 3 commit $m" <<<"$out" || true)" -eq 1
check "(c) records the rerun run ID and attempt" grep -Fxq '3 1' "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.reruns"
check "(c) leaves the red SHA undecided" not_decided "$b"
run
check "(c) ignores the original cancelled attempt after requesting its rerun" no_output MAIN-RED-NO-CULPRIT
check "(c) does not request a second rerun for the original attempt" rerun_count_is 3 1
check "(c) keeps the red SHA undecided while waiting for a new attempt" not_decided "$b"
runs "$g:completed:success:1" "$m:in_progress::3:2" "$b:completed:failure:4"
run
check "(c) does not request a second rerun while it is in progress" rerun_count_is 3 1
check "(c) still leaves the red SHA undecided while waiting" not_decided "$b"
check "(c) waits without reporting no culprit" no_output MAIN-RED-NO-CULPRIT
runs "$g:completed:success:1" "$m:completed:success:3:2" "$b:completed:failure:4"
run
check "(c) attributes the red commit after the parent rerun passes" origin_file_is a.txt good
check "(c) writes the automatic revert alert" alert_has MAIN-CI-AUTO-REVERT

case_dir cb
g=$(put a.txt good green); candidate=$(put a.txt bad "cancelled candidate"); b=$(put b.txt latest "red main")
runs "$g:completed:success:1" "$candidate:completed:cancelled:2:1" "$b:completed:failure:3"
run
check "(cb) requests the cancelled candidate rerun" rerun_count_is 2 1
check "(cb) does not decide the red head before the rerun" not_decided "$b"
runs "$g:completed:success:1" "$candidate:completed:failure:2:2" "$b:completed:failure:3"
failed_files 2 engine/candidate.test.sh
failed_files 3 engine/candidate.test.sh engine/latest.test.sh
run
check "(cb) reverts the candidate when its parent is green" origin_file_is a.txt good
check "(cb) keeps the later red commit" origin_file_is b.txt latest

case_dir cc
g=$(put a.txt good green); candidate=$(put notes.txt cancelled "cancelled candidate"); b=$(put b.txt red "red main")
runs "$g:completed:success:1" "$candidate:completed:cancelled:2:1" "$b:completed:failure:3"
run
runs "$g:completed:success:1" "$candidate:completed:cancelled:2:2" "$b:completed:failure:3"
run
check "(cc) keeps MAIN-RED-NO-CULPRIT after the rerun is cancelled again" grep -Fq "MAIN-RED-NO-CULPRIT test/zenoforge main red run $b was not reverted: commit ${candidate:0:7} has no usable completed run (completed cancelled)" <<<"$out"
check "(cc) decides the red SHA after the rerun is cancelled again" grep -Fxq "$b" "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.last"
check "(cc) does not request a third attempt" rerun_count_is 2 1

case_dir cd
parent=$(put a.txt common "red parent")
candidate=$(put notes.txt cancelled "cancelled candidate")
for ((i = 1; i <= 29; i++)); do put "filler-$i.txt" filler "filler $i" >/dev/null; done
b=$(put b.txt new "red descendant")
runs "$parent:completed:failure:1" "$candidate:completed:cancelled:2:1" "$b:completed:failure:3"
failed_files 1 engine/common.test.sh
failed_files 3 engine/common.test.sh
run
check "(cd) requests the cancelled candidate rerun" rerun_count_is 2 1
runs "$parent:completed:failure:1" "$candidate:completed:failure:2:2" "$b:completed:failure:3"
failed_files 1 engine/common.test.sh
failed_files 2 engine/common.test.sh
failed_files 3 engine/common.test.sh engine/new.test.sh
run
for ((i = 1; i <= 29; i++)); do
  complete_verdicts failure engine/common.test.sh
  run
done
check "(cd) dispatches at most one verdict for each missing parent" test "$(wc -l <"$DISPATCH_LOG")" -eq 29
check "(cd) keeps scanning when the rerun is red under a red parent" origin_file_absent b.txt
check "(cd) reverts the later commit that added a failing file" subject_is 'Revert "red descendant"'

# (j) a candidate run still in progress: nothing decided; once it completes, the next run reverts the culprit
case_dir j
g=$(put a.txt good green); n=$(put notes.txt docs "docs only"); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$n:in_progress::2" "$b:completed:failure:3"
run
check "(j) first run exit 0" exit_is 0
check "(j) nothing pushed while waiting" head_is "$b"
check "(j) no alert and no state while waiting" dry_left_nothing
runs "$g:completed:success:1" "$n:completed:success:2" "$b:completed:failure:3"
run
check "(j) second run exit 0" exit_is 0
check "(j) culprit reverted after the run completed" origin_file_is a.txt good
check "(j) alert MAIN-CI-AUTO-REVERT written" alert_has MAIN-CI-AUTO-REVERT

# (d) HEAD run still in progress: nothing happens
case_dir d
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:in_progress::2"
run
check "(d) exit 0" exit_is 0
check "(d) nothing pushed" head_is "$b"
check "(d) no alert" no_alerts

# (e) the culprit is itself a revert: nothing pushed
case_dir e
g=$(put a.txt good green); r=$(put a.txt bad 'Revert "earlier change"')
runs "$g:completed:success:1" "$r:completed:failure:2"
run
check "(e) nothing pushed" head_is "$r"
check "(e) alert MAIN-RED-NO-CULPRIT written" alert_has MAIN-RED-NO-CULPRIT

# (f) the revert conflicts with a later failed commit: nothing pushed, conflict alert
case_dir f
g=$(put a.txt good green); b=$(put a.txt bad "break"); c=$(put a.txt later "touch again")
runs "$g:completed:success:1" "$b:completed:failure:2" "$c:completed:failure:3"
failed_files 2 engine/break.test.sh
failed_files 3 engine/break.test.sh engine/later.test.sh
run
check "(f) nothing pushed" head_is "$c"
check "(f) alert MAIN-RED-REVERT-CONFLICT written" alert_has MAIN-RED-REVERT-CONFLICT
check "(f) one recovery issue created" issue_count_is 1
check "(f) recovery issue has bug label" issue_has_label bug
check "(f) recovery issue has ready-for-agent label" issue_has_label ready-for-agent
check "(f) recovery issue has auto-filed label" issue_has_label auto-filed
check "(f) recovery issue names culprit SHA" issue_body_contains "Culprit SHA: $b"
check "(f) recovery issue names failed workflow" issue_body_contains "Failed workflow: engine-tests"
check "(f) recovery issue names failed run" issue_body_contains "Failed run: 2"
check "(f) recovery issue names current main SHA" issue_body_contains "Current main SHA: $c"
check "(f) recovery issue names conflicting path" issue_body_contains '  - a.txt'
check "(f) conflict alert records the validated failure context" grep -Fq 'failed check engine-tests; run https://github.com/test/zenoforge/actions/runs/2; failed job/suite engine/break.test.sh' "$ZF_ALERTS_FILE"
run
check "(f) second run does not create a duplicate" issue_count_is 1
: >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.last"
run
check "(f) issue lookup prevents duplicates after decision state is lost" issue_count_is 1

# (g) a second run on the same red HEAD does nothing
case_dir g
g=$(put a.txt good green); put notes.txt docs "docs only" >/dev/null; b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
run
check "(g) leaves the red SHA undecided while its parent verdict is queued" not_decided "$b"
complete_verdicts success
run; run
check "(g) second run says already decided" grep -q 'already decided' <<<"$out"
check "(g) only one alert written for the two runs" alert_count_is 1

# (h) dry run prints the decision and changes nothing
case_dir h
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
run --dry-run
check "(h) prints the failed-job rerun it would request before any revert" grep -Fxq "WOULD-RERUN-FAILED 2 ${b:0:7}" <<<"$out"
check "(h) nothing pushed" head_is "$b"
check "(h) no state file, no alert" dry_left_nothing

# (i) stop file present: exit 0, nothing happens
case_dir i
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
mkdir -p "$ZF_MAIN_RED_REVERT_HOME"; touch "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.stop"
run
check "(i) exit 0" exit_is 0
check "(i) nothing pushed" head_is "$b"
check "(i) no alert" no_alerts

# (k) a fresh claim on the culprit: alert names the claimer, nothing pushed, state written
case_dir k
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
mkdir -p "$ZF_MAIN_RED_REVERT_HOME"; echo "${b:0:7} alice $(date +%s)" >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run
check "(k) exit 0" exit_is 0
check "(k) nothing pushed" head_is "$b"
check "(k) alert MAIN-RED-FIX-IN-PROGRESS names the claimer" grep -q 'MAIN-RED-FIX-IN-PROGRESS .*being fixed by alice' "$ZF_ALERTS_FILE"
check "(k) hold is not a decision: no decision record" test ! -e "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.last"
check "(k) hold alert recorded for this hold" test -s "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold-alerted"

run
check "(k2) a second pass under the hold repeats no alert" alert_count_is 1
echo "${b:0:7} alice $(($(date +%s) - 10800))" >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run
check "(k2) exit 0" exit_is 0
check "(k2) expired claim on the same red head: culprit reverted" origin_file_is a.txt good
check "(k2) alert MAIN-CI-AUTO-REVERT written" alert_has MAIN-CI-AUTO-REVERT

case_dir k3
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
mkdir -p "$ZF_MAIN_RED_REVERT_HOME"; echo "${b:0:7} alice $(date +%s)" >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run
rm -f "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run
check "(k3) released claim on the same red head: culprit reverted" origin_file_is a.txt good

# (l) an expired claim (3 h old): reverted as before
case_dir l
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
mkdir -p "$ZF_MAIN_RED_REVERT_HOME"; echo "${b:0:7} alice $(($(date +%s) - 10800))" >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run
check "(l) exit 0" exit_is 0
check "(l) expired claim: culprit reverted" origin_file_is a.txt good
check "(l) alert MAIN-CI-AUTO-REVERT written" alert_has MAIN-CI-AUTO-REVERT

# (m) a fresh claim for another sha: culprit reverted
case_dir m
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
mkdir -p "$ZF_MAIN_RED_REVERT_HOME"; echo "${g:0:7} dave $(date +%s)" >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run
check "(m) exit 0" exit_is 0
check "(m) claim for another sha: culprit reverted" origin_file_is a.txt good

# (n) an open PR found by the search holds the culprit
case_dir n
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
jq -cn --argjson number 42 --arg head 'agent/fix-42' '[{number:$number,headRefName:$head}]' >"$PR_CLAIM_FIXTURE"
run
check "(n) exit 0" exit_is 0
check "(n) nothing pushed" head_is "$b"
check "(n) alert names PR #42" grep -q 'being fixed by PR #42' "$ZF_ALERTS_FILE"

# (o) dry run with a fresh claim prints WOULD-HOLD and changes nothing
case_dir o
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
mkdir -p "$ZF_MAIN_RED_REVERT_HOME"; echo "${b:0:7} alice $(date +%s)" >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run --dry-run
check "(o) prints WOULD-HOLD with the culprit and claimer" grep -q "^WOULD-HOLD $b alice\$" <<<"$out"
check "(o) nothing pushed" head_is "$b"
check "(o) no state file, no alert" dry_left_nothing

# (p) malformed claim lines (two fields, non-numeric epoch) are ignored, no crash
case_dir p
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
mkdir -p "$ZF_MAIN_RED_REVERT_HOME"; printf '%s\n' "${b:0:7} erin" "${b:0:7} erin soon" >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run
check "(p) exit 0" exit_is 0
check "(p) malformed claims ignored: culprit reverted" origin_file_is a.txt good

# (q) a fresh claim as the last line without a trailing newline still holds the culprit
case_dir q
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
mkdir -p "$ZF_MAIN_RED_REVERT_HOME"; printf '%s %s %s' "${b:0:7}" alice "$(date +%s)" >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run
check "(q) exit 0" exit_is 0
check "(q) nothing pushed" head_is "$b"
check "(q) alert MAIN-RED-FIX-IN-PROGRESS written" alert_has MAIN-RED-FIX-IN-PROGRESS

case_dir r
g=$(put a.txt good green); middle=$(put a.txt bad "break the build"); latest=$(put latest.txt newer "after red")
runs "$g:completed:success:1" "$middle:completed:failure:2" "$latest:in_progress::3"
failed_files 2 engine/middle.test.sh
run
check "(r) exit 0" exit_is 0
check "(r) reverts the completed red middle commit" origin_file_is a.txt good
check "(r) keeps the newer commit" origin_file_is latest.txt newer
check "(r) does not report main as not red" no_output 'main is not red'

case_dir s
g=$(put a.txt good green); first=$(put a.txt bad "break the build"); latest=$(put notes.txt note "later commit")
runs "$g:completed:success:1" "$first:completed:failure:2" "$latest:completed:failure:3"
failed_files 2 engine/same.test.sh
failed_files 3 engine/same.test.sh
run
check "(s) leaves main unchanged when the latest red run adds no failing files" head_is "$latest"
check "(s) writes the judged commit to the decision record" grep -Fxq "$latest" "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.last"

case_dir t
g=$(put a.txt good green); middle=$(put a.txt bad "break the build"); latest=$(put latest.txt newer "after red")
runs "$g:completed:success:1" "$middle:completed:failure:2" "$latest:in_progress::3"
failed_files 2 engine/middle.test.sh
mkdir -p "$ZF_MAIN_RED_REVERT_HOME"; echo "${middle:0:7} alice $(date +%s)" >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run
check "(t) does not revert a claimed middle commit" head_is "$latest"
check "(t) alerts for the claimed commit" grep -q "MAIN-RED-FIX-IN-PROGRESS .*culprit ${middle:0:7} .*alice" <<<"$out"
check "(t) a hold writes no decision record" test ! -e "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.last"
check "(t) writes one alert" alert_count_is 1

case_dir u
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
mkdir -p "$ZF_MAIN_RED_REVERT_HOME"; echo "${b:0:7} alice $(date +%s)" >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run; first=$out
run; out="$first"$'\n'"$out"
check "(u) same run verdict logs once" test "$(grep -Fxc "HEAD ${b:0:7} run: completed failure" <<<"$out" || true)" -eq 1
previous=$out
runs "$g:completed:success:1" "$b:completed:failure:3"
run; out="$previous"$'\n'"$out"
check "(u) changed run verdict logs again" test "$(grep -Fxc "HEAD ${b:0:7} run: completed failure" <<<"$out" || true)" -eq 2

case_dir v
for ((i = 1; i <= 30; i++)); do put "older-$i.txt" older "older $i" >/dev/null; done
parent=$(put a.txt bad "first red")
newest=$(put b.txt bad "new red file")
latest=$(put latest.txt new "pending after red")
runs "$parent:completed:failure:2" "$newest:completed:failure:3" "$latest:in_progress::4"
failed_files 2 engine/a.test.sh
failed_files 3 engine/a.test.sh engine/b.test.sh
run
check "(v) exit 0" exit_is 0
check "(v) reverts the newest red commit" subject_is 'Revert "new red file"'
check "(v) keeps the pending commit" origin_file_is latest.txt new
check "(v) removes the added failing file" origin_file_absent b.txt
check "(v) does not report no culprit" no_output MAIN-RED-NO-CULPRIT

case_dir w
green=$(put a.txt good green)
put first.txt first "unrun commit one" >/dev/null
put second.txt second "unrun commit two" >/dev/null
culprit=$(put a.txt bad "break after unrun commits")
runs "$green:completed:success:1" "$culprit:completed:failure:2"
failed_files 2 engine/failure.test.sh
run
check "(w) leaves the red SHA undecided while its parent verdict is queued" not_decided "$culprit"
complete_verdicts success
run
check "(w) exit 0" exit_is 0
check "(w) reverts the red commit after unrun commits" origin_file_is a.txt good
check "(w) reports an automatic revert" alert_has MAIN-CI-AUTO-REVERT
check "(w) does not report no culprit" no_output MAIN-RED-NO-CULPRIT

case_dir x
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
run_push_failure 2 'Connection timed out'
check "(x) exit 0" exit_is 0
check "(x) transient push failure is retried twice" test "$(wc -l <"$PUSH_ATTEMPTS")" -eq 3
check "(x) retry delays are one then two seconds" test "$(<"$PUSH_SLEEPS")" = $'1\n2'
check "(x) exactly two retry lines logged" test "$(grep -c 'git push: transient failure; retrying' <<<"$out" || :)" -eq 2
check "(x) logs the first retry" grep -Fq 'retrying after 1s backoff (attempt 2/3)' <<<"$out"
check "(x) logs the second retry" grep -Fq 'retrying after 2s backoff (attempt 3/3)' <<<"$out"
check "(x) revert lands after retries" origin_file_is a.txt good
check "(x) automatic revert alert written" alert_has MAIN-CI-AUTO-REVERT
check "(x) no conflict alert written" no_conflict_alert

case_dir y
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
run_push_failure 3 '! [rejected] HEAD -> main (non-fast-forward)'
check "(y) exit 0" exit_is 0
check "(y) non-fast-forward is attempted once" test "$(wc -l <"$PUSH_ATTEMPTS")" -eq 1
check "(y) no retry delay" test ! -s "$PUSH_SLEEPS"
check "(y) main is unchanged" head_is "$b"
check "(y) conflict alert written" alert_has MAIN-RED-REVERT-CONFLICT

case_dir z
g=$(put a.txt good green); b=$(put a.txt bad "break")
runs "$g:completed:success:1" "$b:completed:failure:2"
run_push_failure 3 'Connection timed out'
check "(z) exit 0" exit_is 0
check "(z) transient push stops after three attempts" test "$(wc -l <"$PUSH_ATTEMPTS")" -eq 3
check "(z) retry delays are one then two seconds" test "$(<"$PUSH_SLEEPS")" = $'1\n2'
check "(z) main is unchanged" head_is "$b"
check "(z) conflict alert written" alert_has MAIN-RED-REVERT-CONFLICT

case_dir aa
g=$(put green.txt good green)
mkdir -p "$work/engine"
suite_names=(credentials-model-policy.test.sh test-model-policy.sh)
for suite in "${suite_names[@]}"; do
  for i in $(seq 1 40); do echo "selectable suite $suite line $i"; done >"$work/engine/$suite"
done
git -C "$work" add engine
git -C "$work" commit -q -m 'Add model policy suites (#2056)'
git -C "$work" push -q origin HEAD:main
b=$(git -C "$work" rev-parse HEAD)
runs "$g:completed:success:1" "$b:completed:failure:2"
run
check "(aa) suite-adding culprit is reverted" origin_file_absent engine/credentials-model-policy.test.sh
check "(aa) second suite from the culprit is reverted" origin_file_absent engine/test-model-policy.sh
suite_fixture=$(dirname -- "$bare")/suite-set
mkdir -p "$suite_fixture/base/engine" "$suite_fixture/candidate/engine/publish-preflight"
for suite in "${suite_names[@]}"; do
  git -C "$bare" show "$b:engine/$suite" >"$suite_fixture/base/engine/$suite"
done
revert_target="$(revert_ref)"
revert_sha=$(git -C "$bare" rev-parse "$revert_target^")
revert_date=$(git -C "$bare" show -s --format=%cs "$revert_sha")
mkdir -p "$suite_fixture/candidate-without-retirement/engine"
legacy_rc=0
legacy_out=$(python3 -I "$here/../engine/publish-preflight/suite-set-check.py" \
  "$suite_fixture/base" "$suite_fixture/candidate-without-retirement" "$bare" "$revert_target" 2>&1) || legacy_rc=$?
echo "$legacy_out"
out=$legacy_out
check "(aa) no-retirement control reproduces the old suite-set failure" test "$legacy_rc" -eq 1
for suite in "${suite_names[@]}"; do
  check "(aa) no-retirement control loses $suite" grep -Fq "LOST baseline suite: $suite" <<<"$legacy_out"
done
git -C "$bare" show "$revert_target:engine/publish-preflight/retired-suites.txt" >"$suite_fixture/candidate/engine/publish-preflight/retired-suites.txt" 2>/dev/null \
  || : >"$suite_fixture/candidate/engine/publish-preflight/retired-suites.txt"
suite_rc=0
suite_out=$(python3 -I "$here/../engine/publish-preflight/suite-set-check.py" \
  "$suite_fixture/base" "$suite_fixture/candidate" "$bare" "$revert_target" 2>&1) || suite_rc=$?
echo "$suite_out"
out=$suite_out
check "(aa) suite-set-check passes after the automatic revert" test "$suite_rc" -eq 0
for suite in "${suite_names[@]}"; do
  check "(aa) $suite is retired" grep -Fq "retired baseline suite: $suite" <<<"$suite_out"
  check "(aa) $suite records the revert and redo" grep -Fq \
    "$suite reverted with #2056 by ${revert_sha:0:8} ($revert_date); returns with the redo" \
    "$suite_fixture/candidate/engine/publish-preflight/retired-suites.txt"
done
retirement_is_separate_commit() {
  [[ $(git -C "$bare" show -s --format=%s "$revert_target") == 'Retire suites removed by automatic revert' \
    && $(git -C "$bare" rev-parse "$revert_target^") == "$revert_sha" ]]
}
revert_has_no_retirement_path() { ! git -C "$bare" diff-tree --no-commit-id --name-only -r "$revert_sha" \
  | grep -q '^engine/publish-preflight/retired-suites.txt$'; }
check "(aa) retirement follows the revert in the same push" retirement_is_separate_commit
check "(aa) the revert commit remains limited to reverting the culprit" revert_has_no_retirement_path

case_dir ab
g=$(put a.txt good green); failed=$(put a.txt bad "break the build"); latest=$(put notes.txt cancelled "newer cancelled run")
runs "$g:completed:success:1" "$failed:completed:failure:2" "$latest:completed:cancelled:3"
failed_files 2 engine/first.test.sh
run
check "(ab) keeps the HEAD cancelled run log" grep -Fxq "HEAD ${latest:0:7} run: completed cancelled" <<<"$out"
check "(ab) decides from the newest non-cancelled completed run" grep -Fxq "NEWEST-COMPLETED ${failed:0:7} run: completed failure" <<<"$out"
check "(ab) reverts the failed ancestor" origin_file_is a.txt good
check "(ab) does not report main as not red" no_output 'main is not red'

case_dir ac
g=$(put a.txt good green); failed=$(put a.txt bad "break the build"); success=$(put notes.txt fixed "later successful run"); latest=$(put later.txt cancelled "newer cancelled run")
runs "$g:completed:success:1" "$failed:completed:failure:2" "$success:completed:success:3" "$latest:completed:cancelled:4"
run
check "(ac) decides from the newest non-cancelled completed run" grep -Fxq "NEWEST-COMPLETED ${success:0:7} run: completed success" <<<"$out"
check "(ac) reports main is not red after the successful run" grep -Fxq 'main is not red, nothing to do' <<<"$out"
check "(ac) leaves main unchanged" head_is "$latest"

case_dir ad
g=$(put a.txt good green); failed=$(put a.txt bad "break the build"); mkdir -p "$work/tools"; newer=$(put tools/main-red-revert.sh changed "newer fix in progress")
runs "$g:completed:success:1" "$failed:completed:failure:2" "$newer:in_progress::3"
failed_files 2 tools/main-red-revert.test.sh
run
check "(ad) waits when a pending newer commit changes the failing test source" grep -q "^MAIN-RED-WAIT-NEWER test/zenoforge main .*${newer:0:7}.*in_progress" <<<"$out"
check "(ad) keeps main unchanged while the newer run is pending" head_is "$newer"
check "(ad) leaves the red SHA undecided while waiting" not_decided "$failed"

case_dir ae
g=$(put a.txt good green); failed=$(put a.txt bad "break the build"); mkdir -p "$work/tools"; newer=$(put tools/main-red-revert.sh changed "newer fix cancelled")
runs "$g:completed:success:1" "$failed:completed:failure:2" "$newer:completed:cancelled:3"
failed_files 2 tools/main-red-revert.test.sh
mkdir -p "$ZF_MAIN_RED_REVERT_HOME"
for ((i = 1; i <= 35; i++)); do printf '%s 1\n' "$((100 + i))" >>"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.newer-reruns"; done
run
check "(ae) waits when a cancelled newer commit changes the failing test source" grep -q "^MAIN-RED-WAIT-NEWER test/zenoforge main .*${newer:0:7}.*completed cancelled" <<<"$out"
check "(ae) reruns the cancelled newer run" rerun_count_is 3 1
check "(ae) records the cancelled newer attempt" grep -Fxq '3 1' "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.newer-reruns"
check "(ae) bounds cancelled newer rerun state" test "$(wc -l <"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.newer-reruns")" -le 30
check "(ae) keeps main unchanged while the newer run is cancelled" head_is "$newer"
check "(ae) leaves the red SHA undecided while waiting" not_decided "$failed"
runs "$g:completed:success:1" "$failed:completed:failure:2" "$newer:completed:cancelled:3:2"
failed_files 2 tools/main-red-revert.test.sh
run
check "(ae) does not rerun a newer run cancelled after its one retry" rerun_count_is 3 1
check "(ae) keeps the red SHA undecided after the newer retry is cancelled" not_decided "$failed"

case_dir af
g=$(put a.txt good green); failed=$(put a.txt bad "break the build"); newer=$(put unrelated.txt changed "unrelated update")
runs "$g:completed:success:1" "$failed:completed:failure:2" "$newer:in_progress::3"
failed_files 2 tools/main-red-revert.test.sh
run
check "(af) attributes the red run when the pending commit changes no failing path or source" origin_file_is a.txt good
check "(af) keeps the unrelated newer commit" origin_file_is unrelated.txt changed
check "(af) reports no newer-run wait" no_output MAIN-RED-WAIT-NEWER

case_dir ag
g=$(put a.txt good green); failed=$(put a.txt bad "break the build"); mkdir -p "$work/engine/supervisor"; newer=$(put engine/supervisor/fix.sh changed "newer fix selected by a source glob")
runs "$g:completed:success:1" "$failed:completed:failure:2" "$newer:in_progress::3"
failed_files 2 engine/supervisor.test.sh
run
check "(ag) waits when a pending commit changes a mapped glob source" grep -q "^MAIN-RED-WAIT-NEWER test/zenoforge main .*${newer:0:7}.*in_progress" <<<"$out"
check "(ag) keeps main unchanged for a mapped glob source" head_is "$newer"
check "(ag) leaves the red SHA undecided for a mapped glob source" not_decided "$failed"

case_dir ah
g=$(put a.txt good green); failed=$(put a.txt bad "break the build"); mkdir -p "$work/tools"; newer=$(put tools/main-red-revert.sh changed "newer fix while failed paths are unavailable")
runs "$g:completed:success:1" "$failed:completed:failure:2" "$newer:completed:cancelled:3"
: >"$RUN_LOGS/2"
run
check "(ah) waits when newer paths may overlap but failed test paths are unavailable" grep -q "^MAIN-RED-WAIT-NEWER test/zenoforge main .*${newer:0:7}.*failed test paths unavailable" <<<"$out"
check "(ah) reruns the cancelled newer run while failed paths are unavailable" rerun_count_is 3 1
check "(ah) keeps main unchanged while failed test paths are unavailable" head_is "$newer"
check "(ah) leaves the red SHA undecided without failed test paths" not_decided "$failed"

case_dir ai
g=$(put a.txt good green); middle=$(put middle.txt broken "middle without a verdict"); latest=$(put latest.txt later "red descendant")
runs "$g:completed:success:1" "$latest:completed:failure:2"
failed_files 2 engine/latest.test.sh
run
check "(ai) attributes a red coalesced range by dispatching the exact missing candidate SHA" dispatch_count_is "engine-tests zf-verdict/$middle" 1
check "(ai) pushes the candidate SHA to its temporary ref" verdict_ref_exists "$middle"
check "(ai) leaves main unchanged while the dispatched run is queued" head_is "$latest"
check "(ai) leaves the red SHA undecided while waiting" not_decided "$latest"
run
check "(ai) waits for the queued verdict without dispatching twice" dispatch_count_is "engine-tests zf-verdict/$middle" 1
jq --arg sha "$middle" 'map(if .headSha == $sha then .status = "completed" | .conclusion = "success" | .databaseId = 90 else . end)' \
  "$VERDICT_RUNS_JSON" >"$VERDICT_RUNS_JSON.next"
mv -- "$VERDICT_RUNS_JSON.next" "$VERDICT_RUNS_JSON"
run
check "(ai) uses the dispatched success then reverts the later culprit" origin_file_absent latest.txt
check "(ai) keeps the missing middle candidate" origin_file_is middle.txt broken
check "(ai) revert subject names the culprit" subject_is 'Revert "red descendant"'
check "(ai) deletes the temporary verdict ref" verdict_ref_absent "$middle"
check "(ai) dispatches only once" dispatch_count_is "engine-tests zf-verdict/$middle" 1

case_dir aj
g=$(put a.txt good green); middle=$(put middle.txt broken "middle without a verdict"); latest=$(put latest.txt later "red descendant")
runs "$g:completed:success:1" "$latest:completed:failure:2"
failed_files 2 engine/latest.test.sh
run
complete_verdicts cancelled
run
check "(aj) redispatches once after a cancelled verdict run" dispatch_count_is "engine-tests zf-verdict/$middle" 2
complete_verdicts cancelled
run
check "(aj) caps verdict dispatches after one retry" dispatch_count_is "engine-tests zf-verdict/$middle" 2
check "(aj) records no culprit after both dispatches are cancelled" alert_has MAIN-RED-NO-CULPRIT
check "(aj) removes the temporary ref after the cap" verdict_ref_absent "$middle"
check "(aj) records the red decision after the cap" grep -Fxq "$latest" "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.last"

case_dir ak
g=$(put a.txt good green); middle=$(put middle.txt skipped "middle has no usable verdict"); latest=$(put latest.txt later "red descendant")
runs "$g:completed:success:1" "$middle:completed:skipped:2" "$latest:completed:failure:3"
failed_files 3 engine/latest.test.sh
run
check "(ak) dispatches a candidate with a completed but unusable run" dispatch_count_is "engine-tests zf-verdict/$middle" 1
check "(ak) leaves the red head unchanged while waiting for its verdict" head_is "$latest"
complete_verdicts success
run
check "(ak) uses the dispatched result to revert the later culprit" origin_file_absent latest.txt
check "(ak) keeps the candidate with the completed replacement verdict" origin_file_is middle.txt skipped
check "(ak) deletes the temporary ref after attribution" verdict_ref_absent "$middle"

case_dir al
g=$(put a.txt good green); teammate=$(put a.txt bad "teammate break")
runs "$g:completed:success:1" "$teammate:completed:failure:2"
failed_files 2 engine/failure.test.sh
printf '%s\n' 'not ok - expected green output but got a failure' >>"$RUN_LOGS/2"
COMMIT_AUTHOR_LOGIN=teammate-a
run
check "(al) leaves a teammate culprit on main" head_is "$teammate"
check "(al) alerts MAIN-RED-TEAMMATE" alert_has MAIN-RED-TEAMMATE
check "(al) opens one issue" issue_count_is 1
check "(al) issue names the full commit" issue_body_contains "$teammate"
check "(al) issue names the red workflow run" issue_body_contains 'workflow engine-tests, run #2'
check "(al) issue records the failing message" issue_body_contains 'not ok - expected green output but got a failure'
check "(al) issue is marked session-owned" issue_has_label session-owned
check "(al) issue is assigned to the teammate author" issue_has_assignee teammate-a

case_dir am
g=$(put a.txt good green); owner=$(put a.txt bad "owner break")
runs "$g:completed:success:1" "$owner:completed:failure:2"
failed_files 2 engine/failure.test.sh
printf '%s\n' 'not ok - owner failure detail' >>"$RUN_LOGS/2"
COMMIT_AUTHOR_LOGIN=test
title="Main-red teammate report: $owner"
jq -cn --arg title "$title" --arg body "$owner" \
  '[{number:77,title:$title,body:$body,labels:[],assignees:[]}]' >"$ISSUES_JSON"
run
check "(am) leaves the repository owner's culprit on main" head_is "$owner"
check "(am) updates the existing issue instead of creating another" issue_count_is 1
check "(am) refreshes the existing issue with current failure evidence" issue_body_contains 'not ok - owner failure detail'
check "(am) assigns the issue to the repository owner" issue_has_assignee test
check "(am) marks the owner issue session-owned" issue_has_label session-owned
check "(am) alerts MAIN-RED-TEAMMATE" alert_has MAIN-RED-TEAMMATE

case_dir an
g=$(put a.txt good green); factory=$(put a.txt bad "factory break")
runs "$g:completed:success:1" "$factory:completed:failure:2"
COMMIT_AUTHOR_LOGIN=factory-bot
run
check "(an) reverts a factory-authored culprit" origin_file_is a.txt good
check "(an) reports the current automatic revert" alert_has MAIN-CI-AUTO-REVERT
check "(an) new PR body records the failed check" jq -e --arg value 'Failed check: engine-tests' '.body | contains($value)' "$PR_CREATED"
check "(an) new PR body records the run URL" jq -e --arg value 'Run URL: https://github.com/test/zenoforge/actions/runs/2' '.body | contains($value)' "$PR_CREATED"
check "(an) new PR body records the failed suite" jq -e --arg value 'Failed job or suite: engine/mac-autopilot/main-red-bisect.test.sh' '.body | contains($value)' "$PR_CREATED"
check "(an) does not file a teammate issue" issue_count_is 0

case_dir ao
g=$(put a.txt good green); failed=$(put a.txt bad "factory break")
runs "$g:completed:success:1" "$failed:completed:failure:2"
COMMIT_AUTHOR_API_FAIL=1
run
check "(ao) keeps main unchanged while author lookup is unavailable" head_is "$failed"
check "(ao) leaves the red commit undecided while author lookup is unavailable" not_decided "$failed"
COMMIT_AUTHOR_API_FAIL=0
run
check "(ao) retries author lookup and reverts the factory culprit" origin_file_is a.txt good

case_dir ap
g=$(put a.txt good green); failed=$(put a.txt bad "break the build"); mkdir -p "$work/tools"; newer=$(put tools/main-red-revert.sh changed "newer fix queued")
runs "$g:completed:success:1" "$failed:completed:failure:2" "$newer:queued::3"
failed_files 2 tools/main-red-revert.test.sh
run
check "(ap) echoes the queued wait alert" grep -Fxq "MAIN-RED-WAIT-NEWER test/zenoforge main red run ${failed:0:7} may be fixed by newer commit ${newer:0:7} while its run is queued" <<<"$out"
check "(ap) writes the first queued wait alert" alert_count_is 1
run
check "(ap) echoes the repeated queued wait alert" grep -Fxq "MAIN-RED-WAIT-NEWER test/zenoforge main red run ${failed:0:7} may be fixed by newer commit ${newer:0:7} while its run is queued" <<<"$out"
check "(ap) writes one alert for two identical wait cycles" alert_count_is 1
runs "$g:completed:success:1" "$failed:completed:failure:2" "$newer:in_progress::3"
failed_files 2 tools/main-red-revert.test.sh
run
check "(ap) echoes the changed wait state" grep -Fxq "MAIN-RED-WAIT-NEWER test/zenoforge main red run ${failed:0:7} may be fixed by newer commit ${newer:0:7} while its run is in_progress" <<<"$out"
check "(ap) writes a second alert when the wait state changes" alert_count_is 2
check "(ap) records the changed wait state" grep -q 'MAIN-RED-WAIT-NEWER .* while its run is in_progress$' "$ZF_ALERTS_FILE"

case_dir aq
g=$(put a.txt good green); b=$(put a.txt bad "break the build")
runs "$g:completed:success:1" "$b:completed:failure:2"
unset ZF_ALERTS_FILE AGENT_HOME
run
check "(aq) defaults alerts beneath the configured state home" test -f "$ZF_MAIN_RED_REVERT_HOME/logs/head-watch.alerts"
check "(aq) records the alert beneath the configured state home" grep -q MAIN-CI-AUTO-REVERT "$ZF_MAIN_RED_REVERT_HOME/logs/head-watch.alerts"
check "(aq) does not write alerts beneath the legacy agent home" test ! -e "$HOME/.vecta-agent/logs/head-watch.alerts"

case_dir ar
g=$(put a.txt good green); b=$(put a.txt bad "break the build")
runs "$g:completed:success:1" "$b:completed:failure:2"
unset ZF_ALERTS_FILE
AGENT_HOME=$tmp/agent-home
export AGENT_HOME
run
check "(ar) uses AGENT_HOME when ZF_ALERTS_FILE is unset" test -f "$AGENT_HOME/logs/head-watch.alerts"
check "(ar) keeps AGENT_HOME ahead of the configured state home" test ! -e "$ZF_MAIN_RED_REVERT_HOME/logs/head-watch.alerts"

case_dir as
g=$(put a.txt good green); b=$(put a.txt bad "break the build")
runs "$g:completed:success:1" "$b:completed:failure:2"
AGENT_HOME=$tmp/as/agent-home
ZF_ALERTS_FILE=$tmp/explicit-alerts.log
export AGENT_HOME ZF_ALERTS_FILE
run
check "(as) gives explicit ZF_ALERTS_FILE precedence" test -f "$ZF_ALERTS_FILE"
check "(as) does not write to AGENT_HOME when ZF_ALERTS_FILE is set" test ! -e "$AGENT_HOME/logs/head-watch.alerts"

case_dir at
g=$(put a.txt good green); b=$(put a.txt bad "break the build")
runs "$g:completed:success:1" "$b:completed:failure:2"
printf '77\n' >"$PR_FIXTURE"
jq -cn --arg number 77 --arg title 'stale revert' --arg body 'stale failure details' --arg head "agent/main-red-revert-${b:0:12}" \
  '{number:$number,title:$title,base:"main",head:$head,body:$body}' >"$PR_CREATED"
jq -cn --argjson number 77 --arg head "agent/main-red-revert-${b:0:12}" \
  '[{number:$number,headRefName:$head}]' >"$PR_CLAIM_FIXTURE"
jq --argjson id 2 'map(if .databaseId == $id then .jobs=[] else . end)' "$RUNS_JSON" >"$RUNS_JSON.next"
mv -- "$RUNS_JSON.next" "$RUNS_JSON"
rm -f "$RUN_LOGS/2"
run
check "(at) missing failed suite or job defers the revert" head_is "$b"
check "(at) unavailable failure context leaves the red SHA undecided" not_decided "$b"
check "(at) unavailable failure context leaves the existing PR body untouched" jq -e '.body == "stale failure details"' "$PR_CREATED"
check "(at) unavailable failure context reports the deferral" grep -Fq 'failed check details unavailable for engine-tests run 2; no revert' <<<"$out"
runs "$g:completed:success:1" "$b:completed:failure:2"
rm -f "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.failed-reruns"
failed_files 2 engine/mac-autopilot/scheduler.test.sh tools/second.test.sh
run
check "(at) stale open PR body is refreshed with the failed check" jq -e --arg value 'Failed check: engine-tests' '.body | contains($value)' "$PR_CREATED"
check "(at) stale open PR body is refreshed with the exact run URL" jq -e --arg value 'Run URL: https://github.com/test/zenoforge/actions/runs/2' '.body | contains($value)' "$PR_CREATED"
check "(at) stale open PR body is refreshed with the failed suite" jq -e --arg value 'Failed job or suite: engine/mac-autopilot/scheduler.test.sh' '.body | contains($value)' "$PR_CREATED"
check "(at) failed suites are separated by comma and space" jq -e --arg value 'Failed job or suite: engine/mac-autopilot/scheduler.test.sh, tools/second.test.sh' '.body | contains($value)' "$PR_CREATED"
check "(at) alert records the same failure context" grep -Fq 'failed check engine-tests; run https://github.com/test/zenoforge/actions/runs/2; failed job/suite engine/mac-autopilot/scheduler.test.sh' "$ZF_ALERTS_FILE"
: >"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.last"
rm -f "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.failed-reruns"
runs "$g:completed:success:1" "$b:completed:failure:2"
export LOG_FAILED_FAIL_AFTER_JSON=1
run
unset LOG_FAILED_FAIL_AFTER_JSON
check "(at) falls back to the failed job when run-log fetch fails" jq -e --arg value 'Failed job or suite: engine-tests / fixture' '.body | contains($value)' "$PR_CREATED"
check "(at) failed-job fallback alert records the validated context" grep -Fq 'failed check engine-tests; run https://github.com/test/zenoforge/actions/runs/2; failed job/suite engine-tests / fixture' "$ZF_ALERTS_FILE"
pin_culprit=$(put b.txt bad 'fix(#9001): pin build break')
jq -cn --argjson number 9001 '[{number:$number,title:"Pinned ticket",body:"",state:"OPEN",labels:[],assignees:[]}]' >"$ISSUES_JSON"
runs "$g:completed:success:1" "$b:completed:failure:2" "$pin_culprit:completed:failure:3"
failed_files 3 tools/main-red-revert.test.sh
rm -f "$PR_FIXTURE" "$PR_CLAIM_FIXTURE"
run --culprit "$pin_culprit" --reason 'engine pin preparation failed' --last-pinned "$b" --failed-head "$pin_culprit" \
  --workflow engine-tests --run-id 3 --run-url https://github.com/test/zenoforge/actions/runs/3
check "(at) pin PR body records the failed check" jq -e --arg value 'Failed check: engine-tests' '.body | contains($value)' "$PR_CREATED"
check "(at) pin PR body records the actual run URL" jq -e --arg value 'Run URL: https://github.com/test/zenoforge/actions/runs/3' '.body | contains($value)' "$PR_CREATED"
check "(at) pin PR body records the failed suite" jq -e --arg value 'Failed job or suite: tools/main-red-revert.test.sh' '.body | contains($value)' "$PR_CREATED"
check "(at) pin alert records the failed suite and run" grep -Fq 'failed check engine-tests; run https://github.com/test/zenoforge/actions/runs/3; failed job/suite tools/main-red-revert.test.sh' "$ZF_ALERTS_FILE"
check "(at) pin failure does not create a main-red incident class" issue_comments_missing 'zf-revert-incident-class:v1:'
check "(at) pin failure does not label its ticket as a main-red incident" issue_lacks_label incident

case_dir au
g=$(put a.txt good green); b=$(put a.txt bad "break the build")
runs "$g:completed:success:1" "$b:completed:failure:2"
failed_files 2 engine/failure.test.sh
run
check "(au) first automatic revert opens one PR" alert_count_is 1
jq '.body += "\n\nRetain this existing PR note."' "$PR_CREATED" > "$PR_CREATED.next"
mv -- "$PR_CREATED.next" "$PR_CREATED"
: > "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.last"
run
check "(au) existing PR content is preserved" jq -e '.body | contains("Retain this existing PR note.")' "$PR_CREATED"
check "(au) unchanged existing PR does not repeat the opened alert" alert_count_is 1
check "(au) unchanged existing PR does not echo an opened alert" no_output MAIN-CI-AUTO-REVERT
runs "$g:completed:success:1" "$b:completed:failure:3"
failed_files 3 engine/new-failure.test.sh
: > "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.last"
run
check "(au) new failure context is appended to the existing PR" jq -e --arg url 'https://github.com/test/zenoforge/actions/runs/3' --arg suite 'engine/new-failure.test.sh' \
  '.body | contains($url) and contains($suite) and contains("Retain this existing PR note.")' "$PR_CREATED"
check "(au) first failure context remains in the existing PR" jq -e --arg url 'https://github.com/test/zenoforge/actions/runs/2' --arg suite 'engine/failure.test.sh' \
  '.body | contains($url) and contains($suite)' "$PR_CREATED"
check "(au) changed failure context emits one update alert" alert_count_is 2
check "(au) update alert describes the PR state change" grep -Fq 'revert PR #77 updated at' "$ZF_ALERTS_FILE"
check "(au) update alert records its new run and suite" grep -Fq 'failed check engine-tests; run https://github.com/test/zenoforge/actions/runs/3; failed job/suite engine/new-failure.test.sh' "$ZF_ALERTS_FILE"
: > "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.last"
run
jq -r '.body' "$PR_CREATED" > "$tmp/au-body.md"
check "(au) repeated update does not duplicate the context" test "$(grep -Fxc 'Run URL: https://github.com/test/zenoforge/actions/runs/3' "$tmp/au-body.md")" -eq 1
check "(au) repeated update does not alert again" alert_count_is 2

case_dir rr-pass
RERUN_OUTCOME=success
g=$(put a.txt good green); b=$(put a.txt bad "break the flaky test")
runs "$g:completed:success:1" "$b:completed:failure:2"
failed_files 2 engine/roadmap-issue-create.test.sh
run
check "(rr-pass) asks once for the failed-job rerun" rerun_count_is 2 1
check "(rr-pass) a rerun that passes opens no revert" no_revert_branch
check "(rr-pass) head untouched" head_is "$b"
check "(rr-pass) records one flaky line" test "$(wc -l <"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.flaky")" -eq 1
check "(rr-pass) flaky line names the test path and both attempts" grep -Fq 'engine/roadmap-issue-create.test.sh run 2 attempt 1 failed, run 2 attempt 2 success' "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.flaky"
run
check "(rr-pass) later ticks still open no revert" no_revert_branch
check "(rr-pass) later ticks add no second flaky line" test "$(wc -l <"$ZF_MAIN_RED_REVERT_HOME/main-red-revert.flaky")" -eq 1

case_dir rr-fail
g=$(put a.txt good green); b=$(put a.txt bad "break the test")
runs "$g:completed:success:1" "$b:completed:failure:2"
failed_files 2 engine/roadmap-issue-create.test.sh
run
check "(rr-fail) reverts when the same test fails again on the rerun" origin_file_is a.txt good
check "(rr-fail) asks once for the failed-job rerun" rerun_count_is 2 1
check "(rr-fail) writes no flaky record" no_flaky

case_dir rr-replay
g=$(put a.txt good green); b=$(put a.txt bad "revert input 904ac1d")
runs "$g:completed:success:46877234000:1" "$b:completed:failure:46877235324:1"
failed_files 46877235324 engine/roadmap-issue-create.test.sh
first=$(cd "$work" && bash "$script" --repo test/zenoforge 2>&1)
check "(rr-replay) the first tick reruns run 46877235324" grep -Fq 'rerunning the failed jobs of run 46877235324' <<<"$first"
check "(rr-replay) the rerun is requested with --failed" rerun_count_is 46877235324 1
check "(rr-replay) no revert before the rerun completes" no_revert_branch
check "(rr-replay) head untouched before the rerun completes" head_is "$b"
run
check "(rr-replay) reverts after the rerun fails the same test" origin_file_is a.txt good

case_dir av
g=$(put a.txt good green); b=$(put a.txt bad 'break the build' 'Refs #6100')
runs "$g:completed:success:1" "$b:completed:failure:2"
jq -cn --argjson number 6100 '[{number:$number,title:"Existing ticket",body:"Prior issue context.",state:"CLOSED",labels:[],assignees:[]}]' >"$ISSUES_JSON"
run
check "(av) ordinary revert records a confirmed incident class" issue_comments_contains 'zf-revert-incident-class:v1:'
check "(av) ordinary revert preserves the original ticket body" issue_body_contains 'Prior issue context.'
check "(av) ordinary revert labels the ticket as an incident" issue_has_label incident
check "(av) ordinary revert reopens the original ticket" jq -e 'any(.[]; .number == 6100 and .state == "OPEN")' "$ISSUES_JSON"
INCIDENT_BODY="$(<"$ISSUE_COMMENTS")"
INCIDENT_RECORD="$(grep -o 'zf-revert-incident-class:v1:[0-9a-f]\{40\}:[A-Za-z0-9+/=]*' <<<"$INCIDENT_BODY" | cut -d: -f4 | base64 -d)"
check "(av) ordinary revert records its run id" test "$(jq -r .run_id <<<"$INCIDENT_RECORD")" = 2
check "(av) ordinary revert records its source path" test "$(jq -r '.source_paths[0]' <<<"$INCIDENT_RECORD")" = a.txt

if ((failures)); then echo "main-red-revert.test.sh: $failures failed"; exit 1; fi
echo "main-red-revert.test.sh: all passed"
