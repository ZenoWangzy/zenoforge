#!/usr/bin/env bash
transport_path="$(dirname -- "${BASH_SOURCE[0]}")/../lib.d/transport.sh"
if [[ ! -f "$transport_path" ]]; then transport_path="$(git rev-parse --show-toplevel)/engine/lib.d/transport.sh"; fi
source "$transport_path"
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$here/../config.sh"
source "$here/hf-coverage.sh"
config=$(zf_config_file hotfix.json) || config=
usage() {
  echo 'usage: hf-apply-webui-static.sh <sha> <tag> <coord.md> | --restore <tag>' >&2
  exit 2
}
valid_tag() { [[ $1 =~ ^[a-z0-9][a-z0-9-]{0,47}$ ]]; }
valid_sha() { [[ $1 =~ ^[0-9a-f]{7,40}$ ]]; }
(($#)) || usage
mode=install
if [[ $1 == --restore ]]; then
  (($# == 2)) && valid_tag "$2" || usage
  mode=restore
  tag=$2
  coord=
  sha=
else
  (($# == 3)) && valid_sha "$1" && valid_tag "$2" && [[ -f $3 ]] || usage
  sha=$1
  tag=$2
  coord=$3
fi

if ! jq -e '.apply_dist | type == "object" and ([.host,.host_env,.repo_env,.release_unit,.backup_root,.coord_root,.registry,.repo_home_relative] | all(.[]; type == "string" and test("^[A-Za-z0-9_./@-]+$"))) and ([.host_env,.repo_env] | all(.[]; test("^[A-Za-z_][A-Za-z0-9_]*$"))) and ([.backup_root,.coord_root,.registry] | all(.[]; startswith("/"))) and (.repo_home_relative | startswith("/") | not)' "$config" >/dev/null 2>&1; then
  echo 'hf-apply-webui-static: invalid hotfix installation configuration' >&2
  exit 1
fi
mapfile -t fields < <(jq -r '.apply_dist | .host,.host_env,.repo_env,.release_unit,.backup_root,.coord_root,.registry,.repo_home_relative' "$config")
read -r host host_env repo_env unit backup coord_root registry repo_home_relative < <(printf '%s ' "${fields[@]}"; printf '\n')
host=${!host_env:-$host}
repo=${!repo_env:-$HOME/$repo_home_relative}
[[ $host =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ && $unit =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ && /$repo_home_relative/ != */../* && /$backup/ != */../* && /$coord_root/ != */../* && /$registry/ != */../* ]] || {
  echo 'hf-apply-webui-static: invalid host or path' >&2
  exit 1
}
[[ -d $repo ]] || { echo 'hf-apply-webui-static: product checkout is unavailable' >&2; exit 1; }
! systemctl --user is-active --quiet "$unit" || { echo 'hf-apply-webui-static: release is active; hold' >&2; exit 1; }

work_root="$ZF_REPO_DIR/tmp"
mkdir -p -- "$work_root"
work=$(mktemp -d -p "$work_root" hf-apply-webui-static.XXXXXX)
lock_held=0
deployment_id=
deployment_status_pending=0
source_repository=
cleanup() {
  local rc=$?
  set +e
  if [[ -n $deployment_id && $deployment_status_pending == 1 ]]; then
    gh api "repos/$source_repository/deployments/$deployment_id/statuses" -f state=failure -f environment=production -f 'description=webui static operation failed' >/dev/null 2>&1
  fi
  if [[ $lock_held == 1 ]]; then mypc_deploy_lock_release >/dev/null 2>&1; fi
  [[ ! -d $work ]] || rm -r -- "$work"
  exit "$rc"
}
trap cleanup EXIT

git -C "$repo" fetch -q origin main
source_repository=$(cd -- "$repo" && gh repo view --json nameWithOwner --jq .nameWithOwner)
[[ $source_repository =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo 'hf-apply-webui-static: invalid product GitHub repository' >&2; exit 1; }
git -C "$repo" show origin/main:scripts/release/mypc-deploy-lock.sh > "$work/mypc-deploy-lock.sh"
source "$work/mypc-deploy-lock.sh"

if [[ $mode == install ]]; then
  if git -C "$repo" merge-base --is-ancestor "$sha" origin/main 2>/dev/null; then
    sha=$(git -C "$repo" rev-parse --verify "$sha^{commit}")
    carrier=$sha
  else
    unset GH_TOKEN
    pr=$(gh pr list --repo "$source_repository" --label hotfix --state open --json number,headRefOid -q ".[] | select(.headRefOid | startswith(\"$sha\")) | .number" | head -1)
    [[ $pr =~ ^[1-9][0-9]*$ ]] || { echo "hf-apply-webui-static: $sha is neither on origin/main nor an open hotfix PR head" >&2; exit 1; }
    git -C "$repo" fetch -q origin "pull/$pr/head"
    sha=$(git -C "$repo" rev-parse --verify "$sha^{commit}")
    carrier=$pr
  fi
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || { echo 'hf-apply-webui-static: invalid source revision' >&2; exit 1; }
  hf_coverage_begin "$repo" "$sha" webui-static "$coord"
  git -C "$repo" show "$sha:scripts/checks/build-image-parity.sh" > "$work/build-image-parity.sh"
  npm_registry_default=$(sed -nE 's/^[[:space:]]*npm_registry="\$\{NPM_REGISTRY:-([^}]*)\}"$/\1/p' "$work/build-image-parity.sh" | head -1)
  alpine_mirror_default=$(sed -nE 's/^[[:space:]]*alpine_mirror="\$\{ALPINE_MIRROR:-([^}]*)\}"$/\1/p' "$work/build-image-parity.sh" | head -1)
  [[ $npm_registry_default =~ ^https?://[A-Za-z0-9_./:-]+$ && $alpine_mirror_default =~ ^https?://[A-Za-z0-9_./:-]+$ ]] || {
    echo 'hf-apply-webui-static: release build registry defaults are unavailable' >&2
    exit 1
  }
  npm_registry=${NPM_REGISTRY:-${NPM_CONFIG_REGISTRY:-${npm_config_registry:-$npm_registry_default}}}
  alpine_mirror=${ALPINE_MIRROR:-$alpine_mirror_default}
  base_image_registry=${DOCKER_BASE_IMAGE_SOURCE_REGISTRY:-127.0.0.1:8083}
  git -C "$repo" archive --format=tar "$sha" > "$work/source.tar"
fi

DEPLOY_HOST=$host
AGENT_HOME="$work/lock-state"
RUNNER_TEMP=$work
mkdir -p -- "$AGENT_HOME"
mypc_deploy_lock_acquire "hf-apply-webui-static $tag" "sha=${sha:-restore} tag=$tag" 'open-webui open-webui-proxy'
lock_held=1

if [[ $mode == restore ]]; then
  restore_info=$(ssh -o ConnectTimeout=8 "$host" "bash -s -- $tag $backup" <<'REMOTE'
set -euo pipefail
tag=$1 backup=$2
pointer=$backup/$tag-latest
[[ -r $pointer ]] || { echo "hf-apply-webui-static: no backup for tag $tag" >&2; exit 1; }
B=$(<"$pointer")
[[ $B == "$backup/$tag-"* && /$B/ != */../* && -d $B && -s $B/baseline.sha && -s $B/containers.tsv ]] || { echo 'hf-apply-webui-static: invalid backup pointer' >&2; exit 1; }
baseline=$(<"$B/baseline.sha")
[[ $baseline =~ ^[0-9a-f]{40}$ ]] || { echo 'hf-apply-webui-static: invalid backup baseline' >&2; exit 1; }
IFS=$'\t' read -r proxy app < "$B/containers.tsv"
[[ $proxy =~ ^[A-Za-z0-9_.-]+$ && $app =~ ^[A-Za-z0-9_.-]+$ && $proxy != "$app" ]] || { echo 'hf-apply-webui-static: invalid backup container names' >&2; exit 1; }
printf '%s\t%s\t%s\t%s\n' "$B" "$baseline" "$proxy" "$app"
REMOTE
  )
  IFS=$'\t' read -r backup_dir baseline_sha proxy_container app_container <<< "$restore_info"
  [[ $backup_dir == "$backup/$tag-"* && $baseline_sha =~ ^[0-9a-f]{40}$ && $proxy_container =~ ^[A-Za-z0-9_.-]+$ && $app_container =~ ^[A-Za-z0-9_.-]+$ ]] || { echo 'hf-apply-webui-static: invalid restore snapshot' >&2; exit 1; }
  actor=$(gh api user | jq -er '.login | select(type == "string")')
  [[ $actor =~ ^[A-Za-z0-9-]+$ ]] || { echo 'hf-apply-webui-static: invalid GitHub actor' >&2; exit 1; }
  deployment_body=$(jq -cn --arg sha "$baseline_sha" --arg actor "$actor" '{ref:$sha,environment:"production",auto_merge:false,required_contexts:[],payload:{actor:$actor}}')
  deployment_id=$(gh api "repos/$source_repository/deployments" --input - <<< "$deployment_body" | jq -er '.id | select(type == "number")')
  [[ $deployment_id =~ ^[0-9]+$ ]] || { echo 'hf-apply-webui-static: invalid GitHub Deployment id' >&2; exit 1; }
  deployment_status_pending=1
  gh api "repos/$source_repository/deployments/$deployment_id/statuses" -f state=in_progress -f environment=production -f "description=webui static restore $tag" >/dev/null
  ssh -o ConnectTimeout=8 "$host" "bash -s -- $tag $backup_dir $registry $repo_home_relative $proxy_container $app_container" <<'REMOTE'
set -euo pipefail
tag=$1 B=$2 registry=$3 repo_home_relative=$4 proxy=$5 app=$6
proxy_root=/usr/share/nginx/open-webui/chat
artifact_path=/usr/share/nginx/open-webui/rewrite-artifact.json
app_root=/app/build
[[ $repo_home_relative != /* && /$repo_home_relative/ != */../* && -s $B/installed-files.tsv && -r $B/registry-existed && -r $B/ui-blocks-root-existed && -s $B/baseline.sha ]] || { echo 'hf-apply-webui-static: backup is incomplete' >&2; exit 1; }
ui_root=$HOME/$repo_home_relative/infra/open-webui/ui-blocks-static
restored=0
restore_file() {
  local container=$1 path=$2 saved=$3 live_copy expected=present
  if [[ -f $saved ]]; then
    docker cp "$saved" "$container:$path"
  else
    expected=absent
    if docker exec "$container" test -e "$path"; then docker exec "$container" rm -- "$path"; fi
  fi
  if [[ $expected == present ]]; then
    live_copy=$B/restore-check-$restored
    docker cp "$container:$path" "$live_copy"
    cmp -s "$saved" "$live_copy" || { echo "hf-apply-webui-static: restore verification failed for $container:$path" >&2; exit 1; }
    rm -- "$live_copy"
  else
    docker exec "$container" test ! -e "$path"
  fi
  restored=$((restored + 1))
}
while IFS=$'\t' read -r container path; do
  [[ -n $container && -n $path ]] || continue
  if [[ $container == "$app" && $path == "$app_root/index.html" ]]; then continue; fi
  case "$container:$path" in
    "$proxy:$proxy_root/"*) relative=${path#"$proxy_root"/}; saved=$B/live/proxy/chat/$relative ;;
    "$proxy:$artifact_path") saved=$B/live/proxy/rewrite-artifact.json ;;
    "$app:$app_root/"*) relative=${path#"$app_root"/}; saved=$B/live/app/build/$relative ;;
    *) echo 'hf-apply-webui-static: backup manifest contains an unexpected path' >&2; exit 1 ;;
  esac
  restore_file "$container" "$path" "$saved"
done < "$B/installed-files.tsv"
if [[ -s $B/live/app/build/index.html ]]; then restore_file "$app" "$app_root/index.html" "$B/live/app/build/index.html"; fi
if [[ $(<"$B/ui-blocks-root-existed") == yes ]]; then
  [[ -d $ui_root && -d $B/live/ui-blocks-static ]] || { echo 'hf-apply-webui-static: UI block static backup is missing' >&2; exit 1; }
  for pointer in current previous; do
    live_pointer=$ui_root/$pointer
    saved_pointer=$B/live/ui-blocks-static/$pointer
    if [[ -L $saved_pointer ]]; then
      pointer_target=$(readlink -- "$saved_pointer")
      [[ $pointer_target =~ ^releases/[0-9a-f]{16}$ ]] || { echo 'hf-apply-webui-static: invalid UI block pointer backup' >&2; exit 1; }
      pointer_tmp=$ui_root/.$pointer.restore.$BASHPID
      ln -s -- "$pointer_target" "$pointer_tmp"
      mv -Tf -- "$pointer_tmp" "$live_pointer"
      [[ $(readlink -- "$live_pointer") == "$pointer_target" ]] || { echo 'hf-apply-webui-static: UI block pointer restore failed' >&2; exit 1; }
    else
      [[ ! -e $saved_pointer && ! -L $saved_pointer ]] || { echo 'hf-apply-webui-static: invalid UI block pointer snapshot' >&2; exit 1; }
      if [[ -e $live_pointer || -L $live_pointer ]]; then rm -- "$live_pointer"; fi
      [[ ! -e $live_pointer && ! -L $live_pointer ]] || { echo 'hf-apply-webui-static: UI block pointer removal failed' >&2; exit 1; }
    fi
    restored=$((restored + 1))
  done
else
  [[ $(<"$B/ui-blocks-root-existed") == no ]] || { echo 'hf-apply-webui-static: invalid UI block root snapshot' >&2; exit 1; }
  if [[ -d $ui_root ]]; then rm -r -- "$ui_root"; fi
  [[ ! -e $ui_root && ! -L $ui_root ]] || { echo 'hf-apply-webui-static: UI block root removal failed' >&2; exit 1; }
  restored=$((restored + 1))
fi
if [[ $(<"$B/registry-existed") == yes ]]; then
  cp -p -- "$B/registry-before.tsv" "$registry"
else
  [[ ! -e $registry ]] || rm -- "$registry"
fi
http_status=$(curl --noproxy '*' -sS --max-time 15 -o /dev/null -w '%{http_code}' http://127.0.0.1:3002/chat/)
[[ $http_status == 200 ]] || { echo 'hf-apply-webui-static: /chat/ did not return 200 after restore' >&2; exit 1; }
printf 'restored_sha=%s\nrestored_files=%s\n' "$(<"$B/baseline.sha")" "$restored"
REMOTE
  gh api "repos/$source_repository/deployments/$deployment_id/statuses" -f state=success -f environment=production -f "description=webui static restore $tag" >/dev/null
  deployment_status_pending=0
  echo "hf-apply-webui-static: restored sha=$baseline_sha tag=$tag"
  exit 0
fi

deployments=$(gh api "repos/$source_repository/deployments?environment=production&per_page=100")
jq -e 'type == "array" and all(.[]; (.id | type == "number") and (.sha | type == "string" and test("^[0-9a-f]{40}$")) and ((.payload // {}) | type == "object"))' <<< "$deployments" >/dev/null || {
  echo 'hf-apply-webui-static: invalid production Deployment list' >&2
  exit 1
}
baseline_sha=
open_webui_image=
deployment_count=$(jq 'length' <<< "$deployments")
successful_deployment_count=0
last_deployment_status=none
while IFS= read -r deployment; do
  id=$(jq -r '.id' <<< "$deployment")
  status=$(gh api "repos/$source_repository/deployments/$id/statuses?per_page=100" | jq -r 'if .[0].state == "inactive" and any(.[]; .state == "success") then "success" else (.[0].state // empty) end')
  last_deployment_status=${status:-empty}
  [[ $status == success ]] || continue
  successful_deployment_count=$((successful_deployment_count + 1))
  if [[ -z $baseline_sha ]] && ! jq -e '(.payload | keys == ["actor"]) and (.payload.actor | type == "string")' <<< "$deployment" >/dev/null; then
    baseline_sha=$(jq -r '.sha' <<< "$deployment")
  fi
  image_candidate=$(jq -r '.payload.open_webui_image // empty' <<< "$deployment")
  if [[ -z $open_webui_image && -n $image_candidate && $image_candidate != unchanged ]]; then open_webui_image=$image_candidate; fi
  [[ -n $baseline_sha && -n $open_webui_image ]] && break
done < <(jq -c '.[]' <<< "$deployments")
if [[ ! $baseline_sha =~ ^[0-9a-f]{40}$ || ! $open_webui_image =~ ^[A-Za-z0-9_./:@-]+$ ]]; then
  image_found=no
  [[ -n $open_webui_image ]] && image_found=yes
  printf 'hf-apply-webui-static: successful production image baseline is unavailable (records=%s successful=%s last_status=%s sha_chars=%s image_found=%s)\n' "$deployment_count" "$successful_deployment_count" "$last_deployment_status" "${#baseline_sha}" "$image_found" >&2
  exit 1
fi
git -C "$repo" merge-base --is-ancestor "$baseline_sha" "$sha" 2>/dev/null || {
  echo 'hf-apply-webui-static: selected SHA does not contain the production image baseline' >&2
  exit 1
}
while IFS= read -r -d '' changed_path; do
  route=$(hf_coverage_route "$changed_path")
  if ! hf_coverage_route_matches "$route" webui-static; then
    printf 'hf-apply-webui-static: %s -> %s\n' "$changed_path" "$(hf_coverage_route_label "$route")" >&2
    hf_coverage_mark_not_shipped "$changed_path"
    hf_coverage_finish
    exit 3
  fi
done < <(git -C "$repo" diff --name-only -z "$baseline_sha" "$sha")

actor=$(gh api user | jq -er '.login | select(type == "string")')
[[ $actor =~ ^[A-Za-z0-9-]+$ ]] || { echo 'hf-apply-webui-static: invalid GitHub actor' >&2; exit 1; }
deployment_body=$(jq -cn --arg sha "$sha" --arg actor "$actor" '{ref:$sha,environment:"production",auto_merge:false,required_contexts:[],payload:{actor:$actor}}')
deployment_id=$(gh api "repos/$source_repository/deployments" --input - <<< "$deployment_body" | jq -er '.id | select(type == "number")')
[[ $deployment_id =~ ^[0-9]+$ ]] || { echo 'hf-apply-webui-static: invalid GitHub Deployment id' >&2; exit 1; }
deployment_status_pending=1
gh api "repos/$source_repository/deployments/$deployment_id/statuses" -f state=in_progress -f environment=production -f "description=webui static install $tag" >/dev/null

run_id=$(date -u +%Y%m%dT%H%M%SZ)-$BASHPID
backup_dir=$backup/$tag-$run_id
ssh -o ConnectTimeout=8 "$host" "mkdir -p -- $backup $coord_root $backup_dir"
scp -q "$work/source.tar" "$host:$backup_dir/source.tar"
scp -q "$here/register-release-drift-carried.sh" "$host:$backup_dir/register-release-drift-carried.sh"
scp -q "$coord" "$host:$coord_root/COORD-$(date -u +%Y%m%d)-hotfix-webui-static-$tag.md"
ssh -o ConnectTimeout=8 "$host" "bash -s -- $tag $sha $baseline_sha $carrier $backup_dir $registry $repo_home_relative $open_webui_image $npm_registry $alpine_mirror $base_image_registry" <<'REMOTE'
set -euo pipefail
tag=$1 sha=$2 baseline=$3 carrier=$4 B=$5 registry=$6 repo_home_relative=$7 open_webui_image=$8 npm_registry=$9 alpine_mirror=${10} base_image_registry=${11}
proxy_root=/usr/share/nginx/open-webui/chat
artifact_path=/usr/share/nginx/open-webui/rewrite-artifact.json
app_root=/app/build
S=$B/stage
R=$B/register-release-drift-carried.sh
[[ $sha =~ ^[0-9a-f]{40}$ && $baseline =~ ^[0-9a-f]{40}$ && ( $carrier =~ ^[0-9a-f]{40}$ || $carrier =~ ^[1-9][0-9]*$ ) && $repo_home_relative != /* && /$repo_home_relative/ != */../* && $open_webui_image =~ ^[A-Za-z0-9_./:@-]+$ && $npm_registry =~ ^https?://[A-Za-z0-9_./:-]+$ && $alpine_mirror =~ ^https?://[A-Za-z0-9_./:-]+$ && $base_image_registry =~ ^[A-Za-z0-9_.:-]+$ ]] || exit 2
repo_root=$HOME/$repo_home_relative
ui_root=$repo_root/infra/open-webui/ui-blocks-static
SRC=$B/source
[[ -d $repo_root/infra/open-webui && -d $ui_root ]] || { echo 'hf-apply-webui-static: production Compose checkout or UI block mount path is unavailable' >&2; exit 1; }
mkdir -p -- "$B/live/proxy" "$B/live/app" "$S" "$(dirname -- "$registry")" "$SRC"
tar -C "$SRC" -xf "$B/source.tar"
[[ -r $SRC/infra/open-webui/Dockerfile && -r $SRC/scripts/release/publish-ui-blocks-static.mjs && -r $SRC/packages/ui-blocks/package.json ]] || { echo 'hf-apply-webui-static: release source archive is incomplete' >&2; exit 1; }
container_name_for_service() {
  awk -v service="$1" '
    $0 == "  " service ":" { in_service=1; next }
    in_service && /^  [^[:space:]]/ { exit }
    in_service && $1 == "container_name:" { print $2; exit }
  ' "$2"
}
proxy=$(container_name_for_service open-webui-proxy "$SRC/infra/open-webui/docker-compose.open-webui.yml")
app=$(container_name_for_service open-webui "$SRC/infra/open-webui/docker-compose.open-webui.yml")
[[ $proxy =~ ^[A-Za-z0-9_.-]+$ && $app =~ ^[A-Za-z0-9_.-]+$ && $proxy != "$app" ]] || {
  echo 'hf-apply-webui-static: release Compose container names are unavailable' >&2
  exit 1
}
ui_blocks_package=$(jq -er '.name | select(type == "string" and test("^@[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))' "$SRC/packages/ui-blocks/package.json")
export DOCKER_BUILDKIT=0
node_context="node:22-alpine3.20=docker-image://$base_image_registry/node:22-alpine3.20@sha256:2289fb1fba0f4633b08ec47b94a89c7e20b829fc5679f9b7b298eaa2f1ed8b7e"
images=()
containers=()
cleanup_build() {
  local rc=$?
  set +e
  for container in "${containers[@]}"; do docker rm "$container" >/dev/null 2>&1; done
  for image in "${images[@]}"; do docker image rm "$image" >/dev/null 2>&1; done
  return "$rc"
}
trap cleanup_build EXIT
build_stage() {
  local target=$1 image=$2
  docker buildx build --builder default --platform linux/amd64 --provenance=false --sbom=false --progress=plain --network host \
    --build-context "$node_context" --build-arg "NPM_REGISTRY=$npm_registry" --build-arg "ALPINE_MIRROR=$alpine_mirror" \
    --build-arg "OPENWEBUI_IMAGE=$open_webui_image" --target "$target" --tag "$image" --load \
    -f "$SRC/infra/open-webui/Dockerfile" "$SRC" >/dev/null
}
pin_tag="webui-static:$sha-$tag-$BASHPID-pin"
frontend_tag="webui-static:$sha-$tag-$BASHPID-frontend"
ui_blocks_tag="webui-static:$sha-$tag-$BASHPID-ui-blocks"
images+=("$pin_tag" "$frontend_tag" "$ui_blocks_tag")
build_stage pinned-assets "$pin_tag"
build_stage frontend "$frontend_tag"
build_stage ui-blocks "$ui_blocks_tag"
pin_container=$(docker create "$pin_tag")
frontend_container=$(docker create "$frontend_tag")
ui_blocks_container=$(docker create "$ui_blocks_tag" pnpm --filter "$ui_blocks_package" build:static)
containers+=("$pin_container" "$frontend_container" "$ui_blocks_container")
mkdir -p -- "$S/nginx-assets" "$S/frontend-build" "$S/frontend-assets" "$S/ui-blocks-static"
docker cp "$pin_container:/app/nginx-assets/." "$S/nginx-assets/"
docker cp "$pin_container:/app/rewrite-artifact.json" "$S/rewrite-artifact.json"
docker cp "$frontend_container:/app/build/." "$S/frontend-build/"
docker start --attach "$ui_blocks_container" >/dev/null
docker cp "$ui_blocks_container:/workspace/packages/ui-blocks/dist/static/." "$S/ui-blocks-static/"
[[ -s $S/rewrite-artifact.json && -s $S/frontend-build/index.html && -s $S/ui-blocks-static/manifest.json ]] || {
  echo 'hf-apply-webui-static: a release Docker target omitted required output' >&2
  exit 1
}
[[ ! -e $S/nginx-assets/static/ui-blocks ]] || { echo 'hf-apply-webui-static: nginx release output overlaps the mounted UI block directory' >&2; exit 1; }
cp -- "$SRC/scripts/release/publish-ui-blocks-static.mjs" "$B/publish-ui-blocks-static.mjs"
rm -r -- "$SRC"
rm -- "$B/source.tar"
cp -a -- "$S/frontend-build/." "$S/frontend-assets/"
rm -- "$S/frontend-assets/index.html"
docker cp "$proxy:$proxy_root" "$B/live/proxy/chat"
docker cp "$proxy:$artifact_path" "$B/live/proxy/rewrite-artifact.json"
docker cp "$app:$app_root" "$B/live/app/build"
if [[ -d $ui_root ]]; then
  cp -a -- "$ui_root" "$B/live/ui-blocks-static"
  printf 'yes\n' > "$B/ui-blocks-root-existed"
else
  printf 'no\n' > "$B/ui-blocks-root-existed"
fi
if [[ -e $registry ]]; then
  cp -p -- "$registry" "$B/registry-before.tsv"
  printf 'yes\n' > "$B/registry-existed"
else
  printf 'no\n' > "$B/registry-existed"
fi
printf '%s\n' "$baseline" > "$B/baseline.sha"
printf '%s\t%s\n' "$proxy" "$app" > "$B/containers.tsv"
: > "$B/installed-files.tsv"
record_manifest_tree() {
  local container=$1 source=$2 target=$3 file relative
  while IFS= read -r -d '' file; do
    relative=${file#"$source"/}
    [[ $relative != *$'\t'* && $relative != *$'\n'* ]] || { echo 'hf-apply-webui-static: unsafe artifact path' >&2; exit 1; }
    printf '%s\t%s\n' "$container" "$target/$relative" >> "$B/installed-files.tsv"
  done < <(find "$source" -type f -print0)
}
record_manifest_tree "$proxy" "$S/nginx-assets" "$proxy_root"
printf '%s\t%s\n' "$proxy" "$artifact_path" >> "$B/installed-files.tsv"
while IFS= read -r -d '' file; do
  relative=${file#"$S/frontend-build"/}
  [[ $relative != index.html ]] || continue
  [[ $relative != *$'\t'* && $relative != *$'\n'* ]] || { echo 'hf-apply-webui-static: unsafe artifact path' >&2; exit 1; }
  printf '%s\t%s\n' "$app" "$app_root/$relative" >> "$B/installed-files.tsv"
done < <(find "$S/frontend-build" -type f -print0)
printf '%s\t%s\n' "$app" "$app_root/index.html" >> "$B/installed-files.tsv"
backup_root=${B%/*}
pointer_tmp=$backup_root/$tag-latest.$BASHPID
printf '%s\n' "$B" > "$pointer_tmp"
mv -- "$pointer_tmp" "$backup_root/$tag-latest"
docker cp "$S/nginx-assets/." "$proxy:$proxy_root/"
docker cp "$S/rewrite-artifact.json" "$proxy:$artifact_path"
docker cp "$S/frontend-assets/." "$app:$app_root/"
static_version=$(sha256sum "$S/ui-blocks-static/manifest.json" | cut -c1-16)
node "$B/publish-ui-blocks-static.mjs" publish --artifact "$S/ui-blocks-static" --root "$ui_root" >/dev/null
published_root=$(realpath -- "$ui_root/current")
[[ $published_root == "$ui_root/releases/$static_version" ]] || { echo 'hf-apply-webui-static: published UI block release does not match the source manifest' >&2; exit 1; }
docker cp "$S/frontend-build/index.html" "$app:$app_root/index.html"
verified=0
register_tree() {
  local container=$1 source=$2 target=$3 file relative container_path installed_copy
  while IFS= read -r -d '' file; do
    relative=${file#"$source"/}
    container_path=$target/$relative
    installed_copy=$B/installed-from-main/$container/$relative
    mkdir -p -- "$(dirname -- "$installed_copy")"
    docker cp "$container:$container_path" "$installed_copy"
    cmp -s "$file" "$installed_copy" || { echo "hf-apply-webui-static: installed file differs at $container:$container_path" >&2; exit 1; }
    bash "$R" "$registry" "$container" "$container_path" "$carrier" "$installed_copy"
    verified=$((verified + 1))
  done < <(find "$source" -type f -print0)
}
register_tree "$proxy" "$S/nginx-assets" "$proxy_root"
installed_copy=$B/installed-from-main/$proxy/rewrite-artifact.json
mkdir -p -- "$(dirname -- "$installed_copy")"
docker cp "$proxy:$artifact_path" "$installed_copy"
cmp -s "$S/rewrite-artifact.json" "$installed_copy" || { echo 'hf-apply-webui-static: installed rewrite artifact differs' >&2; exit 1; }
bash "$R" "$registry" "$proxy" "$artifact_path" "$carrier" "$installed_copy"
verified=$((verified + 1))
register_tree "$app" "$S/frontend-build" "$app_root"
register_ui_blocks() {
  local file relative container_path installed_copy
  while IFS= read -r -d '' file; do
    relative=${file#"$published_root"/}
    container_path=$proxy_root/static/ui-blocks/current/$relative
    installed_copy=$B/installed-from-main/$proxy/static/ui-blocks/current/$relative
    mkdir -p -- "$(dirname -- "$installed_copy")"
    docker cp "$proxy:$container_path" "$installed_copy"
    cmp -s "$file" "$installed_copy" || { echo "hf-apply-webui-static: installed UI block file differs at $container_path" >&2; exit 1; }
    bash "$R" "$registry" "$proxy" "$container_path" "$carrier" "$installed_copy"
    verified=$((verified + 1))
  done < <(find "$published_root" -type f -print0)
}
register_ui_blocks
http_status=$(curl --noproxy '*' -sS --max-time 15 -o /dev/null -w '%{http_code}' http://127.0.0.1:3002/chat/)
[[ $http_status == 200 ]] || { echo "hf-apply-webui-static: /chat/ returned $http_status" >&2; exit 1; }
printf 'backup=%s\nverified_files=%s\nui_blocks_version=%s\nchat_status=%s\n' "$B" "$verified" "$static_version" "$http_status"
REMOTE
gh api "repos/$source_repository/deployments/$deployment_id/statuses" -f state=success -f environment=production -f "description=webui static installed $tag" >/dev/null
deployment_status_pending=0
echo "hf-apply-webui-static: installed sha=$sha tag=$tag"
hf_coverage_finish
