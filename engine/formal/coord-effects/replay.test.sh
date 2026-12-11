#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
fail() { printf 'coord-effects replay: %s\n' "$*" >&2; exit 1; }

fixture="$test_env_root/replay"
remote="$fixture/remote.git"
repo="$fixture/repo"
world="$fixture/world"
mkdir -p "$fixture/bin" "$repo" "$world"
git init --bare --quiet "$remote"
git -C "$repo" init --quiet
git -C "$repo" remote add origin "$remote"
cat >"$fixture/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  'api --paginate --slurp repos/o/r/issues/'*/comments)
    jq -Rn '[[inputs | {body: .}]]' <"$ZF_REPLAY_WORLD/comments" ;;
  'pr view '*) n="$3"; printf '{"state":"%s","mergeCommit":null}\n' "$(cat "$ZF_REPLAY_WORLD/pr-$n")" ;;
  *) exit 97 ;;
esac
GH
chmod +x "$fixture/bin/gh"
: >"$world/comments"

run_coord() {
  AGENT_HOME="$fixture/agent" ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$engine" ZF_HOST_ID=replay ZF_COORD=on \
    ZF_REPLAY_WORLD="$world" ZF_REPO=o/r REPO=o/r PATH="$fixture/bin:$PATH" \
    bash -c 'REPO_DIR="$ZF_REPO_DIR"; GIT_FETCH_TIMEOUT_SEC=60; source "$ZF_ENGINE_DIR/lib.d/transport.sh"; source "$ZF_ENGINE_DIR/coord.sh"; source "$ZF_ENGINE_DIR/coord-remote.sh"; source "$ZF_ENGINE_DIR/coord/effects.sh"; coord_init; "$@"' _ "$@"
}
run_ctl() {
  AGENT_HOME="$fixture/agent" ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$engine" ZF_HOST_ID=replay \
    MAC_AUTOPILOT_RUNTIME_DIR="$fixture/autopi" PATH="$fixture/bin:$PATH" bash "$engine/coord/ctl.sh" "$@"
}
intent_state() { git --git-dir="$remote" cat-file blob "refs/claims/$1:claim.json" | jq -r --arg k "$2" '.intents[$k].state // "absent"'; }
intent_json() { git --git-dir="$remote" cat-file blob "refs/claims/$1:claim.json" | jq -c --arg k "$2" '.intents[$k] // {}'; }
export calls="$fixture/calls" world; : >"$calls"
post_comment() {
  printf 'c\n' >>"$calls"
  [[ "${FAIL_BEFORE:-}" == 1 ]] && return 5
  printf 'body <!-- zf-intent:%s -->\n' "$1" >>"$world/comments"
  [[ "${FAIL_AFTER:-}" == 1 ]] && return 5
  return 0
}
export -f post_comment
ncalls() { wc -l <"$calls" | tr -d ' '; }
no_exit() { if "$@"; then return 1; else return 0; fi; }

key=comment:9401:posted
run_coord effect_run issue-9401 "$key" comment -- env FAIL_BEFORE=1 bash -c 'post_comment "$0"' "$key" && fail 'T1: failing comment command reported success'
[[ "$(intent_state issue-9401 "$key")" == pending ]] || fail "T1: failed command left $(intent_state issue-9401 "$key"), want pending"
run_coord effect_run issue-9401 "$key" comment -- bash -c 'post_comment "$0"' "$key" || fail 'T1: retry after a proven-absent once comment was refused'
[[ "$(intent_state issue-9401 "$key")" == done ]] || fail "T1: retry left $(intent_state issue-9401 "$key"), want done"
[[ "$(ncalls)" == 2 ]] || fail "T1: comment command ran $(ncalls) times, want 2"
[[ "$(grep -c "zf-intent:$key" "$world/comments")" == 1 ]] || fail 'T1: comment was not posted exactly once'

: >"$calls"; key=comment:9402:posted
run_coord effect_run issue-9402 "$key" comment -- env FAIL_AFTER=1 bash -c 'post_comment "$0"' "$key" && fail 'T1b: failing comment command reported success'
run_coord effect_run issue-9402 "$key" comment -- bash -c 'post_comment "$0"' "$key" || fail 'T1b: retry of a posted comment failed'
[[ "$(intent_state issue-9402 "$key")" == done && "$(ncalls)" == 1 ]] || fail 'T1b: a posted once comment was replayed or not recorded'

mails="$fixture/mails"; : >"$mails"; export mails
send_mail() { printf 'm\n' >>"$mails"; [[ "${FAIL_MAIL:-}" == 1 ]] && return 17; return 0; }
export -f send_mail
key=mail:9403:1
run_coord effect_run issue-9403 "$key" mail -- env FAIL_MAIL=1 bash -c send_mail && fail 'T2: failing mail reported success'
run_coord effect_run issue-9403 "$key" mail -- bash -c send_mail && fail 'T2: ambiguous once mail was replayed without an operator'
[[ "$(intent_state issue-9403 "$key")" == unknown && "$(wc -l <"$mails" | tr -d ' ')" == 1 ]] || fail 'T2: ambiguous mail did not stay unknown'
run_ctl effect clear issue-9403 "$key" || fail 'T2: ctl effect clear refused an unknown once intent'
[[ "$(intent_state issue-9403 "$key")" == cleared ]] || fail 'T2: ctl effect clear did not record cleared'
run_coord effect_run issue-9403 "$key" mail -- bash -c send_mail || fail 'T2: cleared once mail was not run again'
[[ "$(intent_state issue-9403 "$key")" == done && "$(wc -l <"$mails" | tr -d ' ')" == 2 ]] || fail "T2: cleared mail ended $(intent_state issue-9403 "$key") after $(wc -l <"$mails" | tr -d ' ') sends, want done after 2"
run_coord effect_run issue-9403 "$key" mail -- bash -c send_mail || fail 'T2: done mail replay failed'
[[ "$(wc -l <"$mails" | tr -d ' ')" == 2 ]] || fail 'T2: done mail was sent again'

merges="$fixture/merges"; : >"$merges"; export merges
do_merge() { printf 'g\n' >>"$merges"; [[ "${FAIL_MERGE:-}" == 1 ]] && return 1; return 0; }
export -f do_merge
key=merge:pr-31
printf 'OPEN\n' >"$world/pr-31"
run_coord effect_run issue-9404 "$key" merge -- env FAIL_MERGE=1 bash -c do_merge && fail 'T3: failing merge reported success'
printf 'CLOSED\n' >"$world/pr-31"
run_coord effect_run issue-9404 "$key" merge -- bash -c do_merge && fail 'T3: merge ran on a closed PR'
printf 'OPEN\n' >"$world/pr-31"
run_coord effect_run issue-9404 "$key" merge -- bash -c do_merge || fail 'T3: merge of a reopened PR stayed stuck'
[[ "$(intent_state issue-9404 "$key")" == done && "$(wc -l <"$merges" | tr -d ' ')" == 2 ]] || fail "T3: reopened merge ended $(intent_state issue-9404 "$key") after $(wc -l <"$merges" | tr -d ' ') runs"

t4() {
  local i
  coord_acquire issue-9405 owner-t4 test 9405 issue-9405 test || return 1
  export ZF_COORD_KEY=issue-9405 ZF_COORD_OWNER=owner-t4
  for i in $(seq 1 30) 1 2 3; do
    effect_run issue-9405 "comment:9405:k$i" comment -- bash -c 'post_comment "$0"' "comment:9405:k$i" || return 2
  done
}
export -f t4
: >"$calls"; : >"$world/comments"
run_coord t4 || fail "T4: replay setup failed rc=$?"
[[ "$(ncalls)" == 30 ]] || fail "T4: once keys ran $(ncalls) times, want 30 (a key past the done window ran again)"
record9405="$(git --git-dir="$remote" cat-file blob refs/claims/issue-9405:claim.json)"
jq -e '(.intents | length) == 30 and (.intents["comment:9405:k1"] | has("started_at") | not) and (.intents["comment:9405:k30"] | has("started_at"))' <<<"$record9405" >/dev/null \
  || fail 'T4: done once keys past the window were not kept compact, or were dropped'

t5() {
  coord_acquire issue-9406 owner-t5 effect comment:9406:crash effect-comment effect || return 1
  ZF_COORD_OWNER=owner-t5 effect_begin issue-9406 comment:9406:crash comment --class once || return 2
  coord_release issue-9406 owner-t5 >/dev/null || return 3
}
export -f t5
: >"$calls"
run_coord t5 || fail "T5: setup failed rc=$?"
run_coord effect_run issue-9406 comment:9406:crash comment -- bash -c 'post_comment "$0"' comment:9406:crash && fail 'T5: a once comment with no recorded exit was replayed'
[[ "$(intent_state issue-9406 comment:9406:crash)" == unknown && "$(ncalls)" == 0 ]] || fail 'T5: an attempt that may still be running must stay unknown and unrun'

for pair in issue-9401:comment:9401:posted issue-9402:comment:9402:posted issue-9403:mail:9403:1 issue-9404:merge:pr-31; do
  [[ "$(intent_state "${pair%%:*}" "${pair#*:}")" == done ]] || fail "sweep: ${pair#*:} is $(intent_state "${pair%%:*}" "${pair#*:}"), want done"
done

echo 'coord-effects replay: PASS'
