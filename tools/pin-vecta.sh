#!/usr/bin/env bash
set -euo pipefail
export ZF_GH_NO_CACHE=1

usage() { echo "usage: $0 <engine-sha> [--land|--engine-pin]" >&2; }

engine_pin=0
args=()
for arg in "$@"; do
  case "$arg" in
    --land|--engine-pin) engine_pin=1 ;;
    *) args+=("$arg") ;;
  esac
done
if ((${#args[@]} != 1)); then usage; exit 2; fi

requested_engine_sha=${args[0]}
repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
engine_repo=${ZF_LOCAL_CLONE:-$repo_root}
engine_repo=$(git -C "$engine_repo" rev-parse --show-toplevel 2>/dev/null) \
  || { echo "pin-vecta: engine checkout is not a git repository: ${ZF_LOCAL_CLONE:-$repo_root}" >&2; exit 2; }

if [[ "$requested_engine_sha" =~ ^[0-9a-f]{40}$ ]]; then
  engine_sha=$requested_engine_sha
elif [[ "$requested_engine_sha" =~ ^[0-9a-f]{7,39}$ ]]; then
  engine_sha=$(git -C "$engine_repo" rev-parse --verify -q "$requested_engine_sha^{commit}") \
    || { echo "pin-vecta: short engine SHA is not available in $engine_repo; pass a full SHA" >&2; exit 2; }
else
  echo 'pin-vecta: engine SHA must be a full SHA or a 7–39 digit prefix' >&2
  exit 2
fi
git -C "$engine_repo" cat-file -e "$engine_sha^{commit}" 2>/dev/null \
  || { echo "pin-vecta: engine commit is unavailable: $engine_sha" >&2; exit 2; }

command -v jq >/dev/null || { echo 'pin-vecta: jq is required' >&2; exit 2; }
gh_bin=${GH:-gh}
command -v -- "$gh_bin" >/dev/null || { echo 'pin-vecta: gh is required to read zenoforge main CI runs' >&2; exit 2; }
command -v systemd-run >/dev/null || { echo 'pin-vecta: systemd-run is required for bounded engine commands' >&2; exit 2; }
command -v timeout >/dev/null || { echo 'pin-vecta: timeout is required for bounded engine commands' >&2; exit 2; }
command -v mktemp >/dev/null || { echo 'pin-vecta: mktemp is required for a fresh output directory' >&2; exit 2; }

main_ci_runs=$("$gh_bin" api --paginate --slurp \
  "repos/ZenoWangzy/zenoforge/actions/runs?head_sha=$engine_sha&branch=main&per_page=100") \
  || { echo "pin-vecta: refusing pin sha=$engine_sha: could not read zenoforge main CI runs" >&2; exit 1; }
if ! jq -e 'type == "array" and length > 0 and all(.[];
    type == "object" and (.workflow_runs | type == "array") and all(.workflow_runs[];
      type == "object" and (.name | type == "string") and (.head_sha | type == "string")
      and has("head_branch") and (.head_branch == null or (.head_branch | type == "string"))
      and (.status | type == "string") and has("conclusion")
      and (.conclusion == null or (.conclusion | type == "string"))))' \
    <<<"$main_ci_runs" >/dev/null 2>&1; then
  echo "pin-vecta: refusing pin sha=$engine_sha: main CI runs were not valid JSON" >&2
  exit 1
fi

red_runs=$(jq -r --arg sha "$engine_sha" '[.[] | .workflow_runs[]
  | select(.head_sha == $sha and .head_branch == "main" and .status == "completed" and .conclusion == "failure"
      and (.name == "engine-tests" or .name == "cli-tests"))]
  | group_by(.name)[] | max_by(.run_number // 0) | [.name, (.html_url // "unknown")] | @tsv' <<<"$main_ci_runs") \
  || { echo "pin-vecta: refusing pin sha=$engine_sha: could not inspect main CI runs" >&2; exit 1; }
while IFS=$'\t' read -r red_workflow red_url; do
  [[ -n "$red_workflow" ]] || continue
  printf 'PIN-ON-RED sha=%s workflow=%s run=%s incident=zf_main_ci_scan\n' "$engine_sha" "$red_workflow" "$red_url"
done <<<"$red_runs"

agent_home=${AGENT_HOME:-${ZF_HOME:-$HOME/.vecta-agent}}
state_home=${ZF_STATE_HOME:-${ZF_HOME:-$HOME/.zenoforge}/state}
active_engine_sha=$(AGENT_HOME="$agent_home" ZF_STATE_HOME="$state_home" \
  bash "$repo_root/engine/engine-pin.sh" current 2>/dev/null) \
  || { echo 'pin-vecta: current engine release is unavailable' >&2; exit 2; }
[[ "$active_engine_sha" =~ ^[0-9a-f]{40}$ ]] || { echo 'pin-vecta: current engine release is unavailable' >&2; exit 2; }
printf 'pin-vecta: selected sha=%s active=%s\n' "$engine_sha" "$active_engine_sha"

if [[ "$active_engine_sha" == "$engine_sha" ]]; then
  if ((engine_pin)); then
    AGENT_HOME="$agent_home" ZF_STATE_HOME="$state_home" bash "$repo_root/engine/engine-pin.sh" write "$engine_sha"
    printf 'pin-vecta: result=pin-state-updated sha=%s location=%s\n' "$engine_sha" "${ZF_ENGINE_PIN_FILE:-$state_home/engine-pin}"
  else
    printf 'pin-vecta: result=prepared landed=no\n'
  fi
  printf 'pin-vecta: engine release is already live sha=%s\n' "$engine_sha"
  exit 0
fi

release_root=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-engine-release.XXXXXXXX")
out_root=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-vecta-out.XXXXXXXX")
cleanup() {
  for root in "$out_root" "$release_root"; do
    [[ -z "$root" || ! -d "$root" ]] && continue
    find "$root" -depth -type d -exec chmod u+w -- {} + 2>/dev/null || true
    rm -rf -- "$root"
  done
}
trap cleanup EXIT
git -C "$engine_repo" archive "$engine_sha" engine .agents/skills | tar -x -C "$release_root" \
  || { echo "pin-vecta: refusing pin sha=$engine_sha: could not extract the engine release artifact" >&2; exit 1; }
candidate_sync="$release_root/engine/engine-sync.sh"
[[ -x "$candidate_sync" ]] || { echo "pin-vecta: refusing pin sha=$engine_sha: engine release has no executable engine-sync.sh" >&2; exit 1; }
candidate_pin_build="$release_root/engine/pin-build.sh"
[[ -x "$candidate_pin_build" ]] || { echo "pin-vecta: refusing pin sha=$engine_sha: engine release has no executable pin-build.sh" >&2; exit 1; }
printf 'pin-vecta: release=%s out=%s\n' "$engine_sha" "$out_root"

run_bounded_step() {
  local step="$1" status=0
  shift
  if env -u ZF_REPO_DIR -u ZF_CONFIG_ROOT -u ZF_PIN_SNAPSHOT \
    ZF_BUILD_ENGINE="$engine_sha" ZF_PIN_PATH=1 AGENT_HOME="$agent_home" \
    ZF_STATE_HOME="$state_home" ZF_LOCAL_CLONE="$engine_repo" \
    systemd-run --user --scope -p TasksMax=300 -p MemoryMax=2G -- timeout 600 "$@" \
      >"$out_root/$step.log" 2>&1; then
    status=0
  else
    status=$?
  fi
  cat "$out_root/$step.log"
  return "$status"
}

build_status=0
run_bounded_step build bash "$candidate_pin_build" --build "$engine_sha" --out "$out_root" || build_status=$?
version_dirs=()
mapfile -t version_dirs < <(find "$out_root" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -print | LC_ALL=C sort)
if (("${#version_dirs[@]}" != 1)); then
  echo "pin-vecta: refusing pin sha=$engine_sha build_status=$build_status: release build left ${#version_dirs[@]} version directories (expected exactly 1)" >&2
  exit 1
fi
version_dir=${version_dirs[0]}
candidate_pin_build="$version_dir/engine/pin-build.sh"

check_status=0
run_bounded_step check bash "$candidate_pin_build" --check "$version_dir" || check_status=$?
preflight_status=0
run_bounded_step preflight bash "$candidate_pin_build" --preflight "$version_dir" || preflight_status=$?

if ((build_status != 0 || check_status != 0 || preflight_status != 0)); then
  printf 'pin-vecta: refusing pin sha=%s build_status=%s check_status=%s preflight_status=%s\n' \
    "$engine_sha" "$build_status" "$check_status" "$preflight_status" >&2
  exit 1
fi

printf 'pin-vecta: prepared pin sha=%s\n' "$engine_sha"
if ((engine_pin)); then
  AGENT_HOME="$agent_home" ZF_STATE_HOME="$state_home" \
    bash "$version_dir/engine/engine-pin.sh" write "$engine_sha"
  printf 'pin-vecta: result=pin-state-updated sha=%s location=%s\n' \
    "$engine_sha" "${ZF_ENGINE_PIN_FILE:-$state_home/engine-pin}"
  exit 0
fi
printf 'pin-vecta: result=prepared landed=no\n'
