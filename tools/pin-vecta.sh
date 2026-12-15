#!/usr/bin/env bash
set -euo pipefail
export ZF_GH_NO_CACHE=1

usage() {
  echo "usage: $0 <engine-selection> <pin-snapshot> [--land|--engine-pin|--override-check]" >&2
}

land=0
engine_pin=0
override_check=0
args=()
for arg in "$@"; do
  case "$arg" in
    --land) land=1 ;;
    --engine-pin) engine_pin=1 ;;
    --override-check) override_check=1 ;;
    *) args+=("$arg") ;;
  esac
done
if ((${#args[@]} != 2 || land + engine_pin > 1)); then usage; exit 2; fi
((land == 0)) || engine_pin=1
export ZF_PIN_PATH=1
export ZF_REVIEW_SKILL=${ZF_REVIEW_SKILL_PIN:-vecta-code-review}

selection_input=${args[0]}
requested_engine_selection=${ZF_ENGINE_SELECTION:-$selection_input}
repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ -n "${ZF_ENGINE_SELECTION:-}" ]] \
  && [[ ! "$requested_engine_selection" =~ ^[0-9a-f]{40}$ ]] \
  && ! bash "$repo_root/engine/release/channel.sh" validate "$requested_engine_selection" >/dev/null 2>&1; then
  echo "pin-vecta: invalid requested selector '$requested_engine_selection'" >&2
  exit 2
fi
engine_repo=${ZF_LOCAL_CLONE:-$repo_root}
engine_repo=$(git -C "$engine_repo" rev-parse --show-toplevel 2>/dev/null) \
  || { echo "pin-vecta: engine checkout is not a git repository: ${ZF_LOCAL_CLONE:-$repo_root}" >&2; exit 2; }

agent_home=${AGENT_HOME:-${ZF_HOME:-$HOME/.vecta-agent}}
state_home=${ZF_STATE_HOME:-${ZF_HOME:-$HOME/.zenoforge}/state}
pin_file=${ZF_ENGINE_PIN_FILE:-$state_home/engine-pin}
active_engine_sha=$(AGENT_HOME="$agent_home" ZF_STATE_HOME="$state_home" \
  bash "$repo_root/engine/engine-pin.sh" current 2>/dev/null) || active_engine_sha=''
if [[ "$selection_input" =~ ^[0-9a-f]{7,39}$ && ! "$selection_input" =~ ^[0-9a-f]{40}$ ]]; then
  printf 'pin-vecta: refusing pin selected sha=%s reason=engine SHA must be a full commit SHA\n' "$selection_input" >&2
  exit 2
fi
engine_sha=$(bash "$repo_root/engine/engine-pin.sh" resolve "$selection_input") \
  || { echo "pin-vecta: unknown engine selection '$selection_input'" >&2; exit 2; }
if ((engine_pin)); then
  publication_ref="refs/zenoforge/engine-pin-verification/$$"
  published=0
  if git -C "$engine_repo" cat-file -e "$engine_sha^{commit}" 2>/dev/null; then
    if git -C "$engine_repo" fetch -q --no-tags origin '+refs/heads/main:refs/remotes/origin/main' 2>/dev/null \
      && git -C "$engine_repo" merge-base --is-ancestor "$engine_sha" refs/remotes/origin/main 2>/dev/null; then
      published=1
    fi
  fi
  if ((published == 0)); then
    publication_dir=$(mktemp -d "${TMPDIR:-/tmp}/pin-vecta-publication.XXXXXXXX") || exit 2
    publication_repo="$publication_dir/repo.git"
    origin_url=$(git -C "$engine_repo" remote get-url origin 2>/dev/null || true)
    if [[ -n "$origin_url" ]] && git init --bare --template= --quiet "$publication_repo" \
      && git -C "$publication_repo" fetch -q --no-tags "$origin_url" "$engine_sha:$publication_ref" 2>/dev/null \
      && [[ "$(git -C "$publication_repo" rev-parse --verify "$publication_ref^{commit}" 2>/dev/null)" == "$engine_sha" ]]; then
      published=1
    fi
    rm -rf -- "$publication_dir"
  fi
  if ((published == 0)) && git -C "$engine_repo" fetch -q --no-tags origin '+refs/heads/main:refs/remotes/origin/main' 2>/dev/null \
    && git -C "$engine_repo" merge-base --is-ancestor "$engine_sha" refs/remotes/origin/main 2>/dev/null; then
    published=1
  fi
  if ((published == 0)); then
    echo "pin-vecta: engine commit is not published by origin: $engine_sha" >&2
    exit 2
  fi
elif ! git -C "$engine_repo" cat-file -e "$engine_sha^{commit}" 2>/dev/null; then
  git -C "$engine_repo" fetch -q origin "$engine_sha" 2>/dev/null \
    || git -C "$engine_repo" fetch -q origin main 2>/dev/null \
    || { printf 'pin-vecta: refusing pin selected sha=%s active sha=%s reason=engine commit is unavailable in the checkout\n' "$engine_sha" "${active_engine_sha:-unavailable}" >&2; exit 2; }
fi
git -C "$engine_repo" cat-file -e "$engine_sha^{commit}" 2>/dev/null \
  || { printf 'pin-vecta: refusing pin selected sha=%s active sha=%s reason=engine commit is unavailable in the checkout\n' "$engine_sha" "${active_engine_sha:-unavailable}" >&2; exit 2; }

if [[ ! "$engine_sha" =~ ^[0-9a-f]{40}$ ]]; then
  printf 'pin-vecta: refusing pin selected sha=%s active sha=%s reason=engine SHA must be a full commit SHA\n' \
    "$engine_sha" "${active_engine_sha:-unavailable}" >&2
  exit 2
fi
[[ "$active_engine_sha" =~ ^[0-9a-f]{40}$ ]] || {
  printf 'pin-vecta: refusing pin selected sha=%s active sha=unavailable reason=active engine pin is unavailable in Zenoforge host state\n' \
    "$engine_sha" >&2
  exit 2
}
if [[ -f "$pin_file" ]]; then
  old_engine_sha=$(cat -- "$pin_file") || {
    printf 'pin-vecta: refusing pin selected sha=%s active sha=%s reason=desired engine pin could not be read from Zenoforge host state\n' \
      "$engine_sha" "$active_engine_sha" >&2
    exit 2
  }
else
  old_engine_sha=$active_engine_sha
fi
[[ "$old_engine_sha" =~ ^[0-9a-f]{40}$ ]] || {
  printf 'pin-vecta: refusing pin selected sha=%s active sha=%s reason=desired engine pin is unavailable in Zenoforge host state\n' \
    "$engine_sha" "$active_engine_sha" >&2
  exit 2
}
printf 'pin-vecta: selected sha=%s active sha=%s desired sha=%s\n' "$engine_sha" "$active_engine_sha" "$old_engine_sha"

command -v jq >/dev/null || { echo 'pin-vecta: jq is required' >&2; exit 2; }
gh_bin=${GH:-gh}
command -v systemd-run >/dev/null || { echo 'pin-vecta: systemd-run is required for bounded engine commands' >&2; exit 2; }
command -v timeout >/dev/null || { echo 'pin-vecta: timeout is required for bounded engine commands' >&2; exit 2; }
command -v mktemp >/dev/null || { echo 'pin-vecta: mktemp is required for a fresh output directory' >&2; exit 2; }

# The main CI read is a hint; red CI never blocks a pin (zenoforge-pin-does-not-wait-ci-2026-11-05).
if ((land || engine_pin)); then
  if ! command -v -- "$gh_bin" >/dev/null; then
    echo 'pin-vecta: main CI status unknown: gh is unavailable' >&2
  elif main_ci_runs=$(GH_REPO="${GH_REPO:-ZenoWangzy/zenoforge}" "$gh_bin" api --method GET --paginate --slurp \
      "repos/{owner}/{repo}/actions/runs?head_sha=$engine_sha&branch=main&per_page=100"); then
    if ! jq -e 'type == "array" and length > 0 and all(.[];
        type == "object" and (.workflow_runs | type == "array") and all(.workflow_runs[];
          type == "object" and (.name | type == "string") and (.head_sha | type == "string")
          and has("head_branch") and (.head_branch == null or (.head_branch | type == "string"))
          and (.status | type == "string") and has("conclusion")
          and (.conclusion == null or (.conclusion | type == "string"))))' \
        <<<"$main_ci_runs" >/dev/null 2>&1; then
      printf 'pin-vecta: main CI status unknown: invalid response for %s\n' "$engine_sha" >&2
    elif ! jq -e --arg sha "$engine_sha" 'any(.[]; any(.workflow_runs[]; .head_sha == $sha and .head_branch == "main"))' \
        <<<"$main_ci_runs" >/dev/null 2>&1; then
      printf 'pin-vecta: main CI status unknown: no main CI runs for %s\n' "$engine_sha" >&2
    elif red_runs=$(jq -r --arg sha "$engine_sha" '[.[] | .workflow_runs[]
        | select(.head_sha == $sha and .head_branch == "main" and .status == "completed" and .conclusion == "failure"
            and (.name == "engine-tests" or .name == "cli-tests"))]
        | group_by(.name)[] | max_by(.run_number // 0) | [.name, (.html_url // "unknown")] | @tsv' <<<"$main_ci_runs"); then
      while IFS=$'\t' read -r red_workflow red_url; do
        [[ -n "$red_workflow" ]] || continue
        printf 'PIN-ON-RED sha=%s workflow=%s run=%s incident=zf_main_ci_scan\n' "$engine_sha" "$red_workflow" "$red_url"
      done <<<"$red_runs"
    else
      printf 'pin-vecta: main CI status unknown: could not inspect runs for %s\n' "$engine_sha" >&2
    fi
  else
    printf 'pin-vecta: main CI status unknown: could not read runs for %s\n' "$engine_sha" >&2
  fi
else
  printf 'pin-vecta: main CI status unknown: skipped for dry-run SHA %s\n' "$engine_sha" >&2
fi

pin_worktree=''
candidate_engine_root=''
out_root=''
merge_stage=''
pin_config_stage=''
cleanup() {
  [[ -z "$merge_stage" ]] || rm -rf -- "$merge_stage"
  [[ -z "$pin_config_stage" ]] || rm -rf -- "$pin_config_stage"
  if [[ -n "$out_root" ]]; then
    chmod -R u+w -- "$out_root" 2>/dev/null || true
    rm -rf -- "$out_root"
  fi
  [[ -z "$pin_worktree" ]] || rm -rf -- "$pin_worktree"
  [[ -z "$candidate_engine_root" ]] || rm -rf -- "$candidate_engine_root"
  return 0
}
trap cleanup EXIT
worktree=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-vecta-snapshot.XXXXXXXX")
pin_worktree=$worktree
agent_home=${AGENT_HOME:-${ZF_HOME:-$HOME/.vecta-agent}}
state_home=${ZF_STATE_HOME:-${ZF_HOME:-$HOME/.zenoforge}/state}
pin_file=${ZF_ENGINE_PIN_FILE:-$state_home/engine-pin}
pin_config_root=${ZF_ENGINE_PIN_CONFIG_ROOT:-$state_home/engine-pin-configs}
persist_engine_pin_state() {
  local engine_sha=$1 selection=$2 snapshot_source=$3 pin_config_dir="$pin_config_root/$1" selection_tmp
  if [[ ! -d "$pin_config_dir" ]]; then
    mkdir -p -- "$pin_config_root" || return 1
    chmod 700 -- "$pin_config_root" || return 1
    pin_config_stage="$pin_config_root/.${engine_sha}.$$.$RANDOM"
    mkdir -p -- "$pin_config_stage" || return 1
    cp -a -- "$snapshot_source/." "$pin_config_stage/" || return 1
    if ! mv -T -- "$pin_config_stage" "$pin_config_dir"; then
      [[ -d "$pin_config_dir" ]] || return 1
    else
      pin_config_stage=''
    fi
  fi
  selection_tmp="$pin_config_dir/build.json.tmp.$$"
  jq -c --arg engine "$engine_sha" '.engine = $engine' "$pin_config_dir/build.json" > "$selection_tmp" || return 1
  mv -- "$selection_tmp" "$pin_config_dir/build.json" || return 1
  AGENT_HOME="$agent_home" ZF_STATE_HOME="$state_home" bash "$repo_root/engine/engine-pin.sh" \
    record-selection "$engine_sha" "$selection" || return 1
  AGENT_HOME="$agent_home" ZF_STATE_HOME="$state_home" bash "$repo_root/engine/engine-pin.sh" \
    write "$engine_sha" || return 1
}
old_engine_sha=''
if [[ -f "$pin_file" ]]; then
  old_engine_sha=$(cat -- "$pin_file") || exit 1
elif old_engine_sha=$(AGENT_HOME="$agent_home" ZF_STATE_HOME="$state_home" bash "$repo_root/engine/engine-pin.sh" current 2>/dev/null); then
  :
else
  echo 'pin-vecta: current engine pin is unavailable' >&2
  exit 2
fi
[[ "$old_engine_sha" =~ ^[0-9a-f]{40}$ ]] || { echo 'pin-vecta: current engine pin is unavailable' >&2; exit 2; }
if [[ -n "${ZF_ENGINE_PIN_SOURCE_CONFIG:-}" ]]; then
  source_snapshot=$ZF_ENGINE_PIN_SOURCE_CONFIG
elif [[ -d "$pin_config_root/$old_engine_sha" ]]; then
  source_snapshot="$pin_config_root/$old_engine_sha"
else
  source_snapshot="$engine_repo/.zenoforge"
fi
[[ -d "$source_snapshot" ]] || { echo "pin-vecta: pin snapshot is missing: $source_snapshot" >&2; exit 2; }
cp -a -- "$source_snapshot/." "$worktree/"
target_config_checkout=${args[1]}
[[ -e "$target_config_checkout/.git" ]] || target_config_checkout=$agent_home/checkout
if [[ -e "$target_config_checkout/.git" ]] && git -C "$target_config_checkout" cat-file -e HEAD:.zenoforge 2>/dev/null; then
  git -C "$target_config_checkout" archive HEAD .zenoforge | tar -x -C "$worktree" --strip-components=1 \
    || { echo 'pin-vecta: target .zenoforge cannot be read from the checkout' >&2; exit 2; }
fi

seed_commit=''
if [[ -e "$target_config_checkout/.git" ]]; then
  seed_commit=$(git -C "$target_config_checkout" log -1 --format=%H -- .zenoforge 2>/dev/null) || seed_commit=''
fi
stage_migration_gate() {
  local release="$worktree/release.json" gate pack_root pack_real='' source_real='' source_root='' target_repo_root='' target_agent_home='' live_engine_root='' destination destination_real='' destination_real_dir part child stage root_real
  local -a destination_parts=()
  root_real=$(readlink -e -- "$worktree") || return 2
  if [[ ! -e "$release" && ! -L "$release" ]]; then return 0; fi
  release=$(readlink -e -- "$release" 2>/dev/null) \
    || { echo 'pin-vecta: release.json cannot be resolved in the pin snapshot' >&2; return 2; }
  case "$release" in
    "$root_real"/*) ;;
    *) echo 'pin-vecta: release.json is outside the pin snapshot' >&2; return 2 ;;
  esac
  [[ -f "$release" ]] || { echo 'pin-vecta: release.json is not a file in the pin snapshot' >&2; return 2; }
  jq -e . "$release" >/dev/null 2>&1 || { echo 'pin-vecta: release.json is invalid in the pin snapshot' >&2; return 2; }
  jq -e 'type == "object" and (.migration | type == "object" and has("gate"))' "$release" >/dev/null 2>&1 || return 0
  gate=$(jq -er '.migration.gate | select(type == "string" and length > 0)' "$release" 2>/dev/null) \
    || { echo 'pin-vecta: migration.gate is invalid in the pin snapshot' >&2; return 2; }
  [[ "$gate" != /* && "$gate" != *\\* ]] || { echo 'pin-vecta: migration.gate must be a relative path' >&2; return 2; }
  case "/$gate/" in */../*) echo 'pin-vecta: migration.gate cannot contain parent traversal' >&2; return 2 ;; esac
  pack_root="$worktree/build/pack"
  destination="$root_real/$gate"
  pack_real=$(readlink -e -- "$pack_root" 2>/dev/null || true)
  if [[ -n "$pack_real" ]]; then
    case "$pack_real" in
      "$root_real"/*) ;;
      *) echo 'pin-vecta: pin config pack is outside the pin snapshot' >&2; return 2 ;;
    esac
    source_real=$(readlink -e -- "$pack_real/$gate" 2>/dev/null || true)
    [[ -z "$source_real" ]] || source_root=$pack_real
  fi
  if [[ -z "$source_real" ]]; then
    destination_real=$(readlink -e -- "$destination" 2>/dev/null || true)
  fi
  if [[ -z "$source_real" && -z "$destination_real" ]]; then
    if [[ -e "${args[1]}/.git" || -L "${args[1]}/.git" ]]; then
      target_repo_root=$(readlink -e -- "${args[1]}" 2>/dev/null || true)
    fi
    if [[ -z "$target_repo_root" ]]; then
      target_repo_root=$(readlink -e -- "$agent_home/checkout" 2>/dev/null || true)
    fi
    if [[ -z "$target_repo_root" ]]; then
      live_engine_root=$(readlink -e -- "$agent_home/engine-live" 2>/dev/null || true)
      if [[ "$live_engine_root" == */engine-versions/*/engine ]]; then
        target_agent_home=${live_engine_root%/engine-versions/*/engine}
        target_repo_root=$(readlink -e -- "$target_agent_home/checkout" 2>/dev/null || true)
      fi
    fi
    if [[ -n "$target_repo_root" ]]; then
      source_real=$(readlink -e -- "$target_repo_root/$gate" 2>/dev/null || true)
      [[ -z "$source_real" ]] || source_root=$target_repo_root
    fi
  fi
  if [[ -z "$source_real" && -z "$destination_real" ]]; then
    live_engine_root=$(readlink -e -- "$agent_home/engine-live" 2>/dev/null || true)
    if [[ -n "$live_engine_root" ]]; then
      source_real=$(readlink -e -- "$live_engine_root/$gate" 2>/dev/null || true)
      [[ -z "$source_real" ]] || source_root=$live_engine_root
    fi
  fi
  if [[ -n "$source_real" ]]; then
    case "$source_real" in
      "$source_root"/*) ;;
      *) echo "pin-vecta: migration gate source escapes its source root: $gate" >&2; return 2 ;;
    esac
    [[ -f "$source_real" ]] || { echo "pin-vecta: migration gate source is not a file: $gate" >&2; return 2; }
    destination_real_dir="$root_real"
    if [[ "$(dirname -- "$gate")" != . ]]; then
      IFS='/' read -r -a destination_parts <<<"$(dirname -- "$gate")"
      for part in "${destination_parts[@]}"; do
        [[ -n "$part" && "$part" != . ]] || continue
        child="$destination_real_dir/$part"
        if [[ -e "$child" || -L "$child" ]]; then
          destination_real_dir=$(readlink -e -- "$child") || { echo "pin-vecta: migration gate destination is invalid: $gate" >&2; return 2; }
          case "$destination_real_dir" in
            "$root_real"/*) ;;
            *) echo "pin-vecta: migration gate destination escapes the pin snapshot: $gate" >&2; return 2 ;;
          esac
          [[ -d "$destination_real_dir" ]] || { echo "pin-vecta: migration gate destination parent is not a directory: $gate" >&2; return 2; }
        else
          mkdir -- "$child" || return 2
          destination_real_dir="$child"
        fi
      done
    fi
    stage=$(mktemp "$destination_real_dir/.migration-gate.XXXXXXXX") || return 2
    cp -p -- "$source_real" "$stage" || return 2
    mv -fT -- "$stage" "$destination_real_dir/$(basename -- "$gate")" || return 2
  else
    [[ -n "$destination_real" && -f "$destination_real" ]] \
      || { echo "pin-vecta: migration gate is missing from the pin config source: $gate" >&2; return 2; }
    case "$destination_real" in
      "$root_real"/*) ;;
      *) echo "pin-vecta: migration gate is outside the pin snapshot: $gate" >&2; return 2 ;;
    esac
  fi
}
stage_migration_gate || exit $?

build_rel=build.json
base_config=$(cat -- "$worktree/$build_rel") \
  || { echo "pin-vecta: $build_rel is absent in the pin snapshot" >&2; exit 2; }
hook=$(jq -er '.hook | select(type == "string" and length > 0)' <<<"$base_config") \
  || { echo "pin-vecta: $build_rel has no build hook" >&2; exit 2; }
hook_rel=${hook#.zenoforge/}
overrides_rel="$(dirname -- "$hook_rel")/overrides.tsv"
if [[ "$old_engine_sha" == "$engine_sha" ]] && ((override_check == 0)); then
  if ((engine_pin)); then
    pin_tmp="$worktree/$build_rel.tmp.$$"
    jq -c --arg engine "$engine_sha" --arg selection "$requested_engine_selection" \
      '.engine = $engine | .engine_selection = $selection' "$worktree/$build_rel" > "$pin_tmp" || exit 1
    mv -- "$pin_tmp" "$worktree/$build_rel" || exit 1
    persist_engine_pin_state "$engine_sha" "$requested_engine_selection" "$worktree" || exit 1
    printf 'pin-vecta: result=pin-state-updated sha=%s location=%s selector=%s\n' \
      "$engine_sha" "${ZF_ENGINE_PIN_FILE:-$state_home/engine-pin}" "$requested_engine_selection"
    exit 0
  fi
  echo "pin-vecta: engine pin state already pins $engine_sha" >&2
  exit 1
fi

live_engine_sync=${ZF_ENGINE_SYNC:-$agent_home/engine-live/engine-sync.sh}
if [[ "$live_engine_sync" != */* ]]; then
  live_engine_sync=$(command -v -- "$live_engine_sync") \
    || { echo "pin-vecta: engine-sync command not found: ${ZF_ENGINE_SYNC:-engine-sync}" >&2; exit 2; }
fi
[[ -f "$live_engine_sync" ]] || { echo "pin-vecta: live engine-sync is missing: $live_engine_sync" >&2; exit 2; }

pin_engine_sync="$live_engine_sync"
if ! grep -Fq 'ZF_PIN_PATH' "$live_engine_sync" || ! grep -Fq 'pin-build.sh' "$live_engine_sync"; then
  candidate_engine_root=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-engine.XXXXXXXX")
  if git -C "$engine_repo" archive "$engine_sha" engine/ | tar -x -C "$candidate_engine_root"; then
    bootstrap_engine_sync="$candidate_engine_root/engine/engine-sync.sh"
    [[ -x "$bootstrap_engine_sync" ]] && pin_engine_sync="$bootstrap_engine_sync"
  else
    rm -rf -- "$candidate_engine_root"
    candidate_engine_root=''
  fi
fi

pack_agent_rel="build/pack/scripts/agent"
short_sha=${engine_sha:0:12}
merge_stage=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-merge.XXXXXXXX")
merged_rows="$merge_stage/rows.tsv" # path <TAB> new engine blob, rows that were merged
: > "$merged_rows"
override_change_context=${ZF_OVERRIDE_CHANGE_CONTEXT:-"HEAD $engine_sha"}
if ((override_check)); then
  override_base=${ZF_OVERRIDE_CHANGE_BASE:-refs/remotes/origin/main}
  override_merge_base=$(git -C "$engine_repo" merge-base "$override_base" "$engine_sha" 2>/dev/null) \
    || { printf 'pin-vecta: refusing pin: override history cannot find merge base base=%s head=%s\n' "$override_base" "$engine_sha" >&2; exit 1; }
  changed_engine_paths_file="$merge_stage/changed-engine-paths"
  git -C "$engine_repo" diff --no-renames --name-only "$override_merge_base" "$engine_sha" -- engine \
    > "$changed_engine_paths_file" \
    || { printf 'pin-vecta: refusing pin: override history cannot list changed engine paths base=%s head=%s\n' "$override_merge_base" "$engine_sha" >&2; exit 1; }
  sed -n 's#^engine/##p' "$changed_engine_paths_file" > "$merge_stage/changed-override-paths"
fi
if ((override_check)) && table_text=$(cat -- "$worktree/$overrides_rel" 2>/dev/null); then
  while IFS=$'\t' read -r ov_path ov_base _; do
    [[ -n "$ov_path" && "$ov_path" != '#'* ]] || continue
    if ! ov_new=$(git -C "$engine_repo" rev-parse --verify -q "$engine_sha:engine/$ov_path" 2>/dev/null); then
      ov_new=deleted
    fi
    if [[ "$ov_base" != "$ov_new" ]] \
      && grep -F -x -q -- "$ov_path" "$merge_stage/changed-override-paths"; then
      printf 'pin-vecta: alert: stale override base file=%s recorded_base=%s new_blob=%s change=%s\n' \
        "$ov_path" "$ov_base" "$ov_new" "$override_change_context" >&2
    fi
  done <<<"$table_text"
fi
merge_fail() { echo "pin-vecta: refusing pin: override $1: $2" >&2; exit 1; }
if table_text=$(cat -- "$worktree/$overrides_rel" 2>/dev/null); then
  while IFS=$'\t' read -r ov_path ov_base _; do
    [[ -n "$ov_path" && "$ov_path" != '#'* ]] || continue
    ov_new=$(git -C "$engine_repo" rev-parse --verify -q "$engine_sha:engine/$ov_path" 2>/dev/null) \
      || merge_fail "$ov_path" "the engine at $short_sha no longer has engine/$ov_path (deleted or moved); decide by hand, nothing was merged"
    [[ "$ov_base" != "$ov_new" ]] || continue
    n=$(wc -l < "$merged_rows"); n=${n//[[:space:]]/}
    git -C "$engine_repo" cat-file blob "$ov_base" > "$merge_stage/$n.base" 2>/dev/null \
      || merge_fail "$ov_path" "base blob $ov_base from $overrides_rel is unreadable in $engine_repo"
    git -C "$engine_repo" cat-file blob "$ov_new" > "$merge_stage/$n.theirs" 2>/dev/null \
      || merge_fail "$ov_path" "engine blob $ov_new is unreadable in $engine_repo"
    cat -- "$worktree/$pack_agent_rel/$ov_path" > "$merge_stage/$n.ours" 2>/dev/null \
      || merge_fail "$ov_path" "pack copy $pack_agent_rel/$ov_path is missing in the pin snapshot"
    merge_rc=0
    git merge-file -p "$merge_stage/$n.ours" "$merge_stage/$n.base" "$merge_stage/$n.theirs" \
      > "$merge_stage/$n.merged" 2>/dev/null || merge_rc=$?
    if ((merge_rc == 0)); then :
    elif ((merge_rc < 128)); then
      merge_fail "$ov_path" "three-way merge conflicts ($merge_rc hunk(s)) between the pack copy and engine ${ov_new:0:12}; resolve the pack copy by hand, nothing was merged"
    else
      merge_fail "$ov_path" "three-way merge failed (git merge-file exit $merge_rc)"
    fi
    if [[ "$ov_path" == *.sh ]]; then
      bash -n "$merge_stage/$n.merged" 2>"$merge_stage/syntax.err" \
        || merge_fail "$ov_path" "merged result fails bash -n: $(head -1 "$merge_stage/syntax.err"); nothing was merged"
    fi
    printf '%s\t%s\t%s\t%s\n' "$ov_path" "$ov_new" "$n" "$ov_base" >> "$merged_rows"
  done <<<"$table_text"
fi

if ((override_check)); then
  printf 'pin-vecta: override-check ok sha=%s\n' "$engine_sha"
  exit 0
fi

[[ -f "$worktree/$hook_rel" ]] || { echo "pin-vecta: build hook is missing in the pin snapshot: $hook" >&2; exit 2; }

pin_tmp="$worktree/$build_rel.tmp.$$"
jq -c --arg engine "$engine_sha" --arg selection "$requested_engine_selection" --arg seed "$seed_commit" \
  '.engine = $engine | .engine_selection = $selection | .seed = $seed' "$worktree/$build_rel" > "$pin_tmp"
mv -- "$pin_tmp" "$worktree/$build_rel"
while IFS=$'\t' read -r ov_path ov_new n ov_base; do
  cat -- "$merge_stage/$n.merged" > "$worktree/$pack_agent_rel/$ov_path"
  # ENVIRON, not -v: awk -v would interpret backslash escapes in the path.
  OV_P="$ov_path" OV_B="$ov_new" awk -F '\t' -v OFS='\t' \
    '$1 == ENVIRON["OV_P"] { $2 = ENVIRON["OV_B"]; hit = 1 } { print } END { exit !hit }' \
    "$worktree/$overrides_rel" > "$worktree/$overrides_rel.tmp.$$" \
    || { echo "pin-vecta: refusing pin: override $ov_path: no row to update in $overrides_rel" >&2; exit 1; }
  mv -- "$worktree/$overrides_rel.tmp.$$" "$worktree/$overrides_rel"
  printf 'pin-vecta: merged override %s base=%s -> engine=%s (clean three-way merge)\n' \
    "$ov_path" "${ov_base:0:12}" "${ov_new:0:12}"
done < "$merged_rows"
head_sha=$engine_sha

# engine-sync outputs are immutable, so a repeat build under the same id would otherwise silently reuse the prior tree.
out_root=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-vecta-out.XXXXXXXX")
printf 'pin-vecta: worktree=%s\npin-vecta: out=%s\npin-vecta: head=%s\n' \
  "$worktree" "$out_root" "$head_sha"

run_bounded_step() { # <step> <command> [args...]
  local step="$1" status=0
  shift
  if env ZF_REPO_DIR="$worktree" ZF_CONFIG_ROOT="$worktree" ZF_PIN_SNAPSHOT="$worktree" ZF_PIN_PATH=1 \
    AGENT_HOME="$agent_home" ZF_STATE_HOME="$state_home" ZF_LOCAL_CLONE="$engine_repo" \
    ZF_ENGINE_SELECTION="$requested_engine_selection" ZF_BUILD_ENGINE="$engine_sha" \
    ZF_PREFLIGHT_LIVE_REF="$old_engine_sha" ZF_PIN_BASE_ENGINE="$old_engine_sha" ZF_SIBLING_REPO="$target_config_checkout" \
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
run_bounded_step build "$pin_engine_sync" --build "$engine_sha" "$head_sha" --out "$out_root" || build_status=$?

version_dirs=()
mapfile -t version_dirs < <(find "$out_root" -mindepth 1 -maxdepth 1 -type d ! -name '.*' ! -name 'zf-pin-hash.*' -print | LC_ALL=C sort)
version_dir="$out_root"
if ((${#version_dirs[@]} == 1)); then
  version_dir=${version_dirs[0]}
elif ((${#version_dirs[@]} > 1)); then
  echo "pin-vecta: build left ${#version_dirs[@]} version dirs; --check and --preflight will run against the fresh root and the pin will not be published" >&2
fi

check_status=0
run_bounded_step check "$pin_engine_sync" --check "$version_dir" || check_status=$?

intended_file="$worktree/build/intended-changes.tsv"
preflight_args=(--preflight "$version_dir")
[[ ! -f "$intended_file" ]] || preflight_args+=("$intended_file")
candidate_engine_sync="$version_dir/engine/engine-sync.sh"
preflight_runner=("$live_engine_sync" "${preflight_args[@]}")
if [[ -f "$candidate_engine_sync" ]]; then
  preflight_runner=(bash "$candidate_engine_sync" "${preflight_args[@]}")
fi
preflight_status=0
run_bounded_step preflight "${preflight_runner[@]}" || preflight_status=$?

print_override_diagnostics() {
  local table="$worktree/$overrides_rel" live_dir pack_map mismatch_file path expected actual orig pack_path diff_file lines_file pack_file shared_count changed_count
  [[ -f "$table" ]] || return 0
  live_dir=$(readlink -e -- "$agent_home/engine-live" 2>/dev/null || true)
  pack_map=''
  [[ -z "$live_dir" ]] || pack_map="$(dirname -- "$live_dir")/PACK-FILES"
  mismatch_file="$out_root/override-paths.$$.tmp"
  awk '/^override changed: / { sub(/^override changed: /, ""); sub(/;.*/, ""); print }' \
    "$out_root/build.log" | LC_ALL=C sort -u > "$mismatch_file"
  echo 'pin-vecta: override blob mismatch details:' >&2
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    expected=$(awk -F '\t' -v wanted="$path" '$1 == wanted { print $2; exit }' "$table")
    actual=$(git -C "$engine_repo" rev-parse --verify -q "$engine_sha:engine/$path" 2>/dev/null || true)
    [[ -n "$actual" && "$expected" == "$actual" ]] && continue
    printf '  %s expected=%s actual=%s\n' "$path" "${expected:-missing}" "${actual:-missing}" >&2
    orig=''
    if [[ -r "$pack_map" ]]; then
      orig=$(awk -F '\t' -v wanted="$path" '$2 == wanted { print $1; exit }' "$pack_map")
    fi
    pack_path=''
    if [[ -n "$orig" ]]; then pack_path="build/pack/$orig"; fi
    pack_file="$out_root/pack-copy.$$.tmp"
    if [[ -z "$pack_path" ]] || ! cat -- "$worktree/$pack_path" > "$pack_file" 2>/dev/null; then
      pack_path="build/pack/scripts/agent/$path"
      if ! cat -- "$worktree/$pack_path" > "$pack_file" 2>/dev/null; then
        printf '    pack copy shares changed lines: unknown (no PACK-FILES mapping or pack source)\n' >&2
        continue
      fi
    fi
    diff_file="$out_root/override-diff.$$.tmp"
    lines_file="$out_root/override-lines.$$.tmp"
    if ! git -C "$engine_repo" diff --no-ext-diff --unified=0 "$old_engine_sha" "$engine_sha" -- "engine/$path" > "$diff_file" 2>/dev/null; then
      printf '    pack copy shares changed lines: unknown (engine diff unavailable)\n' >&2
      continue
    fi
    grep -E '^[+-]' "$diff_file" | grep -Ev '^(\+\+\+|---)' > "$lines_file" || true
    shared_count=0
    changed_count=0
    while IFS= read -r line; do
      changed_count=$((changed_count + 1))
      line=${line:1}
      if grep -Fqx -- "$line" "$pack_file"; then shared_count=$((shared_count + 1)); fi
    done < "$lines_file"
    if ((changed_count == 0)); then
      printf '    pack copy shares changed lines: unknown (no textual diff)\n' >&2
    elif ((shared_count > 0)); then
      printf '    pack copy shares changed lines: yes (%s/%s lines; %s)\n' \
        "$shared_count" "$changed_count" "$pack_path" >&2
    else
      printf '    pack copy shares changed lines: no (0/%s lines; %s)\n' \
        "$changed_count" "$pack_path" >&2
    fi
  done < "$mismatch_file"
}

print_intended_rows() {
  local source=${1:-"$out_root/preflight.log"} line detail path reason new_hash scope
  while IFS= read -r line; do
    [[ "$line" == 'resolved-config-check: CHANGED '* ]] || continue
    detail=${line#resolved-config-check: CHANGED }
    path=${detail%%: live *}
    [[ "$path" != "$detail" && -n "$path" ]] || continue
    # The last field is the first 12 hex of the new resolved file's sha256. A content row survives main moving; an engine SHA row does not.
    new_hash=${detail##* }
    scope=$engine_sha
    [[ "$new_hash" =~ ^[0-9a-f]{12}$ ]] && scope="sha256:$new_hash"
    reason="engine pin $short_sha changes resolved config"
    echo 'pin-vecta: pin refused; proposed host config row:' >&2
    printf '%s\t%s\t%s\n' "$path" "$reason" "$scope" >&2
  done < "$source"
}

engine_intended_rows() {
  local source=$1 rows=$2 line detail path commit hash count=0
  grep -q '^resolved-config-check: CHANGED ' "$source" || return 1
  : > "$rows"
  while IFS= read -r line; do
    [[ "$line" == 'resolved-config-check: CHANGED '* ]] || continue
    detail=${line#resolved-config-check: CHANGED }
    path=${detail%%: live *}
    [[ "$path" != "$detail" && "$path" != /* && "$path" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
    case "/$path/" in */../*) return 1 ;; esac
    if [[ -e "$worktree/$path" || -e "$worktree/build/pack/scripts/agent/$path" ]]; then
      return 1
    fi
    [[ -r "$version_dir/PACK-FILES" ]] || return 1
    if awk -F '\t' -v p="$path" '$2 == p { found = 1 } END { exit !found }' "$version_dir/PACK-FILES"; then
      return 1
    fi
    [[ -f "$version_dir/engine/$path" ]] || return 1
    git -C "$engine_repo" cat-file -e "$engine_sha:engine/$path" 2>/dev/null || return 1
    commit=$(git -C "$engine_repo" log -1 --first-parent --format=%H "$old_engine_sha..$engine_sha" -- "engine/$path" 2>/dev/null) || return 1
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || return 1
    hash=$(sha256sum -- "$version_dir/engine/$path" | awk '{ print $1 }') || return 1
    printf '%s\tengine pin %s changes resolved config\tsha256:%s\n' "$path" "$engine_sha" "$hash" >> "$rows"
    count=$((count + 1))
  done < "$source"
  ((count > 0))
}

record_engine_intended_rows() {
  local source=$1 rows=$2 backup="$out_root/intended-changes.before.$$" candidate="$out_root/intended-changes.candidate.$$"
  local had_intended=0 retry_status=0
  local -a retry_runner
  engine_intended_rows "$source" "$rows" || return 1
  if [[ -e "$intended_file" ]]; then
    cp -- "$intended_file" "$backup" || return 1
    had_intended=1
    cp -- "$intended_file" "$candidate" || return 1
  else
    : > "$candidate"
  fi
  if [[ -s "$candidate" && -n "$(tail -c 1 "$candidate")" ]]; then
    printf '\n' >> "$candidate" || return 1
  fi
  cat -- "$rows" >> "$candidate" || return 1
  if ! cp -- "$candidate" "$intended_file"; then
    if ((had_intended)); then cp -- "$backup" "$intended_file"; else rm -f -- "$intended_file"; fi
    return 1
  fi
  retry_runner=("$pin_engine_sync" --preflight "$version_dir" "$intended_file")
  if [[ -f "$candidate_engine_sync" ]]; then
    retry_runner=(bash "$candidate_engine_sync" --preflight "$version_dir" "$intended_file")
  fi
  run_bounded_step preflight "${retry_runner[@]}" || retry_status=$?
  if ((retry_status != 0)); then
    if ((had_intended)); then cp -- "$backup" "$intended_file"; else rm -f -- "$intended_file"; fi
    preflight_status=$retry_status
    return 1
  fi
  preflight_status=0
  echo 'pin-vecta: recorded verified engine changes in the pin config snapshot:'
  sed 's/^/  /' "$rows"
}

if ((build_status != 0)) && { grep -q 'override guard failed\|override changed:' "$out_root/build.log"; }; then
  print_override_diagnostics
fi
if ((preflight_status != 0)); then
  original_preflight_log="$out_root/preflight-original.log"
  auto_rows="$out_root/intended-changes.auto.tsv"
  cp -- "$out_root/preflight.log" "$original_preflight_log"
  if ! record_engine_intended_rows "$original_preflight_log" "$auto_rows"; then
    print_intended_rows "$original_preflight_log"
  fi
fi

if ((build_status != 0 || check_status != 0 || preflight_status != 0)); then
  printf 'pin-vecta: refusing pin selected sha=%s active sha=%s reason=build_status=%s check_status=%s preflight_status=%s\n' \
    "$engine_sha" "$active_engine_sha" "$build_status" "$check_status" "$preflight_status" >&2
  exit 1
fi

printf 'pin-vecta: prepared pin sha=%s head=%s\n' "$engine_sha" "$head_sha"
printf 'pin-vecta: prepared pin sha=%s selector=%s head=%s\n' "$engine_sha" "$requested_engine_selection" "$head_sha"
if ((engine_pin)); then
  persist_engine_pin_state "$engine_sha" "$requested_engine_selection" "$worktree" || exit 1
  printf 'pin-vecta: result=pin-state-updated sha=%s location=%s selector=%s\n' \
    "$engine_sha" "${ZF_ENGINE_PIN_FILE:-$state_home/engine-pin}" "$requested_engine_selection"
  exit 0
fi
printf 'pin-vecta: result=prepared landed=no\n'
