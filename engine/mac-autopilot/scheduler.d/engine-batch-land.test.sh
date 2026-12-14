#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "$BASH_SOURCE")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "$BASH_SOURCE")/.." && pwd -P)"
engine_dir="$(cd -- "$script_dir/.." && pwd -P)"
fail() { printf 'engine-batch-land.test.sh: %s\n' "$*" >&2; exit 1; }
grep -Fq 'merge_timeout_seconds // 900' "$engine_dir/mac-autopilot/scheduler.d/engine-batch-land.sh" && grep -Fq 'mtimeout=900' "$engine_dir/mac-autopilot/scheduler.d/engine-batch-land.sh" \
  || fail 'the outer merge timeout must stay above zf-pin-dry 500s inner timeout plus its later steps'

fixture="$test_env_root/engine-batch-land"
fixture_merge_root="$fixture/checkout"
mkdir -p "$fixture_merge_root/tools" "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
printf '%s\n' '{"teammate_pr_authors":[]}' > "$fixture/hand-priority.json"
export HAND_PRIORITY_STATE="$fixture/hand-priority.json" ZF_AGENT_GIT_USER_EMAIL=zenoforge-agent@users.noreply.github.com
cp "$engine_dir/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
A="$MAC_AUTOPILOT_RUNTIME_DIR"; LOG="$A/scheduler.log"; STAMP=T; : > "$LOG"
ENGINE_BATCH_LAND_UNKNOWN_WAIT=0
hd() { printf '%040d' "$1"; }
PRS="$fixture/prs.json"; BATCHES="$fixture/batches.json"; CLOSED_BATCHES="$fixture/closed-batches"; EVENTS="$fixture/events"; GIT_CALLS="$fixture/git.calls"; MERGE_CALLS="$fixture/merge.calls"
configured_repo=example-owner/engine-fixture
script="$fixture_merge_root/tools/merge-pr.sh"
cat > "$script" <<'SH'
#!/usr/bin/env bash
set -eo pipefail
printf '%s %s %s\n' "$1" "$2" "$GH_REPO" >> "$MERGE_CALLS"
[[ "$MERGE_SLEEP" == "" ]] || sleep "$MERGE_SLEEP"
if [[ "$1" == "$MERGE_REFUSE_PR" ]]; then
  printf 'refusing to merge PR #%s: failed checks: engine-tests\n' "$1" >&2
  printf 'refuse:merge-pr:fix\n' >&2
  exit 1
fi
if (( $1 >= 900 )); then
  jq --argjson n "$1" 'map(if .number==$n then .state="MERGED" else . end)' "$BATCHES" > "$BATCHES.new" && mv "$BATCHES.new" "$BATCHES"
  while IFS= read -r source; do
    jq --argjson n "$source" 'map(if .number==$n then .state="CLOSED" else . end)' "$PRS" > "$PRS.new" && mv "$PRS.new" "$PRS"
  done < <(sed -n 's/^Closes #\([1-9][0-9]*\)$/\1/p' "$FIXTURE/batch-$1.body")
else
  jq --argjson n "$1" 'map(if .number==$n then .state="CLOSED" else . end)' "$PRS" > "$PRS.new" && mv "$PRS.new" "$PRS"
fi
SH
chmod +x "$script"
CFG="$(jq -c --arg script "$script" --arg repo "$configured_repo" '.engine_batch_land={enabled:true,repo:$repo,merge_script:$script}' "$A/config.json")"
export MERGE_CALLS MERGE_REFUSE_PR MERGE_SLEEP BATCHES PRS FIXTURE="$fixture"

git() {
  local args="$*" last="$1" n
  printf '%s\n' "$args" >> "$GIT_CALLS"
  if [[ "$args" == *'rev-parse --show-toplevel'* ]]; then printf '%s\n' "$fixture_merge_root"; return 0; fi
  while [[ $# -gt 0 ]]; do last="$1"; shift; done
  if [[ "$args" == *'rev-parse '* && "$last" == refs/zf-engine-batch/* ]]; then
    if [[ "$last" == *'/pr/'* ]]; then hd 999; else n="$(sed -n 's#.*refs/zf-engine-batch/source/\([0-9][0-9]*\).*#\1#p' <<<"$last")"; hd "$n"; fi
    return 0
  fi
  if [[ "$args" == *'rev-parse HEAD' ]]; then hd 999; return 0; fi
  if [[ "$args" == *' merge --no-ff '* ]]; then
    n="$(sed -n 's/.*batch: #\([0-9][0-9]*\).*/\1/p' <<<"$args")"
    [[ -z "$GIT_CONFLICT_PR" || "$n" != "$GIT_CONFLICT_PR" ]]
    return $?
  fi
  return 0
}

reset_fixture() {
  local count="$1"
  jq -cn --arg h1 "$(hd 1)" --arg h2 "$(hd 2)" --arg h3 "$(hd 3)" --argjson count "$count" '
    [{number:1,headRefOid:$h1,headRefName:"agent/one",body:"Merge: lane",state:"OPEN",isDraft:false,mergeable:"MERGEABLE",checks:["pass"]},
     {number:2,headRefOid:$h2,headRefName:"agent/two",body:"Merge: lane",state:"OPEN",isDraft:false,mergeable:"MERGEABLE",checks:["pass"]},
     {number:3,headRefOid:$h3,headRefName:"agent/three",body:"Merge: lane",state:"OPEN",isDraft:false,mergeable:"MERGEABLE",checks:["pass"]}][0:$count]' > "$PRS"
  printf '[]\n' > "$BATCHES"
  : > "$CLOSED_BATCHES"
  : > "$EVENTS"; : > "$GIT_CALLS"; : > "$MERGE_CALLS"; : > "$LOG"
  printf '900\n' > "$fixture/next-batch"
  BATCH_RED_PR=""
  BATCH_PENDING_PR=""
  MERGE_REFUSE_PR=""
  MERGE_SLEEP=""
  GIT_CONFLICT_PR=""
  SOURCE_CI_TURNS_RED_PR=""
  PR_BRANCH_WRITER_CACHE=()
}

gh() {
  local cmd="$1 $2" n state body branch title
  case "$cmd" in
    'pr list') jq -s 'add | map(select(.state == "OPEN"))' "$PRS" "$BATCHES" ;;
    'pr view')
      n="$3"
      if [[ "$*" == *'--json mergeable'* ]]; then
        jq -r --argjson n "$n" '[.[] | select(.number==$n) | .mergeable][0] // "MERGEABLE"' "$PRS"
      elif [[ "$*" == *'-q .headRefOid'* ]]; then
        jq -r --argjson n "$n" '[.[] | select(.number==$n) | .headRefOid][0] // empty' "$BATCHES"
      elif [[ "$n" -ge 900 ]]; then
        jq -c --argjson n "$n" '.[] | select(.number==$n)' "$BATCHES"
      else
        jq -c --argjson n "$n" '.[] | select(.number==$n)' "$PRS"
      fi
      ;;
    'pr checks')
      n="$3"
      if [[ "$n" -ge 900 ]]; then
        state=pass
        [[ "$n" != "$BATCH_RED_PR" ]] || state=fail
        [[ "$n" != "$BATCH_PENDING_PR" ]] || state=pending
        jq -cn --arg state "$state" '[{name:"engine-tests",bucket:$state}]'
      else
        jq -c --argjson n "$n" '[.[] | select(.number==$n) | .checks[] | {name:"engine-tests",bucket:.}]' "$PRS"
      fi
      ;;
    'pr create')
      shift 2
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --title) title="$2"; shift 2 ;;
          --body) body="$2"; shift 2 ;;
          --head) branch="$2"; shift 2 ;;
          *) shift ;;
        esac
      done
      n="$(cat "$fixture/next-batch")"; printf '%s\n' "$((n + 1))" > "$fixture/next-batch"
      jq -cn --argjson n "$n" --arg title "$title" --arg body "$body" --arg branch "$branch" --arg head "$(hd 999)" \
        '[{number:$n,title:$title,body:$body,headRefName:$branch,headRefOid:$head,state:"OPEN",mergeable:"MERGEABLE"}]' >> "$fixture/batch-row.json"
      jq -s 'add' "$BATCHES" "$fixture/batch-row.json" > "$BATCHES.new" && mv "$BATCHES.new" "$BATCHES"; rm -f "$fixture/batch-row.json"
      printf 'batch-open %s\n' "$n" >> "$EVENTS"
      printf '%s\n' "$body" > "$fixture/batch-$n.body"
      if [[ -n "$SOURCE_CI_TURNS_RED_PR" ]]; then
        jq --argjson n "$SOURCE_CI_TURNS_RED_PR" 'map(if .number==$n then .checks=["fail"] else . end)' "$PRS" > "$PRS.new" && mv "$PRS.new" "$PRS"
      fi
      printf 'https://github.com/%s/pull/%s\n' "$configured_repo" "$n"
      ;;
    'pr close')
      n="$3"
      if [[ "$n" -ge 900 ]]; then
        printf 'batch-close %s %s\n' "$n" "$*" >> "$EVENTS"
        jq --argjson n "$n" 'map(if .number==$n then .state="CLOSED" else . end)' "$BATCHES" > "$BATCHES.new" && mv "$BATCHES.new" "$BATCHES"
      else
        [[ "$(jq -r --argjson n "$n" '[.[] | select(.number==$n) | .state][0] // empty' "$PRS")" == OPEN ]] || return 1
        printf 'source-close %s %s\n' "$n" "$*" >> "$EVENTS"
        jq --argjson n "$n" 'map(if .number==$n then .state="CLOSED" else . end)' "$PRS" > "$PRS.new" && mv "$PRS.new" "$PRS"
      fi
      ;;
    'pr comment')
      n="$3"; shift 3
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --body) body="$2"; shift 2 ;;
          *) shift ;;
        esac
      done
      printf 'source-comment %s %s\n' "$n" "$body" >> "$EVENTS"
      ;;
    'api --paginate')
      [[ "$3" == *'/commits?per_page=100' ]] || fail "unexpected paginated API call: $*"
      jq -cn --arg email "$ZF_AGENT_GIT_USER_EMAIL" '[{author:{login:"factory-bot"},commit:{author:{email:$email}}}]'
      ;;
    'api repos/{owner}/{repo}/pulls/'*)
      n="${2##*/}"
      jq -cn --argjson n "$n" --arg owner "${configured_repo%%/*}" --slurpfile prs "$PRS" \
        '$prs[0][] | select(.number==$n) | {head:{sha:.headRefOid},user:{login:"factory-bot"},base:{repo:{owner:{login:$owner}}}}'
      ;;
    *) fail "unexpected gh call: $*" ;;
  esac
}

check_batch_body() {
  local n="$1" members="$2"
  [[ -s "$fixture/batch-$n.body" ]] || fail "batch PR #$n has no saved body"
  for member in $members; do grep -Fxq "Closes #$member" "$fixture/batch-$n.body" || fail "batch PR #$n body omits Closes #$member: $(cat "$fixture/batch-$n.body")"; done
  grep -Fxq 'Merge: lane' "$fixture/batch-$n.body" || fail "batch PR #$n body omits Merge: lane"
  grep -Fxq '## prior-art' "$fixture/batch-$n.body" || fail "batch PR #$n body omits prior-art"
  grep -Fq 'https://github.com/bors-ng/bors-ng' "$fixture/batch-$n.body" || fail "batch PR #$n body omits bors prior art"
}

test_three_ready_prs_open_one_batch_and_call_merge_once() {
  reset_fixture 3
  engine_batch_land
  [[ "$(grep -c '^batch-open ' "$EVENTS")" == 1 ]] || fail 'three ready PRs did not open exactly one batch PR'
  [[ "$(wc -l < "$MERGE_CALLS")" == 1 ]] || fail "three ready PRs did not call merge-pr exactly once: $(cat "$MERGE_CALLS")"
  [[ "$(awk '{print $1}' "$MERGE_CALLS")" == 900 ]] || fail 'merge-pr did not receive the batch PR number'
  [[ "$(grep -Ec 'checkout -q -B engine-batch/[^ ]+ origin/main' "$GIT_CALLS")" == 1 ]] || fail 'the staging branch was not created once from origin/main'
  for n in 1 2 3; do grep -Fq " merge --no-ff --no-edit -m batch: #$n " "$GIT_CALLS" || fail "source PR #$n was not merged into staging"; done
  check_batch_body 900 '1 2 3'
  for n in 1 2 3; do grep -Fxq "source-comment $n Landed in batch #900." "$EVENTS" || fail "auto-closed source PR #$n was not annotated with its batch number"; done
  printf 'ok - test_three_ready_prs_open_one_batch_and_call_merge_once\n'
}

test_red_batch_splits_and_uses_single_pr_path_for_one_member() {
  reset_fixture 3
  BATCH_RED_PR=900
  engine_batch_land
  [[ "$(grep -c '^batch-open ' "$EVENTS")" == 2 ]] || fail 'a red three-PR batch did not open a two-PR child batch'
  grep -q '^batch-close 900 ' "$EVENTS" || fail 'the red batch PR was not closed before splitting'
  check_batch_body 900 '1 2 3'
  check_batch_body 901 '2 3'
  [[ "$(awk '{print $1}' "$MERGE_CALLS" | sort -n | tr '\n' ' ')" == '1 901 ' ]] || fail "the red batch did not split into the singleton route and one child batch: $(cat "$MERGE_CALLS")"
  for n in 2 3; do grep -Fxq "source-comment $n Landed in batch #901." "$EVENTS" || fail "auto-closed split member PR #$n was not annotated with its landing batch"; done
  grep -q "^1 " "$MERGE_CALLS" || fail "singleton PR #1 did not use the original merge helper"
  printf 'ok - test_red_batch_splits_and_uses_single_pr_path_for_one_member\n'
}

test_merge_pr_refusal_closes_batch_and_bisects() {
  reset_fixture 3
  MERGE_REFUSE_PR=900
  engine_batch_land
  [[ "$(grep -c '^batch-open ' "$EVENTS")" == 2 ]] || fail 'a merge-pr refusal did not bisect the batch'
  grep -q '^batch-close 900 ' "$EVENTS" || fail 'a refused batch PR was not closed before splitting'
  [[ "$(awk '{print $1}' "$MERGE_CALLS" | sort -n | tr '\n' ' ')" == '1 900 901 ' ]] || fail "merge-pr did not run once for the refused batch and once per accepted child: $(cat "$MERGE_CALLS")"
  printf 'ok - test_merge_pr_refusal_closes_batch_and_bisects\n'
}


test_red_batch_bisects_before_rechecking_source_ci() {
  reset_fixture 3
  BATCH_RED_PR=900
  MERGE_REFUSE_PR=1
  SOURCE_CI_TURNS_RED_PR=1
  engine_batch_land
  [[ "$(grep -c '^batch-open ' "$EVENTS")" == 2 ]] || fail 'a red batch did not bisect after a source check turned red'
  check_batch_body 901 '2 3'
  [[ "$(awk '{print $1}' "$MERGE_CALLS" | sort -n | tr '\n' ' ')" == '1 901 ' ]] \
    || fail "a source check bypassed red-batch bisection: $(cat "$MERGE_CALLS")"
  printf 'ok - test_red_batch_bisects_before_rechecking_source_ci\n'
}

test_conflicting_source_is_left_out_of_staging() {
  reset_fixture 3
  GIT_CONFLICT_PR=2
  engine_batch_land
  [[ "$(grep -c '^batch-open ' "$EVENTS")" == 1 ]] || fail 'a source conflict prevented the remaining PRs from batching'
  check_batch_body 900 '1 3'
  ! grep -Fxq 'Closes #2' "$fixture/batch-900.body" || fail 'the conflicting source PR entered the batch body'
  [[ "$(wc -l < "$MERGE_CALLS")" == 1 ]] || fail 'the conflict-free PRs did not use one batch merge'
  printf 'ok - test_conflicting_source_is_left_out_of_staging\n'
}

test_pending_batch_waits_then_merges_on_a_later_pass() {
  reset_fixture 3
  BATCH_PENDING_PR=900
  engine_batch_land
  [[ "$(grep -c '^batch-open ' "$EVENTS")" == 1 && ! -s "$MERGE_CALLS" ]] || fail 'a pending batch was merged or duplicated'
  BATCH_PENDING_PR=""
  engine_batch_land
  [[ "$(grep -c '^batch-open ' "$EVENTS")" == 1 ]] || fail 'the pending batch was rebuilt on its next pass'
  [[ "$(wc -l < "$MERGE_CALLS")" == 1 && "$(awk '{print $1}' "$MERGE_CALLS")" == 900 ]] || fail 'the green batch did not call merge-pr once on its later pass'
  printf 'ok - test_pending_batch_waits_then_merges_on_a_later_pass\n'
}

test_single_ready_pr_uses_original_merge_path() {
  reset_fixture 1
  engine_batch_land
  [[ ! -s "$EVENTS" || "$(grep -c '^batch-open ' "$EVENTS" || true)" == 0 ]] || fail 'a singleton opened a batch PR'
  [[ "$(awk '{print $1}' "$MERGE_CALLS")" == 1 ]] || fail 'a singleton did not use the original PR merge path'
  [[ "$(grep -c '^refs/heads/main' "$GIT_CALLS" || true)" == 0 ]] || fail 'a singleton built a staging branch'
  printf 'ok - test_single_ready_pr_uses_original_merge_path\n'
}

test_non_green_pr_does_not_consume_max_per_pass() {
  local saved_cfg="$CFG"
  reset_fixture 3
  CFG="$(jq -c '.engine_batch_land.max_per_pass=1' <<<"$CFG")"
  jq 'map(if .number==1 then .checks=["pending"] else . end)' "$PRS" > "$PRS.new" && mv "$PRS.new" "$PRS"
  engine_batch_land
  [[ "$(wc -l < "$MERGE_CALLS")" == 1 && "$(awk '{print $1}' "$MERGE_CALLS")" == 2 ]] \
    || fail "a pending source PR consumed max_per_pass before the next green PR: $(cat "$MERGE_CALLS")"
  CFG="$saved_cfg"
  printf 'ok - test_non_green_pr_does_not_consume_max_per_pass\n'
}

test_three_ready_prs_open_one_batch_and_call_merge_once
test_red_batch_splits_and_uses_single_pr_path_for_one_member
test_merge_pr_refusal_closes_batch_and_bisects
test_red_batch_bisects_before_rechecking_source_ci
test_conflicting_source_is_left_out_of_staging
test_pending_batch_waits_then_merges_on_a_later_pass
test_single_ready_pr_uses_original_merge_path
test_non_green_pr_does_not_consume_max_per_pass
