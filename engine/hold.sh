#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
if [[ "${1:-}" == --rule ]]; then
  source "$SCRIPT_DIR/config.sh"
  engine_env="$AGENT_HOME/engine.env"
  if [[ -r "$engine_env" ]]; then
    target_repo="$(node "$SCRIPT_DIR/ci-target-config.mjs" --get-from-env-file repo "$engine_env")" || exit 1
    target_lane="$(node "$SCRIPT_DIR/ci-target-config.mjs" --get-from-env-file suitesLane "$engine_env")" || exit 1
    export ZF_REPO="$target_repo" ZF_CI_SUITES_LANE="$target_lane"
  fi
fi
source "$SCRIPT_DIR/lib.sh"
hold_cli_main "$@"
