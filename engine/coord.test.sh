#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

export ZF_COORD_RELEASED_RETAIN_SECONDS=3600
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/coord.sh"

fail() { printf 'coord.test.sh: %s\n' "$*" >&2; exit 1; }
new_owner="$(coord_new_owner)" || fail 'coord_new_owner failed'
[[ "$new_owner" =~ ^owner-[0-9]+-[0-9]+-[0-9]+-[0-9]+$ ]] || fail 'coord_new_owner returned an invalid owner id'
trial() { printf 'coord.test.sh: trial %s: %s\n' "$1" "$2"; }

lane_clock="$test_env_root/lane-clock"
lane_saved_lease_seconds="$COORD_LEASE_SECONDS"
printf '100\n' > "$lane_clock"
ZF_COORD_CLOCK_FILE="$lane_clock"
COORD_LEASE_SECONDS=10
lane_owner_a="$(coord_new_owner)"
lane_owner_b="$(coord_new_owner)"
coord_lane_acquire merge "$lane_owner_a" 0 || fail 'first merge lane owner could not acquire'
lane_local_record="$(coord_read lane-merge)" || fail 'first merge lane claim could not be read'
jq -e '.key == "lane-merge" and .owner_kind == "lane" and .subject == "merge"
  and .unit == "lane-merge" and .stage == "merge"' <<<"$lane_local_record" >/dev/null \
  || fail "merge lane claim fields are invalid: $lane_local_record"
if coord_lane_acquire merge "$lane_owner_b" 0; then
  fail 'second merge lane owner acquired an occupied lane'
else
  rc=$?
  (( rc == 1 )) || fail "occupied merge lane returned $rc instead of held (1)"
fi
coord_lane_release merge "$lane_owner_a" || fail 'merge lane owner could not release'
coord_lane_acquire merge "$lane_owner_b" 0 || fail 'released merge lane could not be acquired'
coord_lane_release merge "$lane_owner_b" || fail 'second merge lane owner could not release'
coord_lane_acquire merge "$lane_owner_a" 0 || fail 'merge lane could not be reacquired for busy-run check'
if coord_lane_run merge 0 coord_lane_test_environment; then
  fail 'coord_lane_run invoked a callback while the merge lane was held'
else
  rc=$?
  (( rc == 75 && COORD_LANE_BUSY == 1 )) || fail "occupied lane run returned rc=$rc busy=$COORD_LANE_BUSY"
fi
coord_lane_release merge "$lane_owner_a" || fail 'busy-run check could not release merge lane'

coord_lane_acquire main-red "$lane_owner_a" 0 || fail 'main-red lane owner could not acquire'
printf '111\n' > "$lane_clock"
coord_lane_acquire main-red "$lane_owner_b" 0 || fail 'expired main-red lane was not taken over'
coord_lane_release main-red "$lane_owner_b" || fail 'takeover owner could not release main-red lane'
unset ZF_COORD_CLOCK_FILE
COORD_LEASE_SECONDS="$lane_saved_lease_seconds"

coord_lane_test_failure() { return 17; }
if coord_lane_run release 0 coord_lane_test_failure; then
  fail 'lane callback failure was hidden'
else
  rc=$?
  (( rc == 17 )) || fail "lane callback returned $rc instead of 17"
fi
coord_lane_test_temporary_failure() { return 75; }
if coord_lane_run release 0 coord_lane_test_temporary_failure; then
  fail 'lane callback temporary failure was hidden'
else
  rc=$?
  (( rc == 75 && COORD_LANE_BUSY == 0 )) || fail "lane callback temporary failure was reported as lane busy (rc=$rc)"
fi
coord_lane_acquire release "$lane_owner_a" 0 || fail 'lane callback failure leaked its lease'
coord_lane_release release "$lane_owner_a" || fail 'release lane owner could not release'

coord_lane_test_environment() {
  [[ "$ZF_COORD_LANE" == release && -n "$ZF_COORD_LANE_OWNER" ]]
}
coord_lane_run release 0 coord_lane_test_environment || fail 'lane callback did not receive its ownership context'

now="$(date +%s)"
retain_seconds=3600
older="issue-81001"
inside="issue-81002"
live="issue-81003"
legacy="issue-81004"
malformed="issue-81005"

write_claim() {
  local key="$1" owner="$2" expires_at="$3" released_at="$4"
  jq -cn --arg key "$key" --arg owner "$owner" --arg released_at "$released_at" \
    --argjson now "$now" --argjson expires_at "$expires_at" \
    '{version:1,key:$key,owner:(if $owner=="" then null else $owner end),owner_kind:"test",
      subject:$key,unit:"test-unit",stage:"test",acquired_at:$now,renewed_at:$now,expires_at:$expires_at}
     + (if $released_at=="" then {} else
          {last_owner:"fixture-owner",released_at:($released_at|tonumber),release_reason:"released"}
        end)' > "$COORD_DIR/$key.json"
}

mkdir -p "$COORD_DIR"
write_claim "$older" "" 0 "$((now-retain_seconds-10))"
write_claim "$inside" "" 0 "$((now-retain_seconds+60))"
write_claim "$live" "owner-live" "$((now+600))" ""
write_claim "$legacy" "" 0 ""

coord_reap_expired || fail 'claim sweep failed'
[[ ! -e "$COORD_DIR/$older.json" ]] || fail 'released claim older than the retention window was not pruned'
[[ -e "$COORD_DIR/$older.lock" ]] || fail 'pruning removed the per-key lock file'
[[ -e "$COORD_DIR/$inside.json" ]] || fail 'released claim inside the retention window was pruned'
[[ -e "$COORD_DIR/$live.json" ]] || fail 'live claim was pruned'
[[ -e "$COORD_DIR/$legacy.json" ]] || fail 'claim without released_at was pruned'

if coord_read "$older" >/dev/null; then
  fail 'pruned claim did not read as absent before reacquire'
else
  rc=$?
  (( rc == 1 )) || fail "pruned claim read returned $rc instead of absent (1)"
fi
coord_acquire "$older" owner-after-prune test 81001 test-unit test \
  || fail 'claim could not be acquired after pruning'
coord_read "$older" >/dev/null || fail 'reacquired claim was not readable'

printf '{ malformed json\n' > "$COORD_DIR/$malformed.json"
if coord_reap_expired 2>/dev/null; then
  fail 'malformed claim did not keep the sweep fail-closed'
else
  rc=$?
  (( rc == 3 )) || fail "malformed claim sweep returned $rc instead of unknown (3)"
fi
[[ -e "$COORD_DIR/$malformed.json" ]] || fail 'malformed claim was removed'

clock_file="$test_env_root/coord-clock"
printf '123456\n' > "$clock_file"
ZF_COORD_CLOCK_FILE="$clock_file"
[[ "$(coord_now_s)" == 123456 ]] || fail 'coord_now_s ignored the virtual clock file'
printf 'invalid\n' > "$clock_file"
if coord_now_s >/dev/null 2>&1; then fail 'coord_now_s accepted a malformed clock value'; fi
unset ZF_COORD_CLOCK_FILE

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/coord/sim/lib.sh"
sim_world_new "$test_env_root/coord-sim"
sim_host_new A
sim_host_new B
printf '100\n' > "$SIM_WORLD/A.clock"
printf '100\n' > "$SIM_WORLD/B.clock"

coord_remote_run() {
  local host="$1" action="$2"
  shift 2
  sim_as "$host" -- env AGENT_HOME="$SIM_WORLD/hosts/$host" \
    REPO_DIR="$SIM_WORLD/hosts/$host/coord/repo.git" ZF_COORD=on ZF_HOST_ID="$host" \
    ZF_COORD_LEASE_SECONDS=10 ZF_COORD_CLOCK_FILE="$SIM_WORLD/$host.clock" \
    ZF_COORD_TEST_RACE_DIR="${ZF_COORD_TEST_RACE_DIR:-}" ZF_COORD_TEST_RACE_KEY="${ZF_COORD_TEST_RACE_KEY:-}" \
    ZF_COORD_TEST_FETCH_RACE_DIR="${ZF_COORD_TEST_FETCH_RACE_DIR:-}" \
    bash -c '
      source "$SIM_ENGINE_DIR/coord.sh"
      source "$SIM_ENGINE_DIR/coord-remote.sh"
      git() {
        local status=0 push=0 arg
        for arg in "$@"; do [[ "$arg" == push ]] && push=1; done
        command git "$@" || status=$?
        if (( push == 1 && status == 0 )) && [[ "${ZF_COORD_TEST_DROP_ACK:-0}" == 1 ]]; then
          ZF_COORD_TEST_DROP_ACK=0
          return 1
        fi
        return "$status"
      }
      git_fetch_bounded() {
        local repo="$1" attempt
        shift
        if [[ -n "${ZF_COORD_TEST_FETCH_RACE_DIR:-}" && "${1:-}" == "+refs/claims/lane-merge:refs/seen/claims/lane-merge" ]]; then
          : > "$ZF_COORD_TEST_FETCH_RACE_DIR/$ZF_HOST_ID.ready"
          for ((attempt = 0; attempt < 1000; attempt++)); do
            [[ -e "$ZF_COORD_TEST_FETCH_RACE_DIR/go" ]] && break
            sleep 0.01
          done
          [[ -e "$ZF_COORD_TEST_FETCH_RACE_DIR/go" ]] || return 3
        fi
        git -C "$repo" fetch --quiet origin "$@"
      }
      action="$1"
      shift
      coord_ticket_probe() {
        coord_assert_owned "$ZF_COORD_SCOPE" >/dev/null || return $?
        printf "%s|%s\n" "$ZF_COORD_SCOPE" "$ZF_COORD_OWNER"
      }
      race_action=0
      if [[ "$action" == acquire && "${1:-}" == "${ZF_COORD_TEST_RACE_KEY:-}" && -n "${ZF_COORD_TEST_RACE_DIR:-}" ]]; then
        race_action=1
      elif [[ "$action" == lane-acquire && "lane-${1:-}" == "${ZF_COORD_TEST_RACE_KEY:-}" && -n "${ZF_COORD_TEST_RACE_DIR:-}" ]]; then
        race_action=1
      fi
      if (( race_action )); then
        : > "$ZF_COORD_TEST_RACE_DIR/$ZF_HOST_ID.ready"
        for ((attempt = 0; attempt < 1000; attempt++)); do
          [[ -e "$ZF_COORD_TEST_RACE_DIR/go" ]] && break
          sleep 0.01
        done
        [[ -e "$ZF_COORD_TEST_RACE_DIR/go" ]] || exit 3
      fi
      case "$action" in
        read) coord_read "$@" ;;
        acquire) coord_acquire "$@" ;;
        held) [[ -r "$AGENT_HOME/coord/held/$1" ]] && cat -- "$AGENT_HOME/coord/held/$1" ;;
        batch) coord_acquire_many "$@" ;;
        lost-ack) ZF_COORD_TEST_DROP_ACK=1; coord_acquire "$@" ;;
        renew) coord_renew "$@" ;;
        release) coord_release "$@" ;;
        lane-acquire) coord_lane_acquire "$@" ;;
        lane-release) coord_lane_release "$@" ;;
        assert) coord_assert_owned "$@" ;;
        with-ticket) coord_with_ticket "$1" -- coord_ticket_probe ;;
        manual-enter) coord_enter "$1" "$2" && coord_ticket_probe ;;
        init) coord_init ;;
        refresh) coord_refresh ;;
      esac
    ' _ "$action" "$@"
}

coord_remote_publish() {
  local key="$1" record="$2" blob tree commit
  blob="$(printf '%s\n' "$record" | "$SIM_REAL_GIT" --git-dir="$SIM_REMOTE" hash-object -w --stdin)"
  tree="$(printf '100644 blob %s\tclaim.json\n' "$blob" | "$SIM_REAL_GIT" --git-dir="$SIM_REMOTE" mktree)"
  commit="$(GIT_AUTHOR_NAME=zenoforge-coord GIT_AUTHOR_EMAIL=coord@localhost \
    GIT_COMMITTER_NAME=zenoforge-coord GIT_COMMITTER_EMAIL=coord@localhost \
    "$SIM_REAL_GIT" --git-dir="$SIM_REMOTE" commit-tree "$tree" -m "claim $key")"
  "$SIM_REAL_GIT" --git-dir="$SIM_REMOTE" update-ref "refs/claims/$key" "$commit"
}

trial 1 'remote init, refresh, and owned read'
coord_remote_run A init || fail 'coord_init wrapper failed'
coord_remote_run A refresh || fail 'coord_refresh wrapper failed'

valid_remote="issue-81005"
valid_record="$(jq -cn --arg key "$valid_remote" \
  '{proto:1,version:1,key:$key,owner:"owner-a",owner_kind:"test",subject:$key,unit:"test-unit",stage:"test",expires_at:200}')"
coord_remote_publish "$valid_remote" "$valid_record"
valid_read="$(coord_remote_run A read "$valid_remote")" \
  || fail "valid remote claim did not read as owned: $valid_read"
[[ $(jq -r '.owner' <<<"$valid_read") == owner-a ]] || fail 'valid remote claim lost its owner'
printf 'invalid\n' > "$SIM_WORLD/B.clock"
if coord_remote_run B read "$valid_remote" >/dev/null 2>&1; then
  fail 'remote claim read succeeded with an invalid clock'
else
  rc=$?
  (( rc == 3 )) || fail "remote claim clock failure returned $rc instead of unknown (3)"
fi
printf '100\n' > "$SIM_WORLD/B.clock"
trial 2 'initial quiet observation does not take over'
if coord_remote_run B acquire "$valid_remote" owner-b test "$valid_remote" unit-b implement; then
  fail 'claim was taken over before an observation interval'
else
  rc=$?
  (( rc == 1 )) || fail "first quiet-claim read returned $rc instead of held (1)"
fi
trial 3 'incomplete lease observation does not take over'
printf '105\n' > "$SIM_WORLD/B.clock"
if coord_remote_run B acquire "$valid_remote" owner-b test "$valid_remote" unit-b implement; then
  fail 'claim was taken over before the lease interval'
else
  rc=$?
  (( rc == 1 )) || fail "second quiet-claim read returned $rc instead of held (1)"
fi
trial 4 'unchanged claim is taken over after a full observation lease'
printf '110\n' > "$SIM_WORLD/B.clock"
coord_remote_run B acquire "$valid_remote" owner-b test "$valid_remote" unit-b implement \
  || fail 'unchanged claim was not taken over after a full observation lease'
taken_over="$(coord_remote_run A read "$valid_remote")" || fail 'taken-over claim could not be read'
[[ $(jq -r '.owner' <<<"$taken_over") == owner-b ]] || fail 'takeover did not publish the new owner'
[[ $(jq -r '.generation' <<<"$taken_over") == 2 ]] || fail 'takeover did not increment generation'

trial 5 'too-new proto reads as unknown'
too_new="issue-81006"
too_new_record="$(jq -cn --arg key "$too_new" \
  '{proto:2,version:1,key:$key,owner:"owner-a",owner_kind:"test",subject:$key,unit:"test-unit",stage:"test",expires_at:200}')"
coord_remote_publish "$too_new" "$too_new_record"
if coord_remote_run A read "$too_new" >/dev/null 2>&1; then
  fail 'too-new remote claim read as owned'
else
  rc=$?
  (( rc == 3 )) || fail "too-new remote claim read returned $rc instead of unknown (3)"
fi

trial 6 'malformed record reads as unknown'
malformed_remote="issue-81007"
malformed_record="$(jq -cn --arg key "$malformed_remote" \
  '{version:1,key:$key,owner:"owner-a",subject:$key,unit:"test-unit",stage:"test",expires_at:200}')"
coord_remote_publish "$malformed_remote" "$malformed_record"
if coord_remote_run A read "$malformed_remote" >/dev/null 2>&1; then
  fail 'malformed remote claim read as owned'
else
  rc=$?
  (( rc == 3 )) || fail "malformed remote claim read returned $rc instead of unknown (3)"
fi

missing_owner_remote="issue-81014"
missing_owner_record="$(jq -cn --arg key "$missing_owner_remote" \
  '{version:1,key:$key,owner_kind:"test",subject:$key,unit:"test-unit",stage:"test",expires_at:200}')"
coord_remote_publish "$missing_owner_remote" "$missing_owner_record"
if coord_remote_run A read "$missing_owner_remote" >/dev/null 2>&1; then
  fail 'remote claim without owner read as free or owned'
else
  rc=$?
  (( rc == 3 )) || fail "remote claim without owner read returned $rc instead of unknown (3)"
fi
if coord_remote_run B acquire "$missing_owner_remote" owner-b test "$missing_owner_remote" unit-b implement; then
  fail 'remote claim without owner was replaced'
else
  rc=$?
  (( rc == 3 )) || fail "acquire with missing owner returned $rc instead of unknown (3)"
fi

trial 7 'long observation gap resets the takeover interval'
gap_key="issue-81008"
gap_record="$(jq -cn --arg key "$gap_key" \
  '{proto:1,version:1,key:$key,owner:"owner-a",owner_kind:"test",subject:$key,unit:"test-unit",stage:"test",generation:1,expires_at:200}')"
coord_remote_publish "$gap_key" "$gap_record"
if coord_remote_run B acquire "$gap_key" owner-b test "$gap_key" unit-b implement; then fail 'first gap observation took over'; else rc=$?; (( rc == 1 )) || fail "first gap observation returned $rc"; fi
printf '106\n' > "$SIM_WORLD/B.clock"
if coord_remote_run B acquire "$gap_key" owner-b test "$gap_key" unit-b implement; then fail 'claim took over across an observation gap'; else rc=$?; (( rc == 1 )) || fail "gap reset returned $rc"; fi
printf '111\n' > "$SIM_WORLD/B.clock"
if coord_remote_run B acquire "$gap_key" owner-b test "$gap_key" unit-b implement; then fail 'gap reset did not restart the observation lease'; else rc=$?; (( rc == 1 )) || fail "post-gap observation returned $rc"; fi
printf '116\n' > "$SIM_WORLD/B.clock"
coord_remote_run B acquire "$gap_key" owner-b test "$gap_key" unit-b implement || fail 'claim did not become takeable after a complete post-gap observation lease'

trial 8 'backward clock step resets the takeover interval'
backward_key="issue-81009"
backward_record="$(jq -cn --arg key "$backward_key" \
  '{proto:1,version:1,key:$key,owner:"owner-a",owner_kind:"test",subject:$key,unit:"test-unit",stage:"test",generation:1,expires_at:300}')"
coord_remote_publish "$backward_key" "$backward_record"
printf '200\n' > "$SIM_WORLD/B.clock"
if coord_remote_run B acquire "$backward_key" owner-b test "$backward_key" unit-b implement; then fail 'first backward-clock observation took over'; else rc=$?; (( rc == 1 )) || fail "first backward-clock observation returned $rc"; fi
printf '205\n' > "$SIM_WORLD/B.clock"
if coord_remote_run B acquire "$backward_key" owner-b test "$backward_key" unit-b implement; then fail 'second backward-clock observation took over'; else rc=$?; (( rc == 1 )) || fail "second backward-clock observation returned $rc"; fi
printf '204\n' > "$SIM_WORLD/B.clock"
if coord_remote_run B acquire "$backward_key" owner-b test "$backward_key" unit-b implement; then fail 'claim took over after a backward clock step'; else rc=$?; (( rc == 1 )) || fail "backward-clock reset returned $rc"; fi
printf '209\n' > "$SIM_WORLD/B.clock"
if coord_remote_run B acquire "$backward_key" owner-b test "$backward_key" unit-b implement; then fail 'backward-clock reset did not restart the observation lease'; else rc=$?; (( rc == 1 )) || fail "post-backward observation returned $rc"; fi
printf '214\n' > "$SIM_WORLD/B.clock"
coord_remote_run B acquire "$backward_key" owner-b test "$backward_key" unit-b implement || fail 'claim did not become takeable after a complete post-step observation lease'

trial 9 'lost push acknowledgement resolves by remote readback'
lost_ack_key="issue-81010"
coord_remote_run A lost-ack "$lost_ack_key" owner-ack test "$lost_ack_key" unit-a implement \
  || fail 'acquire did not resolve a lost push acknowledgement by readback'
lost_ack_record="$(coord_remote_run B read "$lost_ack_key")" || fail 'lost-ack claim was not readable'
[[ $(jq -r '.owner' <<<"$lost_ack_record") == owner-ack ]] || fail 'lost-ack readback did not confirm the writer owner'
held_record="$(coord_remote_run A held "$lost_ack_key")" || fail 'successful acquire did not create a held entry'
[[ $(jq -r '.owner' <<<"$held_record") == owner-ack ]] || fail 'held entry owner does not match the acquired claim'
trial 10 'held entry follows renewal and release'
coord_remote_run A renew "$lost_ack_key" owner-ack || fail 'owned remote claim did not renew'
held_record="$(coord_remote_run A held "$lost_ack_key")" || fail 'renew removed the held entry'
[[ $(jq -r '.owner' <<<"$held_record") == owner-ack ]] || fail 'renewed held entry owner changed'
coord_remote_run A release "$lost_ack_key" owner-ack || fail 'owned remote claim did not release'
if coord_remote_run A held "$lost_ack_key" >/dev/null 2>&1; then fail 'release did not remove the held entry'; fi

trial 11 'partial batch rolls back prior acquired claims'
batch_blocked="issue-81012"
batch_blocked_record="$(jq -cn --arg key "$batch_blocked" \
  '{proto:1,version:1,key:$key,owner:"owner-a",owner_kind:"test",subject:$key,unit:"test-unit",stage:"test",generation:1,expires_at:300}')"
coord_remote_publish "$batch_blocked" "$batch_blocked_record"
if batch_output="$(coord_remote_run B batch owner-b test unit-b implement 81011 81012)"; then
  fail 'partial remote batch succeeded despite a held member'
else
  rc=$?
  (( rc == 1 )) || fail "partial remote batch returned $rc instead of held (1): $batch_output"
fi
if coord_remote_run A read issue-81011 >/dev/null 2>&1; then
  fail 'partial remote batch did not release its first acquired member'
else
  rc=$?
  (( rc == 1 )) || fail "partial remote batch rollback read returned $rc instead of free (1)"
fi

trial 12 'twenty concurrent acquirers produce one winner'
race_key="issue-81013"
race_dir="$SIM_WORLD/coord-race"
mkdir -p "$race_dir"
race_hosts=()
race_pids=()
for ((i = 1; i <= 20; i++)); do
  race_host="race-$i"
  sim_host_new "$race_host"
  printf '300\n' > "$SIM_WORLD/$race_host.clock"
  race_hosts+=("$race_host")
done
export ZF_COORD_TEST_RACE_DIR="$race_dir" ZF_COORD_TEST_RACE_KEY="$race_key"
for race_host in "${race_hosts[@]}"; do
  coord_remote_run "$race_host" acquire "$race_key" "owner-$race_host" test "$race_key" "unit-$race_host" implement \
    > "$SIM_WORLD/$race_host.out" 2>&1 &
  race_pids+=("$!")
done
for race_host in "${race_hosts[@]}"; do
  sim_wait_for "$race_dir/$race_host.ready" || fail "20-way acquirer $race_host did not reach the compare-and-swap barrier: $(<"$SIM_WORLD/$race_host.out")"
done
: > "$race_dir/go"
race_winners=0
for race_pid in "${race_pids[@]}"; do
  if wait "$race_pid"; then
    race_winners=$((race_winners + 1))
  else
    rc=$?
    (( rc == 1 )) || fail "20-way acquirer returned $rc instead of held (1)"
  fi
done
[[ $race_winners == 1 ]] || fail "20-way race produced $race_winners winners instead of one"
unset ZF_COORD_TEST_RACE_DIR ZF_COORD_TEST_RACE_KEY

ticket_scope_output="$(coord_remote_run A with-ticket issue-81015)" \
  || fail 'ticket-scoped write did not acquire and assert its claim'
[[ "$ticket_scope_output" == ticket:issue-81015\|* ]] \
  || fail "ticket-scoped write received the wrong scope: $ticket_scope_output"
if coord_remote_run A read issue-81015 >/dev/null 2>&1; then
  fail 'ticket-scoped write left its temporary claim owned'
else
  rc=$?
  (( rc == 1 )) || fail "ticket-scoped write release returned claim status $rc instead of absent (1)"
fi

coord_remote_run A acquire issue-81016 owner-held sweep issue-81016 sweep triage \
  || fail 'could not create the held claim for the ticket-scope refusal case'
if coord_remote_run B with-ticket issue-81016 >/dev/null 2>&1; then
  fail 'ticket-scoped write ran while another host owned the ticket'
else
  rc=$?
  (( rc == 1 )) || fail "ticket-scope refusal returned $rc instead of held (1)"
fi

manual_entry_output="$(coord_remote_run A manual-enter 81017 triage)" \
  || fail 'manual ticket entry did not acquire and assert its claim'
[[ "$manual_entry_output" == ticket:issue-81017\|* ]] \
  || fail "manual entry received the wrong scope: $manual_entry_output"
coord_remote_run A acquire issue-81018 owner-held manual-worker 81018 manual-triage-81018 triage \
  || fail 'could not create the held claim for the manual-entry refusal case'
if coord_remote_run B manual-enter 81018 triage >/dev/null 2>&1; then
  fail 'manual entry proceeded while another host owned the ticket'
else
  rc=$?
  (( rc == 1 )) || fail "manual-entry refusal returned $rc instead of held (1)"
fi
trial 13 'an expired lane claim is taken over with a new generation'
coord_remote_run A lane-acquire main-red lane-dead-owner 0 || fail 'host A could not acquire the main-red lane'
printf '111\n' > "$SIM_WORLD/B.clock"
if coord_remote_run B lane-acquire main-red lane-live-owner 0; then
  fail 'host B took over the main-red lane before its observation lease'
else
  rc=$?
  (( rc == 1 )) || fail "first lane takeover observation returned $rc instead of held (1)"
fi
printf '116\n' > "$SIM_WORLD/B.clock"
if coord_remote_run B lane-acquire main-red lane-live-owner 0; then
  fail 'host B took over the main-red lane before a full observation lease'
else
  rc=$?
  (( rc == 1 )) || fail "half-lease lane observation returned $rc instead of held (1)"
fi
printf '121\n' > "$SIM_WORLD/B.clock"
coord_remote_run B lane-acquire main-red lane-live-owner 0 || fail 'host B could not take over the expired main-red lane'
lane_takeover_record="$(coord_remote_run B read lane-main-red)" || fail 'taken-over main-red lane claim could not be read'
jq -e '.owner == "lane-live-owner" and .owner_kind == "lane" and .generation == 2
  and .taken_from.owner == "lane-dead-owner"' <<<"$lane_takeover_record" >/dev/null \
  || fail "main-red lane takeover record is invalid: $lane_takeover_record"
coord_remote_run B lane-release main-red lane-live-owner || fail 'host B could not release the recovered main-red lane'

lane_race_fail() {
  local directory="$1" message="$2" host record held
  for host in A B; do
    record="$("$SIM_REAL_GIT" -C "$SIM_WORLD/hosts/$host/coord/repo.git" \
      show refs/seen/claims/lane-merge:claim.json 2>/dev/null)" || record='<no cached claim>'
    if [[ -r "$SIM_WORLD/hosts/$host/coord/held/lane-merge" ]]; then
      held="$(<"$SIM_WORLD/hosts/$host/coord/held/lane-merge")"
    else
      held='<no held claim>'
    fi
    printf 'coord.test.sh: host %s observed claim: %s\ncoord.test.sh: host %s held claim: %s\n' \
      "$host" "$record" "$host" "$held" >&2
    if [[ -r "$directory/$host.out" ]]; then
      printf 'coord.test.sh: host %s output:\n' "$host" >&2
      cat "$directory/$host.out" >&2
    fi
  done
  record="$("$SIM_REAL_GIT" --git-dir="$SIM_REMOTE" show refs/claims/lane-merge:claim.json 2>/dev/null)" \
    || record='<no remote claim>'
  printf 'coord.test.sh: remote claim: %s\n' "$record" >&2
  fail "$message"
}

lane_race_check() {
  local directory="$1" name="$2" rc_a="$3" rc_b="$4" owner_a="$5" owner_b="$6"
  local winner loser expected record held
  [[ ( "$rc_a" == 0 && ( "$rc_b" == 1 || "$rc_b" == 3 ) ) || \
     ( "$rc_b" == 0 && ( "$rc_a" == 1 || "$rc_a" == 3 ) ) ]] \
    || lane_race_fail "$directory" "$name returned A=$rc_a B=$rc_b instead of one winner"
  if [[ "$rc_a" == 0 ]]; then
    winner=A loser=B expected="$owner_a"
  else
    winner=B loser=A expected="$owner_b"
  fi
  record="$(coord_remote_run A read lane-merge)" \
    || lane_race_fail "$directory" "$name claim could not be read"
  jq -e --arg owner "$expected" '.owner == $owner and .owner_kind == "lane" and .key == "lane-merge"
    and .subject == "merge" and .unit == "lane-merge"' <<<"$record" >/dev/null \
    || lane_race_fail "$directory" "$name did not publish the winner's claim: $record"
  held="$SIM_WORLD/hosts/$winner/coord/held/lane-merge"
  if [[ ! -r "$held" ]] || ! jq -e --arg owner "$expected" '.owner == $owner' "$held" >/dev/null; then
    lane_race_fail "$directory" "$name did not record the winner's held claim"
  fi
  [[ ! -e "$SIM_WORLD/hosts/$loser/coord/held/lane-merge" ]] \
    || lane_race_fail "$directory" "$name recorded a held claim for the other host"
}

trial 14a 'a claim changed between lookup and fetch still has one winner'
lane_fetch_race_dir="$SIM_WORLD/lane-fetch-race"
mkdir -p "$lane_fetch_race_dir"
coord_remote_run A lane-acquire merge owner-before-fetch-race 0 || fail 'could not prepare the released lane claim'
coord_remote_run A lane-release merge owner-before-fetch-race || fail 'could not release the lane claim before the fetch race'
ZF_COORD_TEST_FETCH_RACE_DIR="$lane_fetch_race_dir" coord_remote_run A lane-acquire merge owner-fetch-A 0 \
  >"$lane_fetch_race_dir/A.out" 2>&1 &
lane_fetch_pid_a=$!
sim_wait_for "$lane_fetch_race_dir/A.ready" \
  || lane_race_fail "$lane_fetch_race_dir" 'host A did not reach the claim fetch barrier'
lane_fetch_rc_b=0
coord_remote_run B lane-acquire merge owner-fetch-B 0 >"$lane_fetch_race_dir/B.out" 2>&1 || lane_fetch_rc_b=$?
: > "$lane_fetch_race_dir/go"
lane_fetch_rc_a=0
wait "$lane_fetch_pid_a" || lane_fetch_rc_a=$?
[[ "$lane_fetch_rc_a" == 3 && "$lane_fetch_rc_b" == 0 ]] \
  || lane_race_fail "$lane_fetch_race_dir" "forced lane race returned A=$lane_fetch_rc_a B=$lane_fetch_rc_b instead of A=3 B=0"
lane_race_check "$lane_fetch_race_dir" 'forced lane race' "$lane_fetch_rc_a" "$lane_fetch_rc_b" owner-fetch-A owner-fetch-B
coord_remote_run B lane-release merge owner-fetch-B \
  || lane_race_fail "$lane_fetch_race_dir" 'host B could not release the lane after the fetch race'

trial 14 'one hundred two-host lane races have one owner each'
lane_race_dir="$SIM_WORLD/lane-race"
mkdir -p "$lane_race_dir"
for ((lane_trial = 1; lane_trial <= 100; lane_trial++)); do
  rm -f -- "$lane_race_dir/A.ready" "$lane_race_dir/B.ready" "$lane_race_dir/go"
  export ZF_COORD_TEST_RACE_DIR="$lane_race_dir" ZF_COORD_TEST_RACE_KEY=lane-merge
  coord_remote_run A lane-acquire merge "owner-A-$lane_trial" 0 >"$lane_race_dir/A.out" 2>&1 &
  lane_pid_a=$!
  coord_remote_run B lane-acquire merge "owner-B-$lane_trial" 0 >"$lane_race_dir/B.out" 2>&1 &
  lane_pid_b=$!
  sim_wait_for "$lane_race_dir/A.ready" || lane_race_fail "$lane_race_dir" "lane race $lane_trial host A did not reach the barrier"
  sim_wait_for "$lane_race_dir/B.ready" || lane_race_fail "$lane_race_dir" "lane race $lane_trial host B did not reach the barrier"
  : > "$lane_race_dir/go"
  lane_rc_a=0
  lane_rc_b=0
  wait "$lane_pid_a" || lane_rc_a=$?
  wait "$lane_pid_b" || lane_rc_b=$?
  lane_race_check "$lane_race_dir" "lane race $lane_trial" "$lane_rc_a" "$lane_rc_b" \
    "owner-A-$lane_trial" "owner-B-$lane_trial"
  if [[ "$lane_rc_a" == 0 ]]; then
    coord_remote_run A lane-release merge "owner-A-$lane_trial" \
      || lane_race_fail "$lane_race_dir" "lane race $lane_trial host A could not release"
  else
    coord_remote_run B lane-release merge "owner-B-$lane_trial" \
      || lane_race_fail "$lane_race_dir" "lane race $lane_trial host B could not release"
  fi
done
unset ZF_COORD_TEST_RACE_DIR ZF_COORD_TEST_RACE_KEY

printf 'coord.test.sh: PASS\n'
