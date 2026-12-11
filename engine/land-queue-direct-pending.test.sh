#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
queue_script="${LAND_QUEUE_TEST_SCRIPT:-$root/engine/land-queue.sh}"
direct_script="${LAND_DIRECT_TEST_SCRIPT:-$root/engine/land-direct-main.sh}"
trap 'rm -rf -- "$test_env_root"' EXIT
export ZF_LAND_QUEUE_DIR="$test_env_root/queue" ZF_EGRESS_PROXY=http://127.0.0.1:3128 ZF_REPO=test/repo
mkdir -p "$ZF_LAND_QUEUE_DIR/requests" "$ZF_LAND_QUEUE_DIR/logs"
fail() { echo "FAIL $*" >&2; [[ -z "${lander:-}" ]] || kill "$lander" 2>/dev/null || :; exit 1; }
git config --global user.name fixture; git config --global user.email fixture@example.test
printf '#!%s\nexit 3\n' "$BASH" > "$test_env_bin/systemctl"; chmod +x "$test_env_bin/systemctl"

origin="$test_env_root/origin.git" repo="$test_env_root/repo"
git init -q --bare -b main "$origin"
git clone -q "$origin" "$repo" 2>/dev/null
git -C "$repo" checkout -q -b main
printf base > "$repo/f"; git -C "$repo" add f; git -C "$repo" commit -qm base
git -C "$repo" push -q origin main
base="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q -b work
printf feature > "$repo/g"; git -C "$repo" add g; git -C "$repo" commit -qm feature
head="$(git -C "$repo" rev-parse HEAD)"

req() { jq -r "$1" "$ZF_LAND_QUEUE_DIR/requests/$2.json"; }
recover_direct() { [[ "$( source "$queue_script"; queue_recover_direct_pending "$ZF_LAND_QUEUE_DIR"/requests/*.json 2>"$test_env_root/recover.err" )" == 0 ]]; }

replay_3518() {
funcs="$(awk '/^land_process_start_ticks\(\) \{/ {on=1} on {print} on && /^land_register_post_push_range\(\) \{/ {reg=1} on && reg && /^\}$/ {exit}' "$direct_script")"
[[ "$funcs" == *land_register_post_push_range* ]] || fail 'lander registration functions not found'
export FUNCS="$funcs" ENGINE="$root/engine" LANDER_REPO="$repo" LANDER_BASE="$base" LANDER_HEAD="$head"
start_lander() {
  : > "$test_env_root/lander.out"
  bash -c '
    source "$ENGINE/proc.sh"; eval "$FUNCS"
    land_script_dir="$ENGINE" repo_root="$LANDER_REPO"
    land_register_post_push_range "$LANDER_BASE" "$LANDER_HEAD" > "$LANDER_OUT" 2>&1 || exit 9
    exec sleep 120
  ' > /dev/null 2>&1 < /dev/null &
  lander=$!
  for _ in $(seq 100); do grep -q 'registered ticket=' "$test_env_root/lander.out" 2>/dev/null && break; sleep 0.1; done
  ticket="$(sed -n 's/.*registered ticket=\([0-9]*\) .*/\1/p' "$test_env_root/lander.out")"
  [[ "$ticket" =~ ^[0-9]{20}$ ]] || { cat "$test_env_root/lander.out"; fail 'lander did not register'; }
}
export LANDER_OUT="$test_env_root/lander.out"
start_lander
[[ "$(req .lander_pid "$ticket")" == "$lander" ]] || fail "request records pid $(req .lander_pid "$ticket"), not the lander $lander"
cp "$ZF_LAND_QUEUE_DIR/requests/$ticket.json" "$test_env_root/before.json"
recover_direct || fail 'recovery errored'
[[ "$(req .state "$ticket")" == direct-pending-push ]] || fail "recovery changed a live lander's request to $(req .state "$ticket"): $(req .reason "$ticket")"
echo 'PASS recovery leaves the request of a live lander pending'
git -C "$repo" push -q origin work:main
kill "$lander"; wait "$lander" 2>/dev/null || :
recover_direct || fail 'recovery errored'
[[ "$(req .state "$ticket")" == landed ]] || fail "dead lander whose push reached main left the request $(req .state "$ticket")"
echo 'PASS dead lander with the head on origin/main: request landed'
git -C "$origin" update-ref refs/heads/main "$base"
git -C "$repo" fetch -q origin main
printf 'x' > "$repo/h"; git -C "$repo" add h; git -C "$repo" commit -qm second; export LANDER_HEAD="$(git -C "$repo" rev-parse HEAD)"
start_lander
kill "$lander"; wait "$lander" 2>/dev/null || :
recover_direct || fail 'recovery errored'
[[ "$(req .state "$ticket")" == cancelled ]] || fail "dead lander that never pushed left the request $(req .state "$ticket")"
echo 'PASS dead lander that never pushed: request cancelled'
git -C "$repo" checkout -q work
start_lander
kill "$lander"; wait "$lander" 2>/dev/null || :
bash "$queue_script" recover-direct > "$test_env_root/sweep.log" 2>&1 || { cat "$test_env_root/sweep.log"; fail 'recover-direct failed'; }
[[ "$(req .state "$ticket")" == direct-pending-push ]] || fail 'sweep settled a request inside the grace period'
ZF_LAND_QUEUE_DIRECT_MIN_AGE=0 bash "$queue_script" recover-direct > "$test_env_root/sweep.log" 2>&1 || { cat "$test_env_root/sweep.log"; fail 'recover-direct failed'; }
[[ "$(req .state "$ticket")" == cancelled ]] || fail "sweep left a dead lander's request $(req .state "$ticket")"
echo 'PASS recover-direct settles dead landers after the grace period only'

}
replay_3519() {
export ZF_LAND_QUEUE_TRANSIENT_MAX_ATTEMPTS=2
git -C "$repo" checkout -q work
git -C "$origin" update-ref refs/heads/main "$base"
git -C "$repo" fetch -q origin main
ticket2=00000000000000000900
request2="$ZF_LAND_QUEUE_DIR/requests/$ticket2.json"
report2="$test_env_root/report2"; printf 'STATUS: LANDING-QUEUED\n' > "$report2"
head2="$(git -C "$repo" rev-parse HEAD)"
jq -n --arg t "$ticket2" --arg head "$head2" --arg repo "$repo" --arg report "$report2" \
  '{ticket:$t,owner:"direct-main",branch:"work",head_sha:$head,worktree:$repo,owner_worktree:$repo,report:$report,plan_package:"replay",state:"queued"}' > "$request2"
run_queue() { ( source "$queue_script"
  queue_run_lander() {
    printf '%s %s\n' "$base" "$head2" > "$result_dir/range"
    git -C "$1" push -q origin HEAD:main
    echo "land-direct-main: pushed $branch to main" >> "$3"
    echo 'land-direct-main: lock-released ticket=1 hold_ms=1 outcome=exit' >> "$3"
    mv "$origin" "$origin.gone"
    return 3
  }
  queue_run "$request2" ) > "$test_env_root/run.log" 2>&1 || : ; }
unreadable_run() { ( source "$queue_script"; queue_run_lander() { echo 'lander must not run' >&2; return 99; }; queue_run "$request2" ) > "$test_env_root/run.log" 2>&1 || : ; }
run_queue
state2() { jq -r .state "$request2"; }
[[ "$(state2)" != failed ]] || { cat "$test_env_root/run.log"; fail "pushed landing recorded failed after an unreadable verification fetch: $(jq -r .reason "$request2")"; }
echo 'PASS verification fetch failure after a push is not recorded as failed'
for attempt in 1 2 3 4; do
  jq 'del(.retry_after_epoch)' "$request2" > "$request2.tmp" && mv "$request2.tmp" "$request2"
  unreadable_run
  [[ "$(state2)" != failed ]] || { cat "$test_env_root/run.log"; fail "retry $attempt recorded failed while origin/main was unreadable: $(jq -r .reason "$request2")"; }
done
echo 'PASS repeated unreadable origin/main never exhausts a pushed request into failed'
mv "$origin.gone" "$origin"
jq 'del(.retry_after_epoch)' "$request2" > "$request2.tmp" && mv "$request2.tmp" "$request2"
unreadable_run
[[ "$(state2)" == landed ]] || { cat "$test_env_root/run.log"; fail "readable origin/main with the head on it left the request $(state2)"; }
echo 'PASS readable origin/main completes the pushed request as landed'
}
rc=0
( replay_3518 ) || rc=1
( replay_3519 ) || rc=1
exit "$rc"
