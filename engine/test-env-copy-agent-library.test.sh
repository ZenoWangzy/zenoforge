#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
fixture="$(mktemp -d)"
cleanup() {
  chmod -R u+w -- "$fixture" 2>/dev/null || :
  rm -rf -- "$fixture"
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup EXIT
readonly_engine="$fixture/engine"
dest="$fixture/copy"
mkdir -p -- "$readonly_engine"
printf 'source fixture\n' > "$readonly_engine/lib.sh"
printf 'runtime fixture\n' > "$readonly_engine/proc.sh"
chmod 444 -- "$readonly_engine/lib.sh" "$readonly_engine/proc.sh"
chmod 555 -- "$readonly_engine"
MODEL_POLICY_TEST_ENGINE="$readonly_engine"
copy_agent_library "$dest"
copied_mode="$(ls -ld "$dest/lib.sh")"
[[ "${copied_mode:2:1}" == w ]] || {
  printf 'FAIL test-env-copy-agent-library: copied lib.sh lacks owner write permission\n' >&2
  exit 1
}
if ! (printf 'owner-write\n' >> "$dest/lib.sh") 2>/dev/null; then
  printf 'FAIL test-env-copy-agent-library: copied lib.sh rejected an owner write\n' >&2
  exit 1
fi
[[ "$(tail -n 1 "$dest/lib.sh")" == owner-write ]] || {
  printf 'FAIL test-env-copy-agent-library: owner write was not retained\n' >&2
  exit 1
}
printf 'PASS test-env-copy-agent-library: copied lib.sh accepts owner writes\n'
