#!/usr/bin/env bash
set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

fail() { echo "not ok - $*" >&2; exit 1; }

run_wait_case() (
  local name="$1" lease="$2" wait_override="$3" expected="$4"
  local root="$test_env_root/release-lane-acquire-wait/$name"
  local engine_dir="$root/engine" runtime_dir="$root/runtime"
  mkdir -p "$engine_dir/lib.d" "$runtime_dir"
  cat > "$engine_dir/config.sh" <<'EOF'
coord_source_if_enabled() {
  COORD_LEASE_SECONDS="${ZF_COORD_LEASE_SECONDS:-900}"
}
coord_new_owner() { printf '%s\n' test-owner; }
coord_lane_acquire() {
  printf '%s\n' "$3" > "$ZF_TEST_WAIT_FILE"
  return 1
}
EOF
  : > "$engine_dir/lib.d/transport.sh"
  : > "$runtime_dir/release-train.sh"
  export ZF_ENGINE_DIR="$engine_dir" ZF_REPO_DIR="$root/repo"
  export ZF_COORD=on ZF_COORD_LEASE_SECONDS="$lease"
  export ZF_RELEASE_TRAIN_SCRIPT="$runtime_dir/release-train.sh"
  export ZF_TEST_WAIT_FILE="$root/wait"
  if [[ "$wait_override" == unset ]]; then unset ZF_COORD_RELEASE_LANE_WAIT_SECONDS; else export ZF_COORD_RELEASE_LANE_WAIT_SECONDS="$wait_override"; fi
  A="$runtime_dir" HERE="$engine_dir" ROOT="$root/repo" CFG='{}' UNIT_PREFIX_TRANSIENT=zf
  jqf() { printf true; }
  say() { :; }
  slow_call_yield() { :; }
  systemctl() { return 3; }
  systemd-run() {
    local script
    for script in "$@"; do :; done
    /bin/bash -c "$script" >/dev/null 2>&1 || :
  }
  source "$script_dir/scheduler.d/health-release.sh"
  run_release_train
  [[ -f "$ZF_TEST_WAIT_FILE" ]] || fail "$name: release lane acquisition did not run"
  [[ "$(cat "$ZF_TEST_WAIT_FILE")" == "$expected" ]] || fail "$name: expected wait $expected, got $(cat "$ZF_TEST_WAIT_FILE")"
)

run_wait_case default 900 unset 900
run_wait_case custom-lease 120 unset 120
run_wait_case explicit-wait 900 23 23
echo 'ok - release lane wait follows the configured lease and preserves explicit overrides'
