#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

engine_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
channel_script="$engine_dir/release/channel.sh"
pin_script="$engine_dir/engine-pin.sh"
store="$test_env_root/channel-store.git"
stable=$(printf '1%.0s' {1..40})
candidate=$(printf '2%.0s' {1..40})
promoted=$(printf '3%.0s' {1..40})
exact=$(printf '4%.0s' {1..40})

resolve_for() {
  AGENT_HOME="$test_env_root/$1" ZF_STATE_HOME="$test_env_root/$1/state" \
    ZF_ENGINE_PIN_FILE="$test_env_root/$1/state/engine-pin" ZF_BUILD_ENGINE="$2" \
    bash "$pin_script" desired <<<'{"engine":"ignored"}'
}
selection_for() {
  AGENT_HOME="$test_env_root/$1" ZF_STATE_HOME="$test_env_root/$1/state" \
    ZF_BUILD_ENGINE="$2" bash "$pin_script" selection
}
for target in target-channel target-exact; do
  mkdir -p "$test_env_root/$target"
  git init -q "$test_env_root/$target"
  printf 'engine pin owned by target\n' > "$test_env_root/$target/engine-pin"
  git -C "$test_env_root/$target" add engine-pin
  git -C "$test_env_root/$target" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm fixture
done
targets_before=$(cat "$test_env_root"/target-*/engine-pin | cksum)

git init --bare -q "$store"
export ZF_ENGINE_CHANNEL_REMOTE="$store"
bash "$channel_script" init "$stable" "$candidate" 'initial convergence channels'
for host in host-a host-b; do
  [[ "$(resolve_for "$host" stable)" == "$stable" ]]
  [[ "$(resolve_for "$host" "$exact")" == "$exact" ]]
done

bash "$channel_script" promote stable "$promoted" 'promote convergence candidate'
promotion_id=$(bash "$channel_script" show | jq -r '[.history[] | select(.operation == "promote" and .channel == "stable")][-1].id')
for host in host-a host-b; do
  [[ "$(resolve_for "$host" stable)" == "$promoted" ]]
  [[ "$(resolve_for "$host" "$exact")" == "$exact" ]]
done

bash "$channel_script" rollback stable "$promotion_id" 'roll back convergence candidate'
for host in host-a host-b; do
  [[ "$(resolve_for "$host" stable)" == "$stable" ]]
  [[ "$(resolve_for "$host" "$exact")" == "$exact" ]]
done
record=$(bash "$channel_script" show)
jq -e --argjson id "$promotion_id" --arg from "$promoted" --arg to "$stable" \
  'any(.history[]; .operation == "promote" and .to_sha == $from)
   and any(.history[]; .operation == "rollback" and .rollback_of == $id and .from_sha == $from and .to_sha == $to)' \
  <<<"$record" >/dev/null

for bad in preview ../stable; do
  if reason=$(resolve_for host-a "$bad" 2>&1 >/dev/null); then
    printf 'channel-convergence.test.sh: selector %s was accepted\n' "$bad" >&2
    exit 1
  fi
  [[ "$reason" == *"unknown channel '$bad'"* ]] || {
    printf 'channel-convergence.test.sh: rejection did not name selector %s: %s\n' "$bad" "$reason" >&2
    exit 1
  }
  if reason=$(selection_for host-a "$bad" 2>&1 >/dev/null); then
    printf 'channel-convergence.test.sh: selection accepted selector %s\n' "$bad" >&2
    exit 1
  fi
  [[ "$reason" == *"unknown channel '$bad'"* ]] || {
    printf 'channel-convergence.test.sh: selection rejection did not name selector %s: %s\n' "$bad" "$reason" >&2
    exit 1
  }
done
if reason=$(bash "$channel_script" promote preview "$promoted" 'unknown channel' 2>&1 >/dev/null); then
  echo 'channel-convergence.test.sh: promotion accepted an unknown channel' >&2
  exit 1
fi
[[ "$reason" == *"unknown channel 'preview'"* ]] || {
  printf 'channel-convergence.test.sh: promotion rejection did not name channel: %s\n' "$reason" >&2
  exit 1
}

[[ ! -e "$test_env_root/host-a/state/engine-pin" && ! -e "$test_env_root/host-b/state/engine-pin" ]]
[[ "$(cat "$test_env_root"/target-*/engine-pin | cksum)" == "$targets_before" ]]
[[ -z "$(git -C "$test_env_root/target-channel" status --porcelain)" ]]
[[ -z "$(git -C "$test_env_root/target-exact" status --porcelain)" ]]

printf 'channel-convergence.test.sh: PASS\n'
