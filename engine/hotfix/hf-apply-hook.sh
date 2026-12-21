#!/usr/bin/env bash
set -euo pipefail
hf_apply_hook_wait_idle() {
  local wait_seconds poll_seconds started deadline rc waited remaining
  wait_seconds=$(printenv HF_RUNTIME_IDLE_WAIT_SECONDS 2> /dev/null || true)
  poll_seconds=$(printenv HF_RUNTIME_IDLE_POLL_SECONDS 2> /dev/null || true)
  [[ -n $wait_seconds ]] || wait_seconds=1800
  [[ -n $poll_seconds ]] || poll_seconds=15
  [[ $wait_seconds =~ ^[1-9][0-9]*$ && $poll_seconds =~ ^[0-9]+$ ]] || {
    echo 'hf-apply-hook: invalid idle wait settings' >&2
    return 1
  }
  started=$SECONDS
  deadline=$((started + wait_seconds))
  while :; do
    if "$@"; then return 0; else rc=$?; fi
    if ((rc != 3)); then
      echo "hf-apply-hook: idle gate failed (rc=$rc)" >&2
      return "$rc"
    fi
    if ((SECONDS >= deadline)); then
      waited=$((SECONDS - started))
      echo "hf-apply-hook: idle gate remained busy after waiting ${waited}s (limit ${wait_seconds}s)" >&2
      return 3
    fi
    remaining=$((deadline - SECONDS))
    ((remaining > poll_seconds)) || poll_seconds=$remaining
    sleep "$poll_seconds"
  done
}
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$here/../config.sh"
config=$(zf_config_file hotfix.json) || config=
# The engine's shipped default hotfix.json carries other seams' keys: without an apply_hook key it is no hook
# config and the legacy fallback stays reachable. A config-root or pack file still selects the seam as before.
if [[ -n $config && $config == "${ZF_ENGINE_DIR%/}/hotfix.json" ]]; then
  jq -e . "$config" >/dev/null 2>&1 || { echo 'hf-apply-hook: invalid hotfix.json' >&2; exit 1; }
  jq -e 'type == "object" and has("apply_hook")' "$config" >/dev/null 2>&1 || config=
fi
if [[ -z $config ]]; then
  legacy=$(pack_file hotfix/hf-apply-hook.sh) && exec bash "$legacy" "$@"
  echo 'hf-apply-hook: configure hook installation in hotfix.json' >&2; exit 1
fi
source "$here/hf-coverage.sh"
(($# == 3)) && [[ -f $1 && -f $3 && $2 =~ ^[a-z0-9-]+$ ]] || { echo 'usage: hf-apply-hook.sh <hook> <tag> <coord.md>' >&2; exit 2; }
if ! jq -e '.apply_hook | type == "object" and ([.host,.host_env,.release_unit,.backup_root,.coord_root,.container,.container_path,.profiles_root,.profile_path,.registry] | all(.[]; type == "string" and test("^[A-Za-z0-9_./@-]+$"))) and (.host_env | test("^[A-Za-z_][A-Za-z0-9_]*$")) and ([.backup_root,.coord_root,.container_path,.profiles_root,.registry] | all(.[]; startswith("/"))) and (.profile_path | startswith("/") | not) and (.restart | type == "array" and length > 0 and all(.[]; type == "string" and length > 0 and (contains("\n") | not)))' "$config" >/dev/null; then
  echo 'hf-apply-hook: invalid hook installation configuration' >&2; exit 1
fi
mapfile -t fields < <(jq -r '.apply_hook | .host,.host_env,.release_unit,.backup_root,.coord_root,.container,.container_path,.profiles_root,.profile_path,.registry' "$config")
read -r host host_env unit backup coord_root container target profiles profile_path registry < <(printf '%s ' "${fields[@]}"; printf '\n')
host=${!host_env:-$host}
[[ $host =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ && $unit =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ && $container =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && /$profile_path/ != */../* ]] || { echo 'hf-apply-hook: invalid host' >&2; exit 1; }
mapfile -t restart < <(jq -r '.apply_hook.restart[]' "$config")
"$here/hf-source-check.sh" "$1"
source_repo=$(git -C "$(dirname -- "$1")" rev-parse --show-toplevel 2>/dev/null || true)
[[ -n $source_repo ]] || { echo 'hf-apply-hook: source file is outside a Git worktree' >&2; exit 1; }
source_sha=$(git -C "$source_repo" rev-parse --verify 'HEAD^{commit}' 2>/dev/null || true)
hf_coverage_commit_allowed "$source_repo" "$source_sha" || exit 1
source_sha=$HF_COVERAGE_SHA
installed_from=$HF_COVERAGE_CARRIER
source_path=$(realpath --relative-to="$source_repo" "$1" 2>/dev/null || true)
case "$source_path" in ../*|..) source_path="" ;; esac
[[ -n $source_path && $(hf_coverage_route "$source_path") == hook ]] || { echo 'hf-apply-hook: source path is outside hook coverage' >&2; exit 3; }
source_blob=$(git -C "$source_repo" hash-object "$1")
commit_blob=$(git -C "$source_repo" rev-parse "$source_sha:$source_path" 2>/dev/null || true)
[[ -n $commit_blob && $source_blob == "$commit_blob" ]] || { echo 'hf-apply-hook: source file differs from the candidate SHA' >&2; exit 1; }
tag=$2
hf_coverage_begin "$source_repo" "$source_sha" hook "$3" "$source_path"
! systemctl --user is-active --quiet "$unit" || { echo 'hf-apply-hook: release is active; hold' >&2; exit 1; }
hf_apply_hook_wait_idle bash "$ZF_REPO_DIR/scripts/ops/restart-when-idle.sh" shard-stop vecta-shard-t-f635af91-8df8475b
scp -q "$1" "$host:$backup/$tag-patched.py"
if [[ -n $installed_from ]]; then scp -q "$here/register-release-drift-carried.sh" "$host:$backup/$tag-register-release-drift-carried.sh"; fi
scp -q "$3" "$host:$coord_root/COORD-$(date -u +%Y%m%d)-hotfix-$tag.md"
# Values are restricted to shell-safe characters before passing positional arguments over SSH.
ssh -o ConnectTimeout=8 "$host" "bash -s -- $tag ${installed_from:--} $backup $container $target $profiles $profile_path $registry" <<'REMOTE'
set -euo pipefail
tag=$1 revision=$2 backup=$3 container=$4 target=$5 profiles=$6 profile_path=$7 registry=$8
B=$backup/$tag-$(date -u +%Y%m%dT%H%MZ)
N=$backup/$tag-patched.py
R=$backup/$tag-register-release-drift-carried.sh
mkdir -p "$B/profiles"
docker exec "$container" cat "$target" > "$B/gateway-template.py"
for f in "$profiles"/*/"$profile_path"; do e=${f#"$profiles"/}; e=${e%%/*}; cp -p "$f" "$B/profiles/$e.py"; done
docker cp "$N" "$container:$target"
for f in "$profiles"/*/"$profile_path"; do cat "$N" > "$f"; done
if [[ $revision != - ]]; then
  installed_copy=$B/installed-from-main.py
  docker cp "$container:$target" "$installed_copy"
  bash "$R" "$registry" "$container" "$target" "$revision" "$installed_copy"
fi
echo "backup=$B"
docker exec "$container" md5sum "$target" | cut -c1-32
md5sum "$profiles"/*/"$profile_path" | cut -c1-32 | sort | uniq -c
REMOTE
(cd "$ZF_REPO_DIR" && "${restart[@]}")
HF_SHA=$source_sha bash "$here/hf-accept.sh"
hf_coverage_finish
