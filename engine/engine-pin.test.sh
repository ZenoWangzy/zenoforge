#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
pin_script="$here/engine-pin.sh"
pin_home="$test_env_root/pin-state"
state_home="$test_env_root/zenoforge-state"
legacy_home="$test_env_root/legacy-agent-home"
legacy=$(printf 'a%.0s' {1..40})
first=$(printf 'b%.0s' {1..40})
second=$(printf 'c%.0s' {1..40})
mkdir -p "$pin_home/engine-versions/$first/engine" "$pin_home/engine-versions/$second/engine"
printf 'zenoforge_sha=%s\n' "$first" > "$pin_home/engine-versions/$first/BUILD-INFO"
printf 'zenoforge_sha=%s\n' "$second" > "$pin_home/engine-versions/$second/BUILD-INFO"
ln -s "engine-versions/$first/engine" "$pin_home/engine-live"

current=$(AGENT_HOME="$pin_home" ZF_STATE_HOME="$state_home" bash "$pin_script" current)
[[ "$current" == "$first" ]]
desired=$(AGENT_HOME="$pin_home" ZF_STATE_HOME="$state_home" bash "$pin_script" desired <<<"{\"engine\":\"$legacy\"}")
[[ "$desired" == "$first" ]]

AGENT_HOME="$pin_home" ZF_STATE_HOME="$state_home" bash "$pin_script" write "$second"
desired=$(AGENT_HOME="$pin_home" ZF_STATE_HOME="$state_home" bash "$pin_script" desired <<<"{\"engine\":\"$legacy\"}")
[[ "$desired" == "$second" ]]
candidate=$(AGENT_HOME="$pin_home" ZF_STATE_HOME="$state_home" bash "$pin_script" candidate <<<"{\"engine\":\"$legacy\"}")
[[ "$candidate" == "$legacy" ]]
current=$(AGENT_HOME="$pin_home" ZF_STATE_HOME="$state_home" bash "$pin_script" current)
[[ "$current" == "$first" ]]

ln -sfn "engine-versions/$second/engine" "$pin_home/engine-live"
current=$(AGENT_HOME="$pin_home" ZF_STATE_HOME="$state_home" bash "$pin_script" current)
[[ "$current" == "$second" ]]

desired=$(AGENT_HOME="$pin_home" ZF_STATE_HOME="$state_home" ZF_BUILD_ENGINE="$legacy" bash "$pin_script" desired <<<"{\"engine\":\"$first\"}")
[[ "$desired" == "$legacy" ]]
desired=$(AGENT_HOME="$pin_home" ZF_STATE_HOME="$state_home" ZF_BUILD_ENGINE=release-preview bash "$pin_script" desired <<<"{\"engine\":\"$first\"}")
[[ "$desired" == release-preview ]]
if AGENT_HOME="$test_env_root/no-pin-agent" ZF_STATE_HOME="$test_env_root/no-pin-state" ZF_PIN_PATH=1 \
  bash "$pin_script" desired <<<"{\"engine\":\"$first\"}" >/dev/null 2>&1; then
  echo 'engine-pin.test.sh: pin path used the build.json fallback' >&2
  exit 1
fi
if AGENT_HOME="$pin_home" ZF_STATE_HOME="$state_home" ZF_BUILD_ENGINE=../escape bash "$pin_script" desired <<<"{\"engine\":\"$first\"}" >/dev/null 2>&1; then
  exit 1
fi

desired=$(AGENT_HOME="$test_env_root/exact-agent" ZF_STATE_HOME="$test_env_root/exact-state" \
  ZF_ENGINE_CHANNEL_REMOTE="$test_env_root/missing-channel-store.git" ZF_BUILD_ENGINE="$first" \
  bash "$pin_script" desired <<<'{"engine":"ignored"}')
[[ "$desired" == "$first" ]]

channel_store="$test_env_root/engine-channel-store.git"
git init --bare -q "$channel_store"
ZF_ENGINE_CHANNEL_REMOTE="$channel_store" bash "$here/release/channel.sh" init "$first" "$second" 'initialize pin resolver fixture'
desired=$(AGENT_HOME="$test_env_root/channel-agent" ZF_STATE_HOME="$test_env_root/channel-state" \
  ZF_ENGINE_CHANNEL_REMOTE="$channel_store" ZF_BUILD_ENGINE=stable \
  bash "$pin_script" desired <<<"{\"engine\":\"$second\"}")
[[ "$desired" == "$first" ]]
desired=$(AGENT_HOME="$test_env_root/channel-agent" ZF_STATE_HOME="$test_env_root/channel-state" \
  ZF_ENGINE_CHANNEL_REMOTE="$channel_store" ZF_BUILD_ENGINE=candidate \
  bash "$pin_script" desired <<<'{"engine":"ignored"}')
[[ "$desired" == "$second" ]]

printf 'invalid\n' > "$state_home/engine-pin"
if AGENT_HOME="$pin_home" ZF_STATE_HOME="$state_home" bash "$pin_script" desired <<<"{\"engine\":\"$first\"}" >/dev/null 2>&1; then
  exit 1
fi

mkdir -p "$legacy_home/engine-pin-configs/$legacy"
printf '%s\n' "$legacy" > "$legacy_home/engine-pin"
printf 'migrated\n' > "$legacy_home/engine-pin-configs/$legacy/build.json"
migrated_state="$test_env_root/migrated-state"
desired=$(AGENT_HOME="$legacy_home" ZF_STATE_HOME="$migrated_state" bash "$pin_script" desired <<<"{\"engine\":\"$first\"}")
[[ "$desired" == "$legacy" ]]
[[ "$(cat "$migrated_state/engine-pin")" == "$legacy" ]]
printf 'invalid\n' > "$legacy_home/engine-pin"
desired=$(AGENT_HOME="$legacy_home" ZF_STATE_HOME="$migrated_state" bash "$pin_script" desired <<<"{\"engine\":\"$first\"}")
[[ "$desired" == "$legacy" ]]
config_dir=$(AGENT_HOME="$legacy_home" ZF_STATE_HOME="$migrated_state" bash "$pin_script" config-dir "$legacy")
[[ "$config_dir" == "$migrated_state/engine-pin-configs/$legacy" ]]
[[ "$(cat "$config_dir/build.json")" == migrated ]]
rm -rf -- "$legacy_home/engine-pin-configs"
[[ "$(AGENT_HOME="$legacy_home" ZF_STATE_HOME="$migrated_state" bash "$pin_script" config-dir "$legacy")" == "$config_dir" ]]
printf 'engine-pin.test.sh: PASS\n'
