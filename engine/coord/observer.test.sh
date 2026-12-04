#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$test_env_root/coord-observer"
remote="$fixture/remote.git"
repo="$fixture/repo"
agent_a="$fixture/agent-a"
agent_b="$fixture/agent-b"
observer="$fixture/observer"
clock="$fixture/clock"
mkdir -p "$repo"
git init --bare --quiet "$remote"
git -C "$repo" init --quiet
git -C "$repo" remote add origin "$remote"
now="$(date -u +%s)"
printf '%s\n' "$now" > "$clock"

run_coord() {
  local coord_home="${ZF_COORD_TEST_HOME:-$observer}"
  env AGENT_HOME="$coord_home" ZF_COORD=on ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$engine" \
    ZF_HOST_ID=test-observer ZF_COORD_CLOCK_FILE="$clock" \
    bash -c 'source "$ZF_ENGINE_DIR/config.sh"; REPO_DIR="$ZF_REPO_DIR"; source "$ZF_ENGINE_DIR/lib.d/transport.sh"; coord_source_if_enabled; "$@"' _ "$@"
}

write_ref() {
  local filename="$1" ref="$2" contents="$3" blob tree commit
  blob="$(printf '%s\n' "$contents" | git --git-dir="$remote" hash-object -w --stdin)"
  tree="$(printf '100644 blob %s\t%s\n' "$blob" "$filename" | git --git-dir="$remote" mktree)"
  commit="$(GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
    git --git-dir="$remote" commit-tree "$tree" -m fixture)"
  git --git-dir="$remote" update-ref "$ref" "$commit"
}

fresh_at="$((now - 60))"
stale_at="$((now - 240))"
write_ref claim.json refs/claims/event-fixture \
  '{"proto":1,"version":1,"key":"event-fixture","owner":null,"owner_kind":"event","subject":"fixture","unit":"event-fixture","stage":"alert","expires_at":0}'
write_ref control.json refs/coord/control '{"proto":1,"primary":null,"drain":[],"min_proto":1}'
write_ref worker.json refs/status/test-live \
  "$(jq -cn --argjson at "$fresh_at" '{proto:1,host:"test-live",instance:"live-instance",heartbeat_at:$at,draining:false,caps:{os:"linux",arch:"x86_64",cli:{gh:"ok"}}}')"
write_ref worker.json refs/status/test-stale \
  "$(jq -cn --argjson at "$stale_at" '{proto:1,host:"test-stale",instance:"stale-instance",heartbeat_at:$at,draining:false,caps:{os:"linux",arch:"x86_64",cli:{gh:"ok"}}}')"
write_ref worker.json refs/status/test-bad '{"proto":1,"host":"wrong"}'
run_coord coord_acquire issue-123 owner-test test-worker 123 zf-implement-123 implement

snapshot="$(run_coord coord_observer_snapshot_json)"
jq -e '.claims_readable and any(.claims[]; .issue == 123 and .stage == "implement")
  and any(.peers[]; .host == "test-live" and .state == "live")
  and any(.peers[]; .host == "test-stale" and .state == "stale")
  and any(.peers[]; .host == "test-bad" and .state == "unreadable")' <<< "$snapshot" >/dev/null

run_alert() {
  local agent="$1" host="$2"
  env AGENT_HOME="$agent" ZF_COORD=on ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$engine" ZF_HOST_ID="$host" \
    bash -c 'source "$ZF_ENGINE_DIR/lib.sh"; supervisor_inbox_append cross-host-alert "same repository alert"'
}
run_alert "$agent_a" test-alert-a
run_alert "$agent_b" test-alert-b
[[ "$(wc -l < "$agent_a/supervisor-inbox" | tr -d '[:space:]')" == 1 ]]
[[ ! -s "$agent_b/supervisor-inbox" ]]
