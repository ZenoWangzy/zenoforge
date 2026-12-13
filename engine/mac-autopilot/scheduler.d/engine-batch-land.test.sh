#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
engine_dir="$(cd -- "$script_dir/.." && pwd -P)"
fail() { printf 'engine-batch-land.test.sh: %s\n' "$*" >&2; exit 1; }
grep -Fq 'merge_timeout_seconds // 900' "$engine_dir/mac-autopilot/scheduler.d/engine-batch-land.sh" && grep -Fq 'mtimeout=900' "$engine_dir/mac-autopilot/scheduler.d/engine-batch-land.sh" \
  || fail 'the outer merge timeout must stay above zf-pin-dry 500s inner timeout plus its later steps'

fixture="$test_env_root/engine-batch-land"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$fixture/clones"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
printf '%s\n' '{"teammate_pr_authors":["teammate-a"]}' > "$fixture/hand-priority.json"
export HAND_PRIORITY_STATE="$fixture/hand-priority.json" ZF_AGENT_GIT_USER_EMAIL=zenoforge-agent@users.noreply.github.com
cp "$engine_dir/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
A="$MAC_AUTOPILOT_RUNTIME_DIR"; LOG="$A/scheduler.log"; STAMP=T; : > "$LOG"
ENGINE_BATCH_LAND_UNKNOWN_WAIT=0

hd() { printf '%040d' "$1"; } # a 40-digit fake head per PR number
mkclone() { command git init -q "$fixture/clones/$1"; }
mkclone auth1
PRS="$fixture/prs.json"
list_json() {
  jq -cn --arg h1 "$(hd 1)" --arg h2 "$(hd 2)" --arg h3 "$(hd 3)" --arg h4 "$(hd 4)" --arg h5 "$(hd 5)" --arg h6 "$(hd 6)" --arg h7 "$(hd 7)" --arg h8 "$(hd 8)" \
    '[{number:1,headRefOid:$h1,isDraft:false,mergeable:"MERGEABLE"},{number:2,headRefOid:$h2,isDraft:false,mergeable:"CONFLICTING"},
      {number:3,headRefOid:$h3,isDraft:false,mergeable:"MERGEABLE"},{number:4,headRefOid:$h4,isDraft:false,mergeable:"MERGEABLE"},
      {number:5,headRefOid:$h5,isDraft:false,mergeable:"MERGEABLE"},{number:6,headRefOid:$h6,isDraft:false,mergeable:"UNKNOWN"},
      {number:7,headRefOid:$h7,isDraft:false,mergeable:"MERGEABLE"},{number:8,headRefOid:$h8,isDraft:true,mergeable:"MERGEABLE"}]' > "$PRS"
}
gh() { # pr list -> the open PRs; pr view N --json mergeable -q .mergeable -> what GitHub settled on
  case "$1 $2" in
    "pr list") cat "$PRS" ;;
    "pr view") echo MERGEABLE ;;
    "api --paginate") printf '%s\n' '[{"author":{"login":"zenoforge-agent"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]' ;;
    "api repos/{owner}/{repo}/pulls/"*) local n="${2##*/}" author="${BATCH_PR_AUTHOR:-fixture-factory}" owner="${GH_REPO%%/*}"; [[ "$n" != 7 || "${BATCH_PR_AUTHOR:-}" != teammate-a ]] || author=teammate-a; jq -cn --arg author "$author" --arg owner "$owner" --arg head "$(hd "$n")" '{user:{login:$author},base:{repo:{owner:{login:$owner}}},head:{sha:$head}}' ;;
    *) fail "unexpected gh call: $*" ;;
  esac
}
CALLS="$fixture/merge.calls"
cat > "$fixture/merge-pr.sh" <<SH
#!/usr/bin/env bash
printf '%s %s\n' "\$1" "\$(basename "\$PWD")" >> "$CALLS"
printf '%s %s\n' "\$1" "\${2:-}" >> "$fixture/merge.heads"
printf '%s\n' "\${GH_REPO:-}" >> "$fixture/merge.repos"
[[ "\${MERGE_SLEEP:-0}" == 0 ]] || sleep "\$MERGE_SLEEP"
if [[ "\$1" == 3 ]]; then echo "refusing to merge PR #3: PR CI has not completed all required test checks" >&2; echo 'refuse:merge-pr:pending' >&2; exit 1; fi
if [[ "\$1" == 4 ]]; then echo "refusing to merge PR #4: PR CI has not completed all required test checks" >&2; exit 1; fi
if [[ "\$1" == 5 ]]; then if [[ "\${MERGE_STALE:-0}" == 1 ]]; then echo "refusing: pin-dry-update-branch:$(hd 5)" >&2; exit 73; else echo "refusing to merge PR #5: PR body has no ## prior-art section" >&2; echo 'refuse:merge-pr:fix' >&2; fi; exit 1; fi
jq -c --argjson n "\$1" 'map(select(.number != \$n))' "$PRS" > "$PRS.new" && mv "$PRS.new" "$PRS"
SH
mkdir -p "$fixture/clones/auth1/tools"
mv "$fixture/merge-pr.sh" "$fixture/clones/auth1/tools/merge-pr.sh"
script="$fixture/clones/auth1/tools/merge-pr.sh"
configured_repo=example-owner/engine-fixture
CFG="$(jq -c --arg script "$script" --arg repo "$configured_repo" '.engine_batch_land={enabled:true,repo:$repo,merge_script:$script}' "$A/config.json")"

# Knob off (the template has no such key): nothing is listed or merged.
CFG_ON="$CFG"; CFG="$(jq -c . "$A/config.json")"; list_json; : > "$CALLS"
engine_batch_land; [[ ! -s "$CALLS" ]] || fail 'the lander ran with its knob off'
CFG="$(jq -c '.engine_batch_land.enabled=false' <<<"$CFG_ON")"; engine_batch_land; [[ ! -s "$CALLS" ]] || fail 'the lander ran with enabled=false'
# Enabled without a readable merge script: a named log line, nothing merged.
CFG="$(jq -c '.engine_batch_land.merge_script="/nonexistent/merge-pr.sh"' <<<"$CFG_ON")"; : > "$LOG"
engine_batch_land; [[ ! -s "$CALLS" ]] || fail 'the lander ran without a merge script'
grep -Fq 'engine batch land: merge_script /nonexistent/merge-pr.sh' "$LOG" || fail 'a missing merge script was not named'
CFG="$CFG_ON"

# One pass lands the ready PRs and names every skip with its reason.
: > "$LOG"; : > "$CALLS"; list_json
engine_batch_land
[[ "$(sort "$CALLS" | tr '\n' ';')" == '1 auth1;3 auth1;4 auth1;5 auth1;6 auth1;7 auth1;' ]] || fail "wrong set of merge-pr calls (every mergeable non-draft PR must reach the CI merge gate): $(tr '\n' ';' < "$CALLS")"
[[ "$(jq -c '[.[].number]' "$PRS")" == '[2,3,4,5,8]' ]] || fail "wrong PRs left open: $(cat "$PRS")"
for want in 'PR#1 merged' 'PR#6 merged' 'PR#7 merged' 'PR#2 skipped: mergeable=CONFLICTING' \
  'PR#3 skipped: merge-pr rc=1: refusing to merge PR #3: PR CI has not completed all required test checks class=pending' \
  'PR#4 skipped: merge-pr rc=1: refusing to merge PR #4: PR CI has not completed all required test checks class=other' \
  'PR#5 skipped: merge-pr rc=1: refusing to merge PR #5: PR body has no ## prior-art section class=fix' 'PR#8 skipped: draft' 'done landed=3 skipped=5'; do
  grep -Fq "engine batch land $want" "$LOG" || fail "log lacks: $want ($(cat "$LOG"))"
done

: > "$CALLS"; engine_batch_land; [[ "$(tr '\n' ';' < "$CALLS")" == '3 auth1;4 auth1;5 auth1;' ]] || fail "a later pass did not retry only CI/prior-art refusals: $(tr '\n' ';' < "$CALLS")"

list_json; jq '[.[] | select(.number == 7)]' "$PRS" > "$PRS.only" && mv "$PRS.only" "$PRS"
BATCH_PR_AUTHOR=teammate-a; : > "$CALLS"; : > "$LOG"
engine_batch_land
[[ ! -s "$CALLS" ]] || fail 'engine batch land merged a teammate-owned PR'
grep -Fq "teammate-owned PR#7 head=$(hd 7)" "$LOG" || fail 'engine batch land did not log the teammate-owned head'
: > "$LOG"; ( PR_BRANCH_WRITER_CACHE=(); engine_batch_land )
grep -Fq "teammate-owned PR#7 head=$(hd 7)" "$LOG" && fail 'a later engine batch process logged the same teammate-owned head again'
unset BATCH_PR_AUTHOR

# The per-pass cap: one PR, then the rest wait.
list_json; : > "$CALLS"; : > "$LOG"; CFG="$(jq -c '.engine_batch_land.max_per_pass=1' <<<"$CFG_ON")"
engine_batch_land; [[ "$(cat "$CALLS")" == '1 auth1' ]] || fail "max_per_pass=1 did not stop after the first merge: $(tr '\n' ';' < "$CALLS")"
grep -Fq 'pass limit reached before PR#' "$LOG" || fail 'the cap was not logged'
CFG="$CFG_ON"

# No double merge: two passes started together race for the same ready PRs; the flock lets one run and the other skips.
PR_BRANCH_WRITER_CACHE=(); list_json; : > "$CALLS"; : > "$LOG"
( MERGE_SLEEP=1 engine_batch_land ) & p1=$!
( MERGE_SLEEP=1 engine_batch_land ) & p2=$!
wait "$p1" "$p2" || :
dups="$(sort "$CALLS" | uniq -d | tr '\n' ';')"
[[ -z "$dups" ]] || fail "a PR reached merge-pr twice: $dups"
[[ "$(sort -u "$CALLS" | wc -l)" == 6 ]] || fail "the racing passes did not reach 1, 3, 4, 5, 6 and 7 once each: $(tr '\n' ';' < "$CALLS")"
grep -Fq 'engine batch land busy: pass skipped' "$LOG" || fail 'the second pass did not skip on the lock'
ci_update_branch() { printf '%s\n' "$*" >> "$fixture/update.calls"; printf '%s\n' "${GH_REPO:-}" >> "$fixture/update.repos"; }
list_json; : > "$fixture/update.calls"; : > "$fixture/update.repos"; : > "$fixture/merge.repos"; : > "$fixture/merge.heads"
GH_REPO=other/repo MERGE_STALE=1 engine_batch_land
grep -Fxq "5 $(hd 5)" "$fixture/update.calls" || fail 'stale pin check bypassed branch-update admission'
[[ "$(sort -u "$fixture/update.repos")" == "$configured_repo" ]] || fail 'branch update did not use the configured repository'
[[ -s "$fixture/merge.repos" && "$(sort -u "$fixture/merge.repos")" == "$configured_repo" ]] || fail 'merge helper did not use the configured repository'
grep -Fxq "5 $(hd 5)" "$fixture/merge.heads" || fail 'merge helper did not receive the listed PR head'
# Control: without the lock the same race calls merge-pr twice per PR, so the check above is the lock's doing.
list_json; : > "$CALLS"
eval "$(declare -f engine_batch_land | sed 's/flock -n "\$fd"/true/')"
( MERGE_SLEEP=1 engine_batch_land ) & p1=$!
( MERGE_SLEEP=1 engine_batch_land ) & p2=$!
wait "$p1" "$p2" || :
[[ -n "$(sort "$CALLS" | uniq -d)" ]] || fail 'control: two unlocked passes did not both reach merge-pr; the race fixture proves nothing'
printf 'ok - engine batch land: sends mergeable PRs to the CI merge gate, names skips, one lander at a time, off by default\n'
