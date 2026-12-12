#!/usr/bin/env bash
set -euo pipefail

if (($# != 3 && $# != 5)) || { (($# == 5)) && [[ "$4" != --keep-artifact-in ]]; }; then
  printf 'usage: zf-pin-dry.sh <engine-repository> <full-candidate-sha> <live-engine-artifact> [--keep-artifact-in <empty-directory>]\n' >&2
  exit 2
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
land_script_dir="$repo_root/engine"
source "$land_script_dir/land-direct-main-policy.sh"

land_engine_artifact_preflight_retained() (
  set -uo pipefail
  local engine_repo_input="$1" selected_sha="$2" live_artifact_input="$3" output_root_input="$5"
  local engine_repo live_artifact runner out_root output status=0 reason runner_cmd
  engine_repo="$(git -C "$engine_repo_input" rev-parse --show-toplevel 2>/dev/null)" || {
    printf 'zf-pin-dry: selected sha=%s refused: engine repository is unavailable\n' "$selected_sha" >&2
    return 1
  }
  if [[ ! "$selected_sha" =~ ^[0-9a-f]{40}$ ]] \
      || [[ "$(git -C "$engine_repo" rev-parse --verify "$selected_sha^{commit}" 2>/dev/null || true)" != "$selected_sha" ]]; then
    printf 'zf-pin-dry: selected sha=%s refused: candidate SHA must be a full commit SHA available in the engine repository\n' "$selected_sha" >&2
    return 1
  fi
  live_artifact="$(cd -- "$live_artifact_input" 2>/dev/null && pwd -P)" || {
    printf 'zf-pin-dry: selected sha=%s refused: live engine artifact is unavailable\n' "$selected_sha" >&2
    return 1
  }
  runner="$live_artifact/engine/pin-build.sh"
  [[ -f "$runner" && ! -L "$runner" ]] || {
    printf 'zf-pin-dry: selected sha=%s refused: live artifact has no engine pin-build command\n' "$selected_sha" >&2
    return 1
  }
  out_root="$(cd -- "$output_root_input" 2>/dev/null && pwd -P)" || {
    printf 'zf-pin-dry: selected sha=%s refused: retained artifact output must be an existing empty directory\n' "$selected_sha" >&2
    return 1
  }
  if [[ -L "$output_root_input" || -n "$(find "$out_root" -mindepth 1 -print -quit)" ]]; then
    printf 'zf-pin-dry: selected sha=%s refused: retained artifact output must be an existing empty directory\n' "$selected_sha" >&2
    return 1
  fi
  command -v timeout >/dev/null 2>&1 || {
    printf 'zf-pin-dry: selected sha=%s refused: timeout command is unavailable\n' "$selected_sha" >&2
    return 1
  }
  runner_cmd='
set -euo pipefail
engine_repo="$1"
selected_sha="$2"
live_artifact="$3"
out_root="$4"
runner="$live_artifact/engine/pin-build.sh"
bash "$runner" --artifact-build "$engine_repo" "$selected_sha" --out "$out_root"
artifact="$out_root/$selected_sha"
[[ -d "$artifact" ]] || { echo "artifact build did not create selected SHA $selected_sha" >&2; exit 1; }
bash "$runner" --artifact-check "$artifact"
bash "$runner" --artifact-preflight "$artifact"
'
  if output="$(env -i PATH="$PATH" TMPDIR="${TMPDIR:-/tmp}" timeout --signal=TERM --kill-after=5s 500s \
      bash -c "$runner_cmd" artifact-preflight "$engine_repo" "$selected_sha" "$live_artifact" "$out_root" 2>&1)"; then
    printf '%s\n' "$output" >&2
    printf 'zf-pin-dry: selected sha=%s passed\n' "$selected_sha" >&2
    return 0
  else
    status=$?
  fi
  if [[ "$status" == 124 || "$status" == 137 ]]; then
    reason='artifact preflight timed out'
  else
    reason="$(awk 'NF { line = $0 } END { print line }' <<<"$output")"
    [[ -n "$reason" ]] || reason="artifact build, check, or preflight failed with status $status"
  fi
  printf '%s\n' "$output" >&2
  printf 'zf-pin-dry: selected sha=%s refused: %s\n' "$selected_sha" "$reason" >&2
  return 1
)

if (($# == 3)); then
  land_engine_artifact_preflight "$@"
else
  land_engine_artifact_preflight_retained "$@"
fi
