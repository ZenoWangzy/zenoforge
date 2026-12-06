#!/usr/bin/env bash
set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/land-direct-main-lane.sh"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

fixture="$test_env_root/land-direct-main-sync"
mkdir -p "$fixture/engine/systemd" "$fixture/ops/host"
git -C "$fixture" init -q -b main
git -C "$fixture" config user.name test
git -C "$fixture" config user.email test@example.invalid
printf 'exit 0\n' > "$fixture/engine/systemd/sync-cihost-alpha.sh"
printf 'exit 0\n' > "$fixture/engine/systemd/sync-cihost-beta.sh"
printf 'exit 0\n' > "$fixture/engine/systemd/sync-cihost-alpha.test.sh"
printf 'unit\n' > "$fixture/engine/systemd/cihost-alpha.service"
printf 'source\n' > "$fixture/ops/host/agent.py"
git -C "$fixture" add .
git -C "$fixture" commit -qm 'seed host sync fixture'

selected="$(cd "$fixture" && land_direct_main_sync_script_paths cihost HEAD HEAD \
  engine/systemd/sync-cihost-alpha.sh \
  engine/systemd/cihost-alpha.service \
  engine/systemd/sync-cihost-alpha.test.sh \
  ops/host/agent.py)"
[[ "$selected" == engine/systemd/sync-cihost-alpha.sh ]] || fail 'selected scripts must be only changed sync sources'

empty_result="$(cd "$fixture" && land_direct_main_sync_script_paths cihost HEAD HEAD \
  engine/systemd/cihost-alpha.service \
  engine/systemd/sync-cihost-removed.sh 2>&1)"
[[ "$empty_result" == 'land-direct-main: no cihost sync scripts selected from changed sources' ]] \
  || fail 'empty selection must print one explicit no-sync result'

printf 'land direct main sync: PASS\n'
