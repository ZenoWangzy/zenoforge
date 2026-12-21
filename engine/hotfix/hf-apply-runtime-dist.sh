#!/usr/bin/env bash
set -euo pipefail
transport_path="$(dirname -- "$0")/../lib.d/transport.sh"
if [[ ! -f "$transport_path" ]]; then transport_path="$(git rev-parse --show-toplevel)/engine/lib.d/transport.sh"; fi
source "$transport_path"
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
source "$here/../config.sh"
source "$here/hf-coverage.sh"
started=$SECONDS
mode=install
service=
requested_sha=
tag=
coord=
build_only=0
if (($# == 2)) && [[ $1 == --restore && $2 =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
  mode=restore
  tag=$2
elif (($# >= 3 && $# <= 5)) && [[ $1 =~ ^[a-z][a-z0-9-]*$ && $2 =~ ^[0-9a-f]{7,64}$ && $3 =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
  service=$1
  requested_sha=$2
  tag=$3
  for argument in "${@:4}"; do
    if [[ $argument == --build-only ]]; then
      ((build_only == 0)) || { echo 'hf-apply-runtime-dist: duplicate --build-only' >&2; exit 2; }
      build_only=1
    elif [[ -z $coord && -f $argument ]]; then
      coord=$argument
    else
      echo 'usage: hf-apply-runtime-dist.sh <fleet-gateway|channel-gateway|employee-runtime> <sha> <tag> [coord.md] [--build-only] | --restore <tag>' >&2
      exit 2
    fi
  done
else
  echo 'usage: hf-apply-runtime-dist.sh <fleet-gateway|channel-gateway|employee-runtime> <sha> <tag> [coord.md] [--build-only] | --restore <tag>' >&2
  exit 2
fi

if [[ $mode == install && -z $coord ]]; then
  repo_root=${ZF_REPO_DIR:-$(git rev-parse --show-toplevel)}
  mkdir -p "$repo_root/tmp"
  coord="$repo_root/tmp/hf-apply-runtime-dist-$tag.md"
  [[ ! -e $coord ]] || { echo 'hf-apply-runtime-dist: default coord record already exists' >&2; exit 1; }
  printf 'Runtime dist hotfix %s\n' "$tag" > "$coord"
fi

config=$(zf_config_file hotfix.json) || config=
[[ -n $config ]] || {
  echo 'hf-apply-runtime-dist: configure apply_dist in hotfix.json' >&2
  exit 1
}
if ! jq -e '.apply_dist | type == "object"
  and ([.host,.host_env,.repo_env,.release_unit,.backup_root,.registry,.repo_home_relative]
    | all(.[]; type == "string" and test("^[A-Za-z0-9_./@-]+$")))
  and ([.host_env,.repo_env] | all(.[]; test("^[A-Za-z_][A-Za-z0-9_]*$")))
  and ([.backup_root,.registry] | all(.[]; startswith("/")))
  and (.repo_home_relative | startswith("/") | not)
  and (.repo_home_relative | split("/") | all(.[]; . != "" and . != "." and . != ".."))' "$config" > /dev/null; then
  echo 'hf-apply-runtime-dist: invalid apply_dist configuration' >&2
  exit 1
fi
IFS=$'\t' read -r host host_env repo_env unit backup_root registry repo_home_relative \
  < <(jq -r '.apply_dist | [.host,.host_env,.repo_env,.release_unit,.backup_root,.registry,.repo_home_relative] | @tsv' "$config")
host_override=$(printenv "$host_env" 2> /dev/null || true)
repo_override=$(printenv "$repo_env" 2> /dev/null || true)
[[ -z $host_override ]] || host=$host_override
[[ -n $repo_override ]] || repo_override="$HOME/$repo_home_relative"
repo=$repo_override
[[ $host =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ && $unit =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ && -d $repo ]] || {
  echo 'hf-apply-runtime-dist: invalid host or source repository' >&2
  exit 1
}

mkdir -p "$AGENT_HOME/locks"
exec 9> "$AGENT_HOME/locks/hf-apply-runtime-dist.lock"
flock -n 9 || {
  echo 'hf-apply-runtime-dist: another runtime install is active' >&2
  exit 1
}
if systemctl --user is-active --quiet "$unit"; then
  echo 'hf-apply-runtime-dist: release is active; hold' >&2
  exit 1
fi

path_map=
dockerfile=
build_target=
containers=
set_service_paths() {
  case "$service" in
    fleet-gateway)
      dockerfile=packages/fleet-gateway/Dockerfile
      build_target=builder
      path_map=$'app/packages/shared/dist\t/app/packages/shared/dist\napp/packages/auth-tokens/dist\t/app/packages/auth-tokens/dist\napp/packages/agent-runtime/dist\t/app/packages/agent-runtime/dist\napp/packages/doc-tools/dist\t/app/packages/doc-tools/dist\napp/packages/workflow-engine/dist\t/app/packages/workflow-engine/dist\napp/packages/fruit-industry-pack/dist\t/app/packages/fruit-industry-pack/dist\napp/packages/sports-rights-industry-pack/dist\t/app/packages/sports-rights-industry-pack/dist\napp/packages/fleet-gateway/dist\t/app/packages/fleet-gateway/dist\napp/packages/fleet-gateway/assets\t/app/packages/fleet-gateway/assets'
      containers=openclaw-fleet-gateway
      ;;
    channel-gateway)
      dockerfile=packages/channel-gateway/Dockerfile
      build_target=builder
      path_map=$'app/packages/channel-gateway/dist\t/app/packages/channel-gateway/dist\napp/packages/agent-runtime/dist\t/app/packages/agent-runtime/dist\napp/packages/shared/dist\t/app/packages/shared/dist\napp/packages/auth-tokens/dist\t/app/packages/auth-tokens/dist\napp/packages/doc-tools/dist\t/app/packages/doc-tools/dist'
      containers=openclaw-channel-gateway
      ;;
    employee-runtime)
      dockerfile=packages/employee-runtime/Dockerfile
      build_target=employee-runtime
      local dockerfile_source python_runner
      dockerfile_source=$(git -C "$repo" show "$candidate_sha:$dockerfile") || return 1
      python_runner=$(awk '/python3 -m venv / { for (i = 1; i <= NF; i++) if ($i == "venv") { print $(i + 1); exit } }' <<< "$dockerfile_source")
      [[ $python_runner =~ ^/opt/[A-Za-z0-9._-]+$ ]] || {
        echo 'hf-apply-runtime-dist: employee Python runner path is missing from its release Dockerfile' >&2
        return 1
      }
      path_map=$'app/employee-runtime\t/app/employee-runtime\napp/scripts/office\t/app/scripts/office\nopt/hermes\t/opt/hermes'
      path_map+=$'\n'"${python_runner#/}"$'\t'"$python_runner"
      ;;
    *)
      echo "hf-apply-runtime-dist: unsupported service: $service" >&2
      return 2
      ;;
  esac
}

latest_successful_production_sha() {
  local deployments id ref payload_sha statuses state
  deployments=$(gh api "repos/$deployment_repo/deployments?environment=production&per_page=100") || {
    echo 'hf-apply-runtime-dist: cannot read production deployment records' >&2
    return 1
  }
  jq -e 'type == "array" and all(.[]; (.id | type == "number") and (.sha | type == "string") and ((.payload // {}) | type == "object"))' \
    <<< "$deployments" > /dev/null || {
    echo 'hf-apply-runtime-dist: invalid deployment records' >&2
    return 1
  }
  while IFS=$'\t' read -r id ref payload_sha; do
    statuses=$(gh api "repos/$deployment_repo/deployments/$id/statuses?per_page=100") || return 1
    state=$(jq -r 'if type == "array" and length > 0 then max_by(.created_at // "") | .state else empty end' <<< "$statuses")
    if [[ $state == success ]]; then
      if [[ -n $payload_sha ]]; then printf '%s\n' "$payload_sha"; else printf '%s\n' "$ref"; fi
      return 0
    fi
  done < <(jq -r '.[] | [.id,.sha,(.payload.sha // "")] | @tsv' <<< "$deployments")
  echo 'hf-apply-runtime-dist: no successful production deployment baseline' >&2
  return 1
}

deployment_id=
deployment_repo=
candidate_sha=
create_deployment() {
  local deployed_sha=$1 previous_sha=$2 operation=$3 actor body response
  actor=$(printenv GITHUB_ACTOR 2> /dev/null || true)
  [[ -n $actor ]] || actor=unknown
  body=$(jq -cn --arg sha "$deployed_sha" --arg source "$candidate_sha" --arg previous "$previous_sha" \
    --arg operation "$operation" --arg service "$service" --arg tag "$tag" --arg actor "$actor" \
    '{ref:$sha,environment:"production",auto_merge:false,required_contexts:[],
      payload:{sha:$sha,source_sha:$source,previous_sha:$previous,lane:"dist-hot-install",
        operation:$operation,target:$service,tag:$tag,actor:$actor}}')
  response=$(gh api "repos/$deployment_repo/deployments" --input - <<< "$body") || return 1
  deployment_id=$(jq -er '.id | select(type == "number")' <<< "$response") || return 1
  gh api "repos/$deployment_repo/deployments/$deployment_id/statuses" -f state=in_progress \
    -f environment=production -f "description=dist hot-install $operation $service $tag" > /dev/null
}

set_deployment_status() {
  gh api "repos/$deployment_repo/deployments/$deployment_id/statuses" -f "state=$1" \
    -f environment=production -f "description=dist hot-install $1 $service $tag" > /dev/null
}

work=
worktree_added=0
remote_work=
image_tag=
cleanup() {
  local rc=$?
  trap - EXIT
  if [[ -n $deployment_id && $rc != 0 ]]; then
    set +e
    set_deployment_status failure
  fi
  if [[ -n $remote_work ]]; then ssh -n -o ConnectTimeout=8 "$host" "rm -rf -- '$remote_work'" > /dev/null 2>&1 || true; fi
  if ((worktree_added)); then git -C "$repo" worktree remove --force "$work/tree" > /dev/null 2>&1 || true; fi
  if [[ -n $work && -d $work ]]; then rm -rf -- "$work"; fi
  exit "$rc"
}
trap cleanup EXIT

restart_container() {
  local container=$1 reason=$2 deadline restart_rc wait_seconds poll_seconds remote_command remote_script
  wait_seconds=$(printenv HF_RUNTIME_IDLE_WAIT_SECONDS 2> /dev/null || true)
  poll_seconds=$(printenv HF_RUNTIME_IDLE_POLL_SECONDS 2> /dev/null || true)
  [[ -n $wait_seconds ]] || wait_seconds=1800
  [[ -n $poll_seconds ]] || poll_seconds=15
  [[ $wait_seconds =~ ^[1-9][0-9]*$ && $poll_seconds =~ ^[0-9]+$ ]] || {
    echo 'hf-apply-runtime-dist: invalid idle wait settings' >&2
    return 1
  }
  deadline=$((SECONDS + wait_seconds))
  while :; do
    set +e
    printf -v remote_script 'set -euo pipefail; work=$(mktemp -d /tmp/hf-runtime-dist-restart.XXXXXXXXXX); trap '\''rm -rf -- "$work"'\'' EXIT; tar -xf - -C "$work"; bash "$work/scripts/ops/restart-when-idle.sh" --local container %q --reason %q' \
      "$container" "$reason"
    printf -v remote_command 'bash -c %q' "$remote_script"
    git -C "$repo" archive --format=tar "$candidate_sha" -- \
      scripts/ops/restart-when-idle.sh scripts/ops/employee-runtime-target.sh scripts/ops/hermes-busy-turns.py |
      ssh -o ConnectTimeout=8 "$host" "$remote_command"
    restart_rc=$?
    set -e
    ((restart_rc == 0)) && return 0
    if ((restart_rc != 3 || SECONDS >= deadline)); then
      echo "hf-apply-runtime-dist: idle restart failed for $container (rc=$restart_rc)" >&2
      printf 'hf-apply-runtime-dist: manual recovery: %s=%q bash %q container %q\n' \
        "$host_env" "$host" "$repo/scripts/ops/restart-when-idle.sh" "$container" >&2
      return "$restart_rc"
    fi
    sleep "$poll_seconds"
  done
}

if [[ $mode == restore ]]; then
  restore_manifest=$(
    ssh -o ConnectTimeout=8 "$host" "bash -s -- $backup_root/$tag" << 'READ'
set -euo pipefail
B=$1
[[ -r "$B/metadata" && -r "$B/container-list" ]] || { echo 'hf-apply-runtime-dist: restore tag is unavailable' >&2; exit 1; }
cat "$B/metadata"
while IFS= read -r container; do printf 'container=%s\n' "$container"; done < "$B/container-list"
while IFS= read -r path; do printf 'path=%s\n' "$path"; done < "$B/paths"
READ
  ) || {
    echo 'hf-apply-runtime-dist: cannot read restore metadata' >&2
    exit 1
  }
  service=$(awk -F= '$1=="service" {print $2; exit}' <<< "$restore_manifest")
  carrier=$(awk -F= '$1=="revision" {print $2; exit}' <<< "$restore_manifest")
  baseline=$(awk -F= '$1=="baseline" {print $2; exit}' <<< "$restore_manifest")
  candidate_sha=$(awk -F= '$1=="source_sha" {print $2; exit}' <<< "$restore_manifest")
  deployment_repo=$(awk -F= '$1=="deployment_repo" {print $2; exit}' <<< "$restore_manifest")
  [[ $service =~ ^(fleet-gateway|channel-gateway|employee-runtime)$ &&
    $carrier =~ ^([0-9a-f]{40}|[0-9a-f]{64}|[1-9][0-9]*)$ &&
    $baseline =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ &&
    $candidate_sha =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ &&
    $deployment_repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
    echo 'hf-apply-runtime-dist: invalid restore metadata' >&2
    exit 1
  }
  set_service_paths
  expected_containers=$containers
  containers=$(sed -n 's/^container=//p' <<< "$restore_manifest")
  actual_paths=$(sed -n 's/^path=//p' <<< "$restore_manifest")
  expected_paths=$(printf '%s' "$path_map")
  [[ -n $containers && $actual_paths == "$expected_paths" ]] || {
    echo 'hf-apply-runtime-dist: restore manifest does not match service paths' >&2
    exit 1
  }
  if [[ -n $expected_containers && $containers != "$expected_containers" ]] ||
    [[ $(sort -u <<< "$containers") != "$containers" ]]; then
    echo 'hf-apply-runtime-dist: restore manifest has invalid containers' >&2
    exit 1
  fi
  while IFS= read -r container; do
    [[ $container =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || {
      echo 'hf-apply-runtime-dist: invalid restore container' >&2
      exit 1
    }
  done <<< "$containers"
  create_deployment "$baseline" "$candidate_sha" restore || {
    echo 'hf-apply-runtime-dist: deployment record failed' >&2
    exit 1
  }
  ssh -o ConnectTimeout=8 "$host" "bash -s -- $backup_root $registry $tag $service" << 'RESTORE'
set -euo pipefail
backup_root=$1 registry=$2 tag=$3 service=$4 B=$1/$3
[[ $service =~ ^(fleet-gateway|channel-gateway|employee-runtime)$ && -r "$B/metadata" && -r "$B/container-list" && -r "$B/paths" ]] || exit 1
[[ $(awk -F= '$1=="service" {print $2; exit}' "$B/metadata") == "$service" ]] || exit 1
path_map=$(cat "$B/paths")
case "$service" in
  fleet-gateway) [[ $(cat "$B/container-list") == openclaw-fleet-gateway ]] || exit 1 ;;
  channel-gateway) [[ $(cat "$B/container-list") == openclaw-channel-gateway ]] || exit 1 ;;
  employee-runtime) [[ -s "$B/container-list" && $(sort -u "$B/container-list") == "$(cat "$B/container-list")" ]] || exit 1 ;;
esac
while IFS= read -r container; do
  [[ $container =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || exit 1
  while IFS=$'\t' read -r source target; do
    [[ -n "$source" && -n "$target" && "$source" != /* && "$source" != *../* && "$target" == /* && "$target" != *../* ]] || exit 1
    [[ -d "$B/files/$container/$source" ]] || exit 1
    docker exec --user 0 "$container" rm -rf -- "$target"
    docker exec --user 0 "$container" mkdir -p -- "$target"
    docker cp "$B/files/$container/$source/." "$container:$target/"
  done <<< "$path_map"
done < "$B/container-list"
mkdir -p -- "$(dirname -- "$registry")"
if [[ $(cat "$B/registry.existed") == 1 ]]; then
  cp -p -- "$B/registry" "$registry"
elif [[ -e "$registry" ]]; then
  rm -- "$registry"
fi
echo "restored=$B"
RESTORE
  while IFS= read -r container; do restart_container "$container" "hf-apply-runtime-dist-restore-$tag"; done <<< "$containers"
  set_deployment_status success
  deployment_id=
  echo "service=$service operation=restore tag=$tag duration_seconds=$((SECONDS - started))"
  exit 0
fi

git -C "$repo" fetch -q origin main
hotfix_prs=
pr_number=
pr_head_sha=
source_resolution_error=
list_open_hotfix_prs() {
  local source_repo=$1
  (cd "$source_repo" && gh pr list --label hotfix --state open --json number,headRefOid)
}
source_unavailable() {
  if [[ -n "$source_resolution_error" ]]; then printf '%s\n' "$source_resolution_error" >&2; fi
  echo 'hf-apply-runtime-dist: source SHA is unavailable' >&2
  exit 1
}
candidate_sha=$(git -C "$repo" rev-parse --verify "$requested_sha^{commit}" 2>&1) || {
  source_resolution_error=$candidate_sha
  hotfix_prs=$(list_open_hotfix_prs "$repo") || source_unavailable
  pr_match_count=$(jq --arg requested_sha "$requested_sha" \
    '[.[] | select(.headRefOid | startswith($requested_sha))] | length' <<< "$hotfix_prs") || source_unavailable
  if ((pr_match_count > 1)); then
    echo 'hf-apply-runtime-dist: source SHA matches multiple open hotfix PR heads' >&2
    exit 1
  fi
  ((pr_match_count == 1)) || source_unavailable
  IFS=$'\t' read -r pr_number pr_head_sha < <(jq -r --arg requested_sha "$requested_sha" \
    '[.[] | select(.headRefOid | startswith($requested_sha))] | .[0] | [.number,.headRefOid] | @tsv' <<< "$hotfix_prs")
  [[ $pr_number =~ ^[1-9][0-9]*$ && $pr_head_sha =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || source_unavailable
  git -C "$repo" fetch -q origin "pull/$pr_number/head" || source_unavailable
  fetched_pr_sha=$(git -C "$repo" rev-parse --verify 'FETCH_HEAD^{commit}' 2>&1) || {
    source_resolution_error=$fetched_pr_sha
    source_unavailable
  }
  candidate_sha=$(git -C "$repo" rev-parse --verify "$requested_sha^{commit}" 2>&1) || {
    source_resolution_error=$candidate_sha
    source_unavailable
  }
  [[ $fetched_pr_sha == "$pr_head_sha" && $candidate_sha == "$pr_head_sha" ]] || source_unavailable
}
[[ $candidate_sha =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || {
  echo 'hf-apply-runtime-dist: invalid source SHA' >&2
  exit 1
}
set_service_paths || exit 2
if git -C "$repo" merge-base --is-ancestor "$candidate_sha" origin/main 2> /dev/null; then
  carrier=$candidate_sha
else
  if [[ -z $pr_number ]]; then
    hotfix_prs=$(list_open_hotfix_prs "$repo")
    pr_number=$(jq -r --arg candidate_sha "$candidate_sha" \
      'first(.[] | select(.headRefOid == $candidate_sha) | .number) // empty' <<< "$hotfix_prs")
  fi
  [[ $pr_number =~ ^[1-9][0-9]*$ ]] || {
    echo 'hf-apply-runtime-dist: source is neither on main nor an open hotfix PR head' >&2
    exit 1
  }
  [[ -n $pr_head_sha ]] || git -C "$repo" fetch -q origin "pull/$pr_number/head"
  carrier=$pr_number
fi
HF_COVERAGE_SHA=$candidate_sha
HF_COVERAGE_CARRIER=$carrier
coverage_route="runtime-dist:$service"
if ((build_only)); then coverage_route=none; fi
hf_coverage_begin "$repo" "$candidate_sha" "$coverage_route" "$coord"
if ((build_only == 0)); then
  for path in "${HF_COVERAGE_PATHS[@]}"; do
    [[ $(hf_coverage_route "$path") == image ]] || continue
    printf 'hf-apply-runtime-dist: %s -> %s\n' "$path" "$(hf_coverage_route_label image)" >&2
    hf_coverage_finish
    exit 3
  done
fi
deployment_repo=$(cd "$repo" && gh repo view --json nameWithOwner -q .nameWithOwner) || {
  echo 'hf-apply-runtime-dist: cannot resolve source repository' >&2
  exit 1
}
[[ $deployment_repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
  echo 'hf-apply-runtime-dist: invalid source repository' >&2
  exit 1
}
baseline=$(latest_successful_production_sha) || exit 1
[[ $baseline =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || {
  echo 'hf-apply-runtime-dist: invalid production baseline' >&2
  exit 1
}
mapfile -d '' -t baseline_paths < <(git -C "$repo" diff --no-renames --name-only -z "$baseline" "$candidate_sha")
refused=0
if ((build_only == 0)); then
  for path in "${baseline_paths[@]}"; do
    [[ $(hf_coverage_route "$path") == image ]] || continue
    hf_coverage_mark_not_shipped "$path"
    refused=1
  done
  if ((refused)); then
    hf_coverage_finish
    exit 3
  fi
fi
if [[ $service == employee-runtime ]]; then
  [[ -f "$repo/scripts/ops/employee-runtime-target.sh" ]] || {
    echo 'hf-apply-runtime-dist: employee runtime resolver is missing' >&2
    exit 1
  }
  target_rows=$(ZF_RUNTIME_HOST="$host" bash "$repo/scripts/ops/employee-runtime-target.sh" --all) || {
    echo 'hf-apply-runtime-dist: cannot resolve employee runtime containers' >&2
    exit 1
  }
  containers=$(awk -F'|' 'NF == 3 && $2 != "" {print $2}' <<< "$target_rows" | sort -u)
  [[ -n $containers ]] || {
    echo 'hf-apply-runtime-dist: no active employee runtime containers' >&2
    exit 1
  }
  while IFS= read -r container; do
    [[ $container =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || {
      echo 'hf-apply-runtime-dist: invalid employee runtime container' >&2
      exit 1
    }
  done <<< "$containers"
fi

mkdir -p -- "$HOME/.zenoforge/scratch"
work=$(mktemp -d -p "$HOME/.zenoforge/scratch" hf-runtime-dist.XXXXXX)
git -C "$repo" worktree add -q --detach "$work/tree" "$candidate_sha"
worktree_added=1
image_tag=zf-runtime-hot-install-$service-$BASHPID
artifact_root=$work/artifacts
mkdir -p "$artifact_root"
printf '%s\n' "$path_map" > "$work/runtime-paths"
remote_work=$(ssh -n -o ConnectTimeout=8 "$host" 'mktemp -d /tmp/hf-runtime-dist.XXXXXXXXXX') || {
  echo 'hf-apply-runtime-dist: cannot create remote build context' >&2
  exit 1
}
[[ $remote_work =~ ^/tmp/hf-runtime-dist\.[A-Za-z0-9]+$ ]] || {
  remote_work=
  echo 'hf-apply-runtime-dist: invalid remote build context' >&2
  exit 1
}
tar -C "$work" --exclude='tree/.git' -czf - tree runtime-paths |
  ssh -o ConnectTimeout=8 "$host" "tar -xzf - -C '$remote_work'"
ssh -o ConnectTimeout=8 "$host" "bash -s -- '$remote_work' '$dockerfile' '$build_target' '$image_tag'" << 'BUILD'
set -euo pipefail
remote_work=$1 dockerfile=$2 build_target=$3 image_tag=$4
build_container=
remote_build_cleanup() {
  local rc=$?
  trap - EXIT
  if [[ -n $build_container ]]; then docker rm "$build_container" > /dev/null 2>&1 || true; fi
  if [[ -n $image_tag ]]; then docker image rm "$image_tag" > /dev/null 2>&1 || true; fi
  if ((rc != 0)); then rm -rf -- "$remote_work"; fi
  exit "$rc"
}
trap remote_build_cleanup EXIT
artifact_root=$remote_work/artifacts
path_map=$(cat "$remote_work/runtime-paths")
[[ ! -e "$remote_work/tree/.git" ]] || exit 1
docker build --quiet --file "$remote_work/tree/$dockerfile" --target "$build_target" \
  --tag "$image_tag" "$remote_work/tree" > /dev/null
build_container=$(docker create "$image_tag")
mkdir -p -- "$artifact_root"
while IFS=$'\t' read -r source target; do
  [[ -n $source && $source != /* && $source != *../* && $target == /* && $target != *../* ]] || exit 1
  mkdir -p -- "$artifact_root/$(dirname -- "$source")"
  docker cp "$build_container:/$source" "$artifact_root/$source"
  [[ -d "$artifact_root/$source" ]] || {
    echo "hf-apply-runtime-dist: release artifact missing: $source" >&2
    exit 1
  }
done <<< "$path_map"
docker rm "$build_container" > /dev/null
build_container=
docker image rm "$image_tag" > /dev/null
image_tag=
printf '%s\n' "$path_map" > "$artifact_root/runtime-paths"
mapfile -t artifact_paths < <(cut -f1 <<< "$path_map")
artifact_paths+=(runtime-paths)
tar -C "$artifact_root" -czf "$remote_work/artifact.tar.gz" "${artifact_paths[@]}"
BUILD
ssh -n -o ConnectTimeout=8 "$host" "cat -- '$remote_work/artifact.tar.gz'" | tar -C "$artifact_root" -xzf -
[[ $(cat "$artifact_root/runtime-paths") == "$path_map" ]] || {
  echo 'hf-apply-runtime-dist: returned artifact map differs from the requested paths' >&2
  exit 1
}
artifact_count=0
while IFS=$'\t' read -r source _; do
  [[ -d "$artifact_root/$source" ]] || {
    echo "hf-apply-runtime-dist: release artifact missing: $source" >&2
    exit 1
  }
  artifact_count=$((artifact_count + 1))
  printf 'artifact_ready=%s\n' "$source"
done <<< "$path_map"
ssh -n -o ConnectTimeout=8 "$host" "rm -rf -- '$remote_work'"
remote_work=
if ((build_only)); then
  echo "service=$service operation=build-only tag=$tag artifacts=$artifact_count duration_seconds=$((SECONDS - started))"
  hf_coverage_finish
  exit 0
fi
artifact=$work/artifact.tar.gz
mapfile -t artifact_paths < <(cut -f1 <<< "$path_map")
artifact_paths+=(runtime-paths)
tar -C "$artifact_root" -czf "$artifact" "${artifact_paths[@]}"
deployment_id=
ssh -o ConnectTimeout=8 "$host" "bash -s -- $backup_root $tag" << 'PREPARE'
set -euo pipefail
backup_root=$1 tag=$2
mkdir -p -- "$backup_root"
[[ ! -e "$backup_root/$tag" ]] || { echo 'hf-apply-runtime-dist: backup tag already exists' >&2; exit 1; }
PREPARE
create_deployment "$candidate_sha" "$baseline" install || {
  echo 'hf-apply-runtime-dist: deployment record failed' >&2
  exit 1
}
scp -q "$artifact" "$host:$backup_root/.$tag-artifact.tar.gz"
scp -q "$here/register-release-drift-carried.sh" "$host:$backup_root/.$tag-register-release-drift-carried.sh"
container_args=$(tr '\n' ' ' <<< "$containers")
remote_command="bash -s -- install $tag $carrier $candidate_sha $baseline $deployment_repo $service $backup_root $registry $container_args"
ssh -o ConnectTimeout=8 "$host" "$remote_command" << 'INSTALL'
set -euo pipefail
mode=$1 tag=$2 carrier=$3 source_sha=$4 baseline=$5 deployment_repo=$6 service=$7 backup_root=$8 registry=$9
shift 9
[[ $mode == install && $tag =~ ^[a-z0-9][a-z0-9-]{0,62}$ && $carrier =~ ^([0-9a-f]{40}|[0-9a-f]{64}|[1-9][0-9]*)$ \
  && $source_sha =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ && $baseline =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ \
  && $deployment_repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && $service =~ ^(fleet-gateway|channel-gateway|employee-runtime)$ \
  && $backup_root == /* && $registry == /* && $# -gt 0 ]] || exit 2
B=$backup_root/$tag
archive=$backup_root/.$tag-artifact.tar.gz
register_script=$backup_root/.$tag-register-release-drift-carried.sh
[[ ! -e "$B" && -r "$archive" && -r "$register_script" ]] || exit 1
mkdir -- "$B"
trap '[[ ! -e "$archive" ]] || rm -- "$archive"; [[ ! -e "$register_script" ]] || rm -- "$register_script"' EXIT
mkdir -p -- "$B/stage" "$(dirname -- "$registry")"
tar -C "$B/stage" -xzf "$archive"
[[ -r "$B/stage/runtime-paths" ]] || exit 1
path_map=$(cat "$B/stage/runtime-paths")
[[ -n $path_map ]] || exit 1
printf 'service=%s\nrevision=%s\nbaseline=%s\nsource_sha=%s\ndeployment_repo=%s\n' \
  "$service" "$carrier" "$baseline" "$source_sha" "$deployment_repo" > "$B/metadata"
printf '%s\n' "$@" > "$B/container-list"
printf '%s\n' "$path_map" > "$B/paths"
if [[ -e "$registry" ]]; then cp -p -- "$registry" "$B/registry"; printf '1\n' > "$B/registry.existed"; else printf '0\n' > "$B/registry.existed"; fi
while (($#)); do
  container=$1
  shift
  [[ $container =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || exit 2
  while IFS=$'\t' read -r source target; do
    [[ "$source" != /* && "$source" != *../* && "$target" == /* && "$target" != *../* && -d "$B/stage/$source" ]] || exit 1
    mkdir -p -- "$B/files/$container/$(dirname -- "$source")"
    docker cp "$container:$target" "$B/files/$container/$source"
  done <<< "$path_map"
done
while IFS= read -r container; do
  while IFS=$'\t' read -r source target; do
    registry_tmp=$(mktemp "$registry.tmp.XXXXXX")
    if [[ -r "$registry" ]]; then
      awk -F '\t' -v container="$container" -v target="$target" \
        '$1 != container || ($2 != target && index($2, target "/") != 1)' "$registry" > "$registry_tmp"
    fi
    mv -f -- "$registry_tmp" "$registry"
  done <<< "$path_map"
done < "$B/container-list"
while IFS= read -r container; do
  verified_files=0
  while IFS=$'\t' read -r source target; do
    docker exec --user 0 "$container" rm -rf -- "$target"
    docker exec --user 0 "$container" mkdir -p -- "$target"
    docker cp "$B/stage/$source/." "$container:$target/"
    while IFS= read -r -d '' file; do
      relative=$(realpath --relative-to="$B/stage/$source" "$file")
      container_file=$target/$relative
      installed_file=$B/installed/$container/$source/$relative
      mkdir -p -- "$(dirname -- "$installed_file")"
      docker cp "$container:$container_file" "$installed_file"
      cmp -s "$file" "$installed_file" || { echo "hf-apply-runtime-dist: installed file differs: $container:$container_file" >&2; exit 1; }
      verified_files=$((verified_files + 1))
      bash "$register_script" "$registry" "$container" "$container_file" "$carrier" "$installed_file"
    done < <(find "$B/stage/$source" \( -type f -o -type l \) -print0)
  done <<< "$path_map"
  [[ $verified_files -gt 0 ]] || { echo "hf-apply-runtime-dist: no files installed for $container" >&2; exit 1; }
  echo "container=$container cmp=passed files=$verified_files"
done < "$B/container-list"
echo "backup=$B"
INSTALL
while IFS= read -r container; do restart_container "$container" "hf-apply-runtime-dist-$service-$tag"; done <<< "$containers"
set_deployment_status success
deployment_id=
echo "service=$service operation=install tag=$tag duration_seconds=$((SECONDS - started))"
hf_coverage_finish
