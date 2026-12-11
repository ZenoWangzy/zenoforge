#!/usr/bin/env bash
set -euo pipefail

if (($# != 3)); then
  printf 'usage: zf-pin-dry.sh <engine-repository> <full-candidate-sha> <live-engine-artifact>\n' >&2
  exit 2
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
land_script_dir="$repo_root/engine"
source "$land_script_dir/land-direct-main-policy.sh"
land_engine_artifact_preflight "$@"
