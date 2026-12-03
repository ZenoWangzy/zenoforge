#!/usr/bin/env bash
set -euo pipefail

if (($# != 4)); then
  printf 'usage: zf-pin-dry.sh <engine-repo> <engine-sha> <pr-number> <live-engine-dir>\n' >&2
  exit 2
fi
engine_repo=$(git -C "$1" rev-parse --show-toplevel)
engine_sha=$2
pr=$3
live=$(readlink -e -- "$4")
[[ "$engine_sha" =~ ^[0-9a-f]{40}$ && "$pr" =~ ^[1-9][0-9]*$ ]] || exit 2
git -C "$engine_repo" cat-file -e "$engine_sha^{commit}"
[[ -x "$live/engine-sync.sh" ]] || {
  printf 'zf-pin-dry: live engine sync is missing\n' >&2
  exit 1
}
main_sha=$(git -C "$engine_repo" rev-parse --verify 'origin/main^{commit}')

scratch=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-dry.XXXXXXXX")
cleanup() {
  chmod -R u+w -- "$scratch" 2>/dev/null || :
  rm -rf -- "$scratch"
}
trap cleanup EXIT
mkdir -p "$scratch/source" "$scratch/versions" "$scratch/agent"
ln -s -- "$live" "$scratch/agent/engine-live"
source_env=${AGENT_HOME:-$HOME/.vecta-agent}/engine.env
[[ ! -f "$source_env" ]] || ln -s -- "$source_env" "$scratch/agent/engine.env"
git -C "$engine_repo" archive "$engine_sha" engine .agents/skills | tar -x -C "$scratch/source"
candidate_sync="$scratch/source/engine/engine-sync.sh"
[[ -x "$candidate_sync" ]] || {
  printf 'zf-pin-dry: candidate has no executable engine-sync.sh\n' >&2
  exit 1
}

run_step() {
  local step=$1 status=0
  shift
  if env -u ZF_REPO_DIR -u ZF_CONFIG_ROOT -u ZF_PIN_SNAPSHOT \
    AGENT_HOME="$scratch/agent" ZF_STATE_HOME="$scratch/agent/state" \
    ZF_LOCAL_CLONE="$engine_repo" ZF_BUILD_ENGINE="$engine_sha" ZF_PIN_PATH=1 \
    timeout 600 "$@" >"$scratch/$step.log" 2>&1; then
    status=0
  else
    status=$?
  fi
  cat "$scratch/$step.log"
  return "$status"
}

run_step build bash "$candidate_sync" --build "$engine_sha" --out "$scratch/versions" || {
  printf 'zf-pin-dry: candidate build failed for sha=%s\n' "$engine_sha" >&2
  exit 1
}
version="$scratch/versions/$engine_sha"
run_step check bash "$version/engine/engine-sync.sh" --check "$version" || {
  printf 'zf-pin-dry: candidate check failed for sha=%s\n' "$engine_sha" >&2
  exit 1
}
run_step preflight bash "$version/engine/engine-sync.sh" --preflight "$version" || {
  printf 'zf-pin-dry: candidate preflight failed for sha=%s\n' "$engine_sha" >&2
  exit 1
}
printf 'zf-pin-dry: prepared pin sha=%s head=%s main=%s\n' "$engine_sha" "$engine_sha" "$main_sha"
