#!/usr/bin/env bash
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$here/../config.sh"
source "$here/hf-coverage.sh"

mode=install
requested_sha=
tenant=
tag=
coord=
if (($# == 2)) && [[ $1 == --restore && $2 =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
  mode=restore
  tag=$2
elif (($# == 5)) && [[ $1 == --dry-run && $2 =~ ^[0-9a-fA-F]{7,64}$ && $3 =~ ^[A-Za-z0-9_-]+$ && $4 =~ ^[a-z0-9][a-z0-9-]{0,62}$ && -f $5 ]]; then
  mode=dry-run
  requested_sha=$2
  tenant=$3
  tag=$4
  coord=$5
elif (($# == 4)) && [[ $1 =~ ^[0-9a-fA-F]{7,64}$ && $2 =~ ^[A-Za-z0-9_-]+$ && $3 =~ ^[a-z0-9][a-z0-9-]{0,62}$ && -f $4 ]]; then
  requested_sha=$1
  tenant=$2
  tag=$3
  coord=$4
else
  echo 'usage: hf-apply-topics.sh <sha> <tenant-id> <tag> <coord.md> | --dry-run <sha> <tenant-id> <tag> <coord.md> | --restore <tag>' >&2
  exit 2
fi

config=$(zf_config_file hotfix.json) || config=
[[ -n $config ]] || { echo 'hf-apply-topics: configure apply_dist in hotfix.json' >&2; exit 1; }
if ! jq -e 'type == "object" and (.apply_dist | type == "object") and
  ([.apply_topics.host // .apply_hook.host // .apply_dist.host,
    .apply_topics.host_env // .apply_hook.host_env // .apply_dist.host_env,
    .apply_topics.repo_env // .apply_dist.repo_env,
    .apply_topics.repo_home_relative // .apply_dist.repo_home_relative,
    .apply_topics.release_unit // .apply_hook.release_unit // .apply_dist.release_unit,
    .apply_topics.backup_root // .apply_hook.backup_root // .apply_dist.backup_root,
    .apply_topics.coord_root // .apply_hook.coord_root // .apply_dist.coord_root,
    .apply_topics.registry // .apply_hook.registry // .apply_dist.registry]
    | all(.[]; type == "string" and test("^[A-Za-z0-9_./@-]+$"))) and
  ([.apply_topics.host_env // .apply_hook.host_env // .apply_dist.host_env,
    .apply_topics.repo_env // .apply_dist.repo_env] | all(.[]; test("^[A-Za-z_][A-Za-z0-9_]*$"))) and
  ([.apply_topics.backup_root // .apply_hook.backup_root // .apply_dist.backup_root,
    .apply_topics.coord_root // .apply_hook.coord_root // .apply_dist.coord_root,
    .apply_topics.registry // .apply_hook.registry // .apply_dist.registry]
    | all(.[]; startswith("/") and (split("/") | all(.[]; . != "." and . != "..")))) and
  ((.apply_topics.repo_home_relative // .apply_dist.repo_home_relative)
    | startswith("/") | not) and
  ((.apply_topics.repo_home_relative // .apply_dist.repo_home_relative)
    | split("/") | all(.[]; . != "" and . != "." and . != "..")) and
  ((.apply_topics.template_root // "/app/industry-packs")
    | type == "string" and startswith("/") and test("^[A-Za-z0-9_./@-]+$") and
      (split("/") | all(.[]; . != "." and . != ".."))) and
  ((.apply_topics.template_container // .apply_hook.container // "openclaw-fleet-gateway")
    | type == "string" and test("^[A-Za-z0-9_][A-Za-z0-9_.-]*$"))' "$config" >/dev/null; then
  echo 'hf-apply-topics: invalid topic installation configuration' >&2
  exit 1
fi
mapfile -t fields < <(jq -r '[
  (.apply_topics.host // .apply_hook.host // .apply_dist.host),
  (.apply_topics.host_env // .apply_hook.host_env // .apply_dist.host_env),
  (.apply_topics.repo_env // .apply_dist.repo_env),
  (.apply_topics.repo_home_relative // .apply_dist.repo_home_relative),
  (.apply_topics.release_unit // .apply_hook.release_unit // .apply_dist.release_unit),
  (.apply_topics.backup_root // .apply_hook.backup_root // .apply_dist.backup_root),
  (.apply_topics.coord_root // .apply_hook.coord_root // .apply_dist.coord_root),
  (.apply_topics.registry // .apply_hook.registry // .apply_dist.registry),
  (.apply_topics.template_container // .apply_hook.container // "openclaw-fleet-gateway"),
  (.apply_topics.template_root // "/app/industry-packs")
] | .[]' "$config")
read -r host host_env repo_env repo_home_relative unit backup_root coord_root registry template_container template_root < <(printf '%s ' "${fields[@]}"; printf '\n')
host=${!host_env:-$host}
repo=$(printenv "$repo_env" 2>/dev/null || true)
[[ -n $repo ]] || repo="$HOME/$repo_home_relative"
[[ $host =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ && $unit =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ && -d $repo ]] || {
  echo 'hf-apply-topics: invalid host or source repository' >&2
  exit 1
}

mkdir -p "$AGENT_HOME/locks"
exec 9> "$AGENT_HOME/locks/hf-apply-topics.lock"
flock -n 9 || { echo 'hf-apply-topics: another topic install is active' >&2; exit 1; }
if systemctl --user is-active --quiet "$unit"; then
  echo 'hf-apply-topics: release is active; hold' >&2
  exit 1
fi

if [[ $mode == restore ]]; then
  ssh -o ConnectTimeout=8 "$host" "bash -s -- restore $tag $backup_root $registry" <<'REMOTE'
set -euo pipefail
mode=$1 tag=$2 backup_root=$3 registry=$4 B=$3/$2-topics
[[ $mode == restore && -d $B && -s $B/manifest.tsv && -r $B/registry-existed ]] || {
  echo 'hf-apply-topics: backup is missing or incomplete' >&2
  exit 1
}
exec 2> >(tee -a "$B/install.log" >&2)
run_destination() {
  local destination_index=$1 container=$2 path=$3
  shift 3
  if ! "$@"; then
    printf 'hf-apply-topics: destination #%s failed at %s:%s\n' "$destination_index" "$container" "$path" >&2
    exit 1
  fi
}
index=0
while IFS=$'\t' read -r container path state key; do
  index=$((index + 1))
  [[ $container =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && $path == /* && /$path/ != */../* && $key =~ ^[0-9]{4,6}$ ]] || {
    echo 'hf-apply-topics: invalid restore manifest' >&2
    exit 1
  }
  if [[ $state == present ]]; then
    run_destination "$index" "$container" "$path" docker exec "$container" mkdir -p -- "$(dirname -- "$path")"
    run_destination "$index" "$container" "$path" docker cp "$B/files/$key" "$container:$path"
    restored=$B/verify-$key
    run_destination "$index" "$container" "$path" docker cp "$container:$path" "$restored"
    run_destination "$index" "$container" "$path" cmp -s "$B/files/$key" "$restored"
  elif [[ $state == missing ]]; then
    if docker exec "$container" test -f "$path"; then run_destination "$index" "$container" "$path" docker exec "$container" rm -- "$path"; fi
    if docker exec "$container" test -f "$path"; then
      printf 'hf-apply-topics: destination #%s failed at %s:%s\n' "$index" "$container" "$path" >&2
      exit 1
    fi
  else
    echo 'hf-apply-topics: invalid restore state' >&2
    exit 1
  fi
done < "$B/manifest.tsv"
if [[ $(<"$B/registry-existed") == yes ]]; then
  cp -p -- "$B/registry" "$registry"
elif [[ -e $registry ]]; then
  rm -- "$registry"
fi
echo "hf-apply-topics: restored tag=$tag"
REMOTE
  exit
fi

hf_coverage_commit_allowed "$repo" "$requested_sha" || exit 1
candidate_sha=$HF_COVERAGE_SHA
carrier=$HF_COVERAGE_CARRIER
hf_coverage_begin "$repo" "$candidate_sha" topics "$coord"
topic_paths=()
for path in "${HF_COVERAGE_PATHS[@]}"; do
  [[ $(hf_coverage_route "$path") == topics ]] && topic_paths+=("$path")
done
if ((${#topic_paths[@]} == 0)); then
  printf 'hf-apply-topics: no changed topic files in %s\n' "$candidate_sha" >&2
  hf_coverage_finish
  exit 3
fi
if [[ ! -x $repo/scripts/ops/employee-runtime-target.sh ]]; then
  echo 'hf-apply-topics: employee runtime resolver is missing' >&2
  exit 1
fi
target_rows=$(ZF_RUNTIME_HOST="$host" bash -c '
  set -euo pipefail
  source "$1"
  employee_runtime_targets "$2" "$3"
' bash "$repo/scripts/ops/employee-runtime-target.sh" --fruit-tenant "$tenant") || {
  echo "hf-apply-topics: cannot resolve Fruit profiles for tenant $tenant" >&2
  exit 1
}
profile_rows=()
declare -A seen_profiles=()
while IFS='|' read -r employee container home extra; do
  [[ -n $employee ]] || continue
  [[ -n $employee && $employee != *[[:cntrl:]]* && $container =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && \
    ( $home == /data/openclaw/hermes || $home =~ ^/data/vecta/hermes/profiles/[a-z0-9][a-z0-9_-]{0,63}$ ) && -z $extra ]] || {
    echo 'hf-apply-topics: invalid Fruit profile mapping' >&2
    exit 1
  }
  profile_key=$container'|'$home
  [[ -z ${seen_profiles[$profile_key]:-} ]] || continue
  seen_profiles[$profile_key]=1
  profile_rows+=("$container|$home")
done <<< "$target_rows"
if ((${#profile_rows[@]} == 0)); then
  echo "hf-apply-topics: no active Fruit profiles for tenant $tenant" >&2
  exit 1
fi

mkdir -p "$ZF_REPO_DIR/tmp"
will_send_file=$(mktemp "$ZF_REPO_DIR/tmp/hf-topics-will-send.XXXXXX")
for path in "${topic_paths[@]}"; do
  topic_parent=${path%/topics/*}
  skill=${topic_parent##*/}
  filename=${path##*/}
  runtime_path=${path#packages/}
  runtime_path=${runtime_path#*/}
  variant_path=${runtime_path#runtime/vecta/variants/}
  variant=${variant_path%%/*}
  template_path=$template_root/$variant/runtime/vecta/variants/$variant_path
  printf 'topic %s\n' "$path" >> "$will_send_file"
  printf 'template %s:%s\n' "$template_container" "$template_path" >> "$will_send_file"
  for row in "${profile_rows[@]}"; do
    IFS='|' read -r container home <<< "$row"
    printf 'profile %s:%s/skills/managed/%s/topics/%s\nprofile %s:%s/runtime-skills/%s/topics/%s\n' \
      "$container" "$home" "$skill" "$filename" "$container" "$home" "$skill" "$filename" >> "$will_send_file"
  done
  printf 'WILL-SEND: %s -> template=1 profile=%s x 2=%s\n' \
    "$path" "${#profile_rows[@]}" "$(( ${#profile_rows[@]} * 2 ))"
done
printf 'WILL-SEND-DETAILS: %s\n' "$will_send_file"
if [[ $mode == dry-run ]]; then
  hf_coverage_finish
  exit
fi

work=$(mktemp -d -p "$ZF_REPO_DIR/tmp" hf-topics.XXXXXX)
trap 'rm -r -- "$work"' EXIT
mkdir -p "$work/files"
: > "$work/plan.tsv"
: > "$work/profiles.tsv"
index=0
for path in "${topic_paths[@]}"; do
  index=$((index + 1))
  key=$(printf '%04d' "$index")
  topic_parent=${path%/topics/*}
  skill=${topic_parent##*/}
  filename=${path##*/}
  runtime_path=${path#packages/}
  runtime_path=${runtime_path#*/}
  variant_path=${runtime_path#runtime/vecta/variants/}
  variant=${variant_path%%/*}
  template_path=$template_root/$variant/runtime/vecta/variants/$variant_path
  if git -C "$repo" cat-file -e "$candidate_sha:$path" 2>/dev/null; then
    git -C "$repo" show "$candidate_sha:$path" > "$work/files/$key"
    action=copy
  else
    action=delete
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$action" "$key" "$skill" "$filename" "$path" "$template_path" >> "$work/plan.tsv"
done
for row in "${profile_rows[@]}"; do printf '%s\n' "$row" >> "$work/profiles.tsv"; done
bundle="$work/topics.tar.gz"
tar -C "$work" -czf "$bundle" plan.tsv profiles.tsv files
ssh -o ConnectTimeout=8 "$host" "bash -s -- $backup_root $coord_root $tag" <<'PREPARE'
set -euo pipefail
backup_root=$1 coord_root=$2 tag=$3
mkdir -p -- "$backup_root" "$coord_root"
[[ ! -e "$backup_root/$tag-topics" ]] || { echo 'hf-apply-topics: backup tag already exists' >&2; exit 1; }
PREPARE
scp -q "$bundle" "$host:$backup_root/.$tag-topics.tar.gz"
scp -q "$here/register-release-drift-carried.sh" "$host:$backup_root/.$tag-register-release-drift-carried.sh"
scp -q "$coord" "$host:$coord_root/COORD-$tag-topics.md"
ssh -o ConnectTimeout=8 "$host" "bash -s -- install $tag $carrier $backup_root $registry $template_container $template_root $backup_root/.$tag-topics.tar.gz $backup_root/.$tag-register-release-drift-carried.sh" <<'REMOTE'
set -euo pipefail
mode=$1 tag=$2 carrier=$3 backup_root=$4 registry=$5 template_container=$6 template_root=$7 bundle=$8 register=$9
B=$backup_root/$tag-topics
[[ $mode == install && $tag =~ ^[a-z0-9][a-z0-9-]{0,62}$ && $carrier =~ ^([0-9a-f]{40}|[0-9a-f]{64}|[1-9][0-9]*)$ && \
  $template_container =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && $template_root == /* && /$template_root/ != */../* && \
  $bundle == "$backup_root/.$tag-topics.tar.gz" && $register == "$backup_root/.$tag-register-release-drift-carried.sh" ]] || {
  echo 'hf-apply-topics: invalid remote install arguments' >&2
  exit 1
}
[[ ! -e $B ]] || { echo 'hf-apply-topics: backup tag already exists' >&2; exit 1; }
stage=$backup_root/.$tag-topics-stage-$BASHPID
mkdir -p "$B/files"
exec 2> >(tee -a "$B/install.log" >&2)
mkdir -p "$stage"
trap 'rm -r -- "$stage"; rm -- "$bundle" "$register"' EXIT
run_destination() {
  local destination_index=$1 container=$2 path=$3
  shift 3
  if ! "$@"; then
    printf 'hf-apply-topics: destination #%s failed at %s:%s\n' "$destination_index" "$container" "$path" >&2
    exit 1
  fi
}
tar -C "$stage" -xzf "$bundle"
[[ -s $stage/plan.tsv && -s $stage/profiles.tsv && -r $register ]] || {
  echo 'hf-apply-topics: staged topic plan is incomplete' >&2
  exit 1
}
: > "$B/manifest.tsv"
: > "$B/registry-existed"
mkdir -p -- "$(dirname -- "$registry")"
if [[ -e $registry ]]; then
  [[ -f $registry ]] || { echo 'hf-apply-topics: release-drift registry is not a file' >&2; exit 1; }
  cp -p -- "$registry" "$B/registry"
  printf 'yes\n' > "$B/registry-existed"
else
  printf 'no\n' > "$B/registry-existed"
fi
destinations=$stage/destinations.tsv
: > "$destinations"
while IFS=$'\t' read -r action key skill filename source_path template_path extra; do
  [[ $action == copy || $action == delete ]] && [[ $key =~ ^[0-9]{4}$ ]] && \
    [[ $skill =~ ^[A-Za-z0-9_.-]+$ && $filename =~ ^[A-Za-z0-9_.-]+\.md$ && \
    $source_path =~ ^packages/[A-Za-z0-9_.-]+/runtime/vecta/variants/.+/topics/[A-Za-z0-9_.-]+\.md$ && \
    $template_path =~ ^/[^[:space:]]+$ && /$template_path/ != */../* && -z $extra ]] || {
    echo 'hf-apply-topics: invalid staged topic plan' >&2
    exit 1
  }
  if ! template_directory_state=$(docker exec "$template_container" sh -c 'if test -d "$1"; then printf present; else printf missing; fi' sh "$(dirname -- "$template_path")"); then
    printf 'hf-apply-topics: cannot inspect template directory at %s:%s\n' "$template_container" "$template_path" >&2
    exit 1
  fi
  case "$template_directory_state" in
    present) printf '%s\t%s\t%s\t%s\n' "$action" "$key" "$template_container" "$template_path" >> "$destinations" ;;
    missing) printf 'SKIPPED template %s:%s: template directory does not exist\n' "$template_container" "$template_path" ;;
    *) printf 'hf-apply-topics: invalid template directory state for %s:%s\n' "$template_container" "$template_path" >&2; exit 1 ;;
  esac
  while IFS='|' read -r container home extra; do
    [[ -n $container ]] || continue
    [[ $container =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && \
      ( $home == /data/openclaw/hermes || $home =~ ^/data/vecta/hermes/profiles/[a-z0-9][a-z0-9_-]{0,63}$ ) && -z $extra ]] || {
      echo 'hf-apply-topics: invalid staged profile mapping' >&2
      exit 1
    }
    printf '%s\t%s\t%s\t%s\n' "$action" "$key" "$container" "$home/skills/managed/$skill/topics/$filename" >> "$destinations"
    printf '%s\t%s\t%s\t%s\n' "$action" "$key" "$container" "$home/runtime-skills/$skill/topics/$filename" >> "$destinations"
  done < "$stage/profiles.tsv"
done < "$stage/plan.tsv"
[[ -s $destinations ]] || { echo 'hf-apply-topics: no destinations in staged plan' >&2; exit 1; }
index=0
while IFS=$'\t' read -r action key container path; do
  index=$((index + 1))
  [[ $container =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && $path == /* && /$path/ != */../* ]] || {
    echo 'hf-apply-topics: invalid topic destination' >&2
    exit 1
  }
  if docker exec "$container" test -f "$path"; then
    key=$(printf '%06d' "$index")
    run_destination "$index" "$container" "$path" docker cp "$container:$path" "$B/files/$key"
    printf '%s\t%s\tpresent\t%s\n' "$container" "$path" "$key" >> "$B/manifest.tsv"
  else
    key=$(printf '%06d' "$index")
    printf '%s\t%s\tmissing\t%s\n' "$container" "$path" "$key" >> "$B/manifest.tsv"
  fi
done < "$destinations"
index=0
while IFS=$'\t' read -r action key container path; do
  index=$((index + 1))
  if [[ $action == copy ]]; then
    run_destination "$index" "$container" "$path" docker exec "$container" mkdir -p -- "$(dirname -- "$path")"
    run_destination "$index" "$container" "$path" docker cp "$stage/files/$key" "$container:$path"
    installed=$B/installed-$index
    run_destination "$index" "$container" "$path" docker cp "$container:$path" "$installed"
    run_destination "$index" "$container" "$path" cmp -s "$stage/files/$key" "$installed"
    run_destination "$index" "$container" "$path" bash "$register" "$registry" "$container" "$path" "$carrier" "$installed"
  else
    if docker exec "$container" test -f "$path"; then run_destination "$index" "$container" "$path" docker exec "$container" rm -- "$path"; fi
    if docker exec "$container" test -f "$path"; then
      printf 'hf-apply-topics: destination #%s failed at %s:%s\n' "$index" "$container" "$path" >&2
      exit 1
    fi
    registry_tmp=$B/registry-clean-$index
    if [[ -r $registry ]]; then
      awk -F '\t' -v container="$container" -v path="$path" '$1 != container || $2 != path' "$registry" > "$registry_tmp"
      mv -- "$registry_tmp" "$registry"
    fi
  fi
done < "$destinations"
echo "hf-apply-topics: installed sha=$carrier tag=$tag backup=$B"
REMOTE
hf_coverage_finish
