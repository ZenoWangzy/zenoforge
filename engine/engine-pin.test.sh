#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
pin_script="$here/engine-pin.sh"
pin_home="$test_env_root/pin-state"
fallback_home="$test_env_root/fallback-pin-state"
legacy=$(printf 'a%.0s' {1..40})
first=$(printf 'b%.0s' {1..40})
second=$(printf 'c%.0s' {1..40})
mkdir -p "$pin_home/engine-versions/$first/engine" "$pin_home/engine-versions/$second/engine"
printf 'zenoforge_sha=%s\n' "$first" > "$pin_home/engine-versions/$first/BUILD-INFO"
printf 'zenoforge_sha=%s\n' "$second" > "$pin_home/engine-versions/$second/BUILD-INFO"
ln -s "engine-versions/$first/engine" "$pin_home/engine-live"

current=$(AGENT_HOME="$pin_home" bash "$pin_script" current)
[[ "$current" == "$first" ]]
desired=$(AGENT_HOME="$pin_home" bash "$pin_script" desired <<<"{\"engine\":\"$legacy\"}")
[[ "$desired" == "$first" ]]

AGENT_HOME="$pin_home" bash "$pin_script" write "$second"
desired=$(AGENT_HOME="$pin_home" bash "$pin_script" desired <<<"{\"engine\":\"$legacy\"}")
[[ "$desired" == "$second" ]]
candidate=$(AGENT_HOME="$pin_home" bash "$pin_script" candidate <<<"{\"engine\":\"$legacy\"}")
[[ "$candidate" == "$legacy" ]]
current=$(AGENT_HOME="$pin_home" bash "$pin_script" current)
[[ "$current" == "$first" ]]

ln -sfn "engine-versions/$second/engine" "$pin_home/engine-live"
current=$(AGENT_HOME="$pin_home" bash "$pin_script" current)
[[ "$current" == "$second" ]]

desired=$(AGENT_HOME="$pin_home" ZF_BUILD_ENGINE="$legacy" bash "$pin_script" desired <<<"{\"engine\":\"$first\"}")
[[ "$desired" == "$legacy" ]]
desired=$(AGENT_HOME="$pin_home" ZF_BUILD_ENGINE=candidate bash "$pin_script" desired <<<"{\"engine\":\"$first\"}")
[[ "$desired" == candidate ]]
if AGENT_HOME="$pin_home" ZF_BUILD_ENGINE=../escape bash "$pin_script" desired <<<"{\"engine\":\"$first\"}" >/dev/null 2>&1; then
  exit 1
fi

printf 'invalid\n' > "$pin_home/engine-pin"
if AGENT_HOME="$pin_home" bash "$pin_script" desired <<<"{\"engine\":\"$first\"}" >/dev/null 2>&1; then
  exit 1
fi

mkdir -p "$fallback_home"
desired=$(AGENT_HOME="$fallback_home" bash "$pin_script" desired <<<"{\"engine\":\"$legacy\"}")
[[ "$desired" == "$legacy" ]]
printf 'engine-pin.test.sh: PASS\n'
