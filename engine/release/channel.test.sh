#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

engine_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
channel_script="$engine_dir/release/channel.sh"
store="$test_env_root/channel-store.git"
host_a="$test_env_root/host-a"
host_b="$test_env_root/host-b"
target="$test_env_root/target"
stable=$(printf '1%.0s' {1..40})
candidate=$(printf '2%.0s' {1..40})
promoted=$(printf '3%.0s' {1..40})
later=$(printf '4%.0s' {1..40})
mkdir -p "$host_a" "$host_b" "$target"
git init --bare -q "$store"
printf 'target pin stays untouched\n' > "$target/engine-pin"
git init -q "$target"
git -C "$target" config user.name fixture
git -C "$target" config user.email fixture@example.invalid
git -C "$target" add engine-pin
git -C "$target" commit -qm fixture
target_head=$(git -C "$target" rev-parse HEAD)

export ZF_ENGINE_CHANNEL_REMOTE="$store"
default_sha=$(git -C "$engine_dir" rev-parse --verify HEAD)
[[ "$(bash "$channel_script" resolve stable)" == "$default_sha" ]]
[[ "$(bash "$channel_script" resolve candidate)" == "$default_sha" ]]
bash "$channel_script" init "$stable" "$candidate" 'initial shared release channels'

resolved_a=$(AGENT_HOME="$host_a" ZF_STATE_HOME="$host_a/state" ZF_REPO_DIR="$target" ZF_ENGINE_PIN_FILE="$host_a/state/engine-pin" \
  GIT_DIR="$target/.git" GIT_WORK_TREE="$target" bash "$channel_script" resolve stable)
resolved_b=$(AGENT_HOME="$host_b" ZF_STATE_HOME="$host_b/state" ZF_REPO_DIR="$target" ZF_ENGINE_PIN_FILE="$host_b/state/engine-pin" \
  GIT_DIR="$target/.git" GIT_WORK_TREE="$target" bash "$channel_script" resolve stable)
[[ "$resolved_a" == "$stable" && "$resolved_b" == "$stable" ]]
store_key=$(printf '%s' "$store" | cksum)
store_key=${store_key%% *}
cache_a="$host_a/state/release-channel/$store_key/repo.git"
cache_b="$host_b/state/release-channel/$store_key/repo.git"
[[ -f "$cache_a/config" && -f "$cache_b/config" ]]
[[ "$(git --git-dir="$cache_a" rev-parse refs/engine/release-channels)" == \
  "$(git --git-dir="$cache_b" rev-parse refs/engine/release-channels)" ]]
[[ ! -e "$host_a/state/engine-pin" && ! -e "$host_b/state/engine-pin" ]]
[[ "$(cat "$target/engine-pin")" == 'target pin stays untouched' ]]
[[ "$(git -C "$target" rev-parse HEAD)" == "$target_head" && -z "$(git -C "$target" status --porcelain)" ]]

if bash "$channel_script" resolve preview >/dev/null 2>&1; then
  echo 'channel.test.sh: unknown channel was accepted' >&2
  exit 1
fi
if bash "$channel_script" resolve ../stable >/dev/null 2>&1; then
  echo 'channel.test.sh: malformed channel was accepted' >&2
  exit 1
fi
if bash "$channel_script" promote preview "$promoted" 'unknown release channel' >/dev/null 2>&1; then
  echo 'channel.test.sh: promotion accepted an unknown channel' >&2
  exit 1
fi
[[ "$(ZF_ENGINE_CHANNEL_REMOTE="$test_env_root/missing.git" bash "$channel_script" resolve "$stable")" == "$stable" ]]

malformed_store="$test_env_root/malformed-store.git"
git init --bare -q "$malformed_store"
malformed_record=$(jq -cn --arg stable "$stable" --arg candidate "$candidate" \
  '{version:1,channels:{stable:$stable,candidate:$candidate,preview:$candidate},history:[]}')
malformed_blob=$(printf '%s\n' "$malformed_record" | git --git-dir="$malformed_store" hash-object -w --stdin)
malformed_tree=$(printf '100644 blob %s\tchannels.json\n' "$malformed_blob" | git --git-dir="$malformed_store" mktree)
malformed_commit=$(GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid \
  GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
  git --git-dir="$malformed_store" commit-tree "$malformed_tree" -m fixture)
git --git-dir="$malformed_store" update-ref refs/engine/release-channels "$malformed_commit"
if ZF_ENGINE_CHANNEL_REMOTE="$malformed_store" bash "$channel_script" resolve stable >/dev/null 2>&1; then
  echo 'channel.test.sh: malformed channel record was accepted' >&2
  exit 1
fi

bash "$channel_script" promote candidate "$promoted" 'promote tested candidate'
record=$(bash "$channel_script" show)
promotion_id=$(jq -r '[.history[] | select(.operation == "promote" and .channel == "candidate")][-1].id' <<<"$record")
[[ "$(bash "$channel_script" resolve candidate)" == "$promoted" ]]
[[ "$(jq -r '.history[-1].reason' <<<"$record")" == 'promote tested candidate' ]]

bash "$channel_script" rollback candidate "$promotion_id" 'roll back failed candidate'
[[ "$(bash "$channel_script" resolve candidate)" == "$candidate" ]]
record=$(bash "$channel_script" show)
jq -e --argjson id "$promotion_id" --arg from "$promoted" --arg to "$candidate" \
  'any(.history[]; .operation == "rollback" and .rollback_of == $id and .from_sha == $from and .to_sha == $to)' \
  <<<"$record" >/dev/null
bash "$channel_script" promote candidate "$later" 'promote another candidate'
later_id=$(jq -r '.history[-1].id' <<<"$(bash "$channel_script" show)")
stale_err=$(bash "$channel_script" rollback candidate "$promotion_id" 'repeat the earlier rollback' 2>&1) && {
  echo 'channel.test.sh: stale rollback was accepted' >&2
  exit 1
}
[[ "$stale_err" == *"(promote $later_id)"* && "$stale_err" == *"$later"* ]] || {
  printf 'channel.test.sh: stale rollback refusal does not name the live promotion: %s\n' "$stale_err" >&2
  exit 1
}
[[ "$(bash "$channel_script" resolve candidate)" == "$later" ]]
record=$(bash "$channel_script" show)
rollback_count=$(jq -r --argjson id "$promotion_id" \
  '[.history[] | select(.operation == "rollback" and .rollback_of == $id)] | length' <<<"$record")
[[ "$rollback_count" == 1 && "$(jq -r '.history[-1].id' <<<"$record")" == "$later_id" ]]
bash "$channel_script" rollback candidate "$later_id" 'roll back the live promotion'
[[ "$(bash "$channel_script" resolve candidate)" == "$candidate" ]]

before=$(git --git-dir="$store" rev-parse refs/engine/release-channels)
mkdir -p "$store/hooks"
cat > "$store/hooks/pre-receive" <<'HOOK'
#!/usr/bin/env bash
exit 1
HOOK
chmod +x "$store/hooks/pre-receive"
if bash "$channel_script" promote candidate "$promoted" 'rejected write'; then
  echo 'channel.test.sh: rejected channel write succeeded' >&2
  exit 1
fi
[[ "$(git --git-dir="$store" rev-parse refs/engine/release-channels)" == "$before" ]]
[[ "$(bash "$channel_script" resolve candidate)" == "$candidate" ]]

printf 'channel.test.sh: PASS\n'
