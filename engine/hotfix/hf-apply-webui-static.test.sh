#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../test-env.sh"
trap 'rc=$?; printf "hf-apply-webui-static.test.sh: failed at line %s (exit %s)\n" "$LINENO" "$rc" >&2; exit "$rc"' ERR

p=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(git -C "$p/../.." rev-parse --show-toplevel)
mkdir -p "$root/tmp"
t=$(mktemp -d -p "$root/tmp" hf-apply-webui-static.XXXXXX)
trap 'rm -rf -- "$t" "$test_env_root"' EXIT
mkdir -p "$t/bin" "$t/config" "$t/repo/scripts/release" "$t/remote" "$t/containers" "$t/docker/images" "$t/build-output/nginx-assets/static" "$t/build-output/build/_app/immutable" "$t/build-output/ui-blocks-static/assets" "$HOME/checkout/infra/open-webui/ui-blocks-static/releases/1111111111111111/assets" "$HOME/checkout/infra/open-webui/ui-blocks-static/releases/2222222222222222/assets"
TEST_UI_ROOT="$HOME/checkout/infra/open-webui/ui-blocks-static"
export TEST_UI_ROOT

repo="$t/repo"
git -C "$repo" init -q -b main
git -C "$repo" config user.name test
git -C "$repo" config user.email test@example.invalid
mkdir -p "$repo/packages/ui-blocks/src" "$repo/infra/open-webui/source-patches"
printf 'FROM scratch\n' > "$repo/infra/open-webui/Dockerfile"
printf '{"name":"@fixture/ui-blocks"}\n' > "$repo/packages/ui-blocks/package.json"
mkdir -p "$repo/scripts/checks"
cat > "$repo/scripts/checks/build-image-parity.sh" <<'PARITY'
npm_registry="${NPM_REGISTRY:-https://registry.example.invalid/npm/}"
alpine_mirror="${ALPINE_MIRROR:-https://mirror.example.invalid/alpine}"
PARITY
cat > "$repo/infra/open-webui/docker-compose.open-webui.yml" <<'COMPOSE'
services:
  open-webui:
    container_name: app-fixture
  open-webui-proxy:
    container_name: proxy-fixture
COMPOSE
cat > "$repo/scripts/release/mypc-deploy-lock.sh" <<'LOCK'
mypc_deploy_lock_acquire() { printf 'acquire\n' >> "$LOCK_CALLS"; }
mypc_deploy_lock_release() { printf 'release\n' >> "$LOCK_CALLS"; }
LOCK
printf 'fixture publisher\n' > "$repo/scripts/release/publish-ui-blocks-static.mjs"
printf 'ui-base\n' > "$repo/packages/ui-blocks/src/card.ts"
git -C "$repo" add .
git -C "$repo" commit -qm base
base_sha=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" remote add origin "$repo"
printf 'proxy-candidate\n' > "$t/build-output/nginx-assets/static/candidate.js"
printf 'rewrite-candidate\n' > "$t/build-output/rewrite-artifact.json"
printf '<html>candidate</html>\n' > "$t/build-output/build/index.html"
printf 'frontend-candidate\n' > "$t/build-output/build/_app/immutable/candidate.js"
printf 'ui-blocks-candidate-js\n' > "$t/build-output/ui-blocks-static/assets/ui-blocks-abcdef123456.js"
printf 'ui-blocks-candidate-css\n' > "$t/build-output/ui-blocks-static/assets/ui-blocks-abcdef123456.css"
cat > "$t/build-output/ui-blocks-static/manifest.json" <<'MANIFEST'
{"src/static-entry.ts":{"file":"assets/ui-blocks-abcdef123456.js","isEntry":true,"css":["assets/ui-blocks-abcdef123456.css"]}}
MANIFEST
printf 'old-current\n' > "$TEST_UI_ROOT/releases/1111111111111111/assets/old.js"
printf 'old-previous\n' > "$TEST_UI_ROOT/releases/2222222222222222/assets/older.js"
ln -s releases/1111111111111111 "$TEST_UI_ROOT/current"
ln -s releases/2222222222222222 "$TEST_UI_ROOT/previous"
printf 'ui-candidate\n' > "$repo/packages/ui-blocks/src/card.ts"
printf 'frontend patch\n' > "$repo/infra/open-webui/source-patches/fixture.patch"
git -C "$repo" add .
git -C "$repo" commit -qm candidate
candidate_sha=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" fetch -q origin main

export TEST_REPO="$repo" TEST_HOST=mypc LOCK_CALLS="$t/locks" COMMANDS="$t/commands"
export TEST_OUTPUT="$t/build-output"
export TEST_REMOTE_SCRIPT="$t/remote-script" TEST_CONTAINER_ROOT="$t/containers" TEST_DOCKER_STATE="$t/docker"
export TEST_BACKUP_ROOT="$t/remote/backups" TEST_COORD_ROOT="$t/remote/coord" TEST_REGISTRY="$t/remote/release-drift-carried.tsv"
export GH_BODY_LOG="$t/gh-bodies.jsonl" GH_STATUS_LOG="$t/gh-statuses" GH_BASE_SHA="$base_sha"
export PATH="$t/bin:$PATH" ZF_CONFIG_ROOT="$t/config" ZF_REPO_DIR="$root" PREPUSH_TMP="$root/tmp"

cat > "$t/config/hotfix.json" <<JSON
{"apply_dist":{"host":"mypc","host_env":"TEST_HOST","repo_env":"TEST_REPO","repo_home_relative":"checkout","release_unit":"vecta-release-batch","backup_root":"$TEST_BACKUP_ROOT","coord_root":"$TEST_COORD_ROOT","registry":"$TEST_REGISTRY"}}
JSON

mkdir -p "$TEST_CONTAINER_ROOT/proxy-fixture/usr/share/nginx/open-webui/chat/static" "$TEST_CONTAINER_ROOT/app-fixture/app/build/_app/immutable"
printf 'live-proxy\n' > "$TEST_CONTAINER_ROOT/proxy-fixture/usr/share/nginx/open-webui/chat/static/live.js"
printf 'live-rewrite\n' > "$TEST_CONTAINER_ROOT/proxy-fixture/usr/share/nginx/open-webui/rewrite-artifact.json"
printf 'live-html\n' > "$TEST_CONTAINER_ROOT/app-fixture/app/build/index.html"
printf 'live-frontend\n' > "$TEST_CONTAINER_ROOT/app-fixture/app/build/_app/immutable/live.js"
printf 'existing\t/app/build/live.js\tinstalled_from=%s\t%s\n' "$base_sha" "$t/live-copy" > "$TEST_REGISTRY"
cp "$TEST_REGISTRY" "$t/registry-before-install"
printf 'coordination\n' > "$t/coord.md"

cat > "$t/bin/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$COMMANDS"
exit "${RELEASE_RC:-1}"
SYSTEMCTL
cat > "$t/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
if [[ $1 == repo && $2 == view ]]; then
  printf 'testowner/vecta\n'
  exit 0
fi
[[ $1 == api ]] || exit 91
endpoint=$2
case "$endpoint" in
  repos/*/deployments\?environment=production\&per_page=100)
    jq -n --arg sha "$GH_BASE_SHA" '[{id:1,sha:$sha,payload:{open_webui_image:"registry.invalid/open-webui:base",images:{"open-webui":"sha256:base"}}}]'
    ;;
  repos/*/deployments/1/statuses\?per_page=100)
    printf '[{"state":"inactive"},{"state":"success"},{"state":"in_progress"}]\n'
    ;;
  user)
    printf '{"login":"tester"}\n'
    ;;
  repos/*/deployments)
    cat >> "$GH_BODY_LOG"
    id=$(($(wc -l < "$GH_BODY_LOG") + 1))
    printf '{"id":%s}\n' "$id"
    ;;
  repos/*/deployments/*/statuses)
    printf '%s\n' "$*" >> "$GH_STATUS_LOG"
    ;;
  *)
    printf 'unexpected gh endpoint\n' >&2
    exit 92
    ;;
esac
GH
cat > "$t/bin/scp" <<'SCP'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == -q ]] && shift
source_file=$1
destination=$2
destination=${destination#*:}
mkdir -p -- "$(dirname -- "$destination")"
cp -- "$source_file" "$destination"
SCP
cat > "$t/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -euo pipefail
printf 'ssh %s\n' "$*" >> "$COMMANDS"
remote_command=${@: -1}
case "$remote_command" in
  'mkdir -p -- '*) bash -c "$remote_command" ;;
  'bash -s -- '*)
    cat > "$TEST_REMOTE_SCRIPT"
    read -r -a remote_args <<< "${remote_command#bash -s -- }"
    bash "$TEST_REMOTE_SCRIPT" "${remote_args[@]}"
    ;;
  *) exit 93 ;;
esac
SSH
cat > "$t/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
printf 'docker %s\n' "$*" >> "$COMMANDS"
case "$1" in
  buildx)
    target= tag= context=${@: -1}
    for ((i=2; i<=$#; i++)); do
      [[ ${!i} == --target ]] && { j=$((i + 1)); target=${!j}; }
      [[ ${!i} == --tag ]] && { j=$((i + 1)); tag=${!j}; }
    done
    [[ -n $target && -n $tag ]] || exit 94
    mkdir -p "$TEST_DOCKER_STATE/images/$tag/app"
    case "$target" in
      pinned-assets)
        cp -a "$TEST_OUTPUT/nginx-assets" "$TEST_DOCKER_STATE/images/$tag/app/"
        cp "$TEST_OUTPUT/rewrite-artifact.json" "$TEST_DOCKER_STATE/images/$tag/app/rewrite-artifact.json"
        ;;
      frontend) cp -a "$TEST_OUTPUT/build" "$TEST_DOCKER_STATE/images/$tag/app/" ;;
      ui-blocks) ;;
      *) exit 95 ;;
    esac
    ;;
  create)
    id="build-$RANDOM"
    printf '%s\n' "$2" > "$TEST_DOCKER_STATE/$id"
    printf '%s\n' "$id"
    ;;
  start)
    container=${@: -1}
    image=$(cat "$TEST_DOCKER_STATE/$container")
    mkdir -p "$TEST_DOCKER_STATE/images/$image/workspace/packages/ui-blocks/dist"
    cp -a "$TEST_OUTPUT/ui-blocks-static" "$TEST_DOCKER_STATE/images/$image/workspace/packages/ui-blocks/dist/static"
    ;;
  rm)
    ;;
  image)
    ;;
  cp)
    source_ref=$2 destination_ref=$3
    if [[ $source_ref == *:* ]]; then
      container=${source_ref%%:*}
      source_path=${source_ref#*:}
      if [[ -f "$TEST_DOCKER_STATE/$container" ]]; then
        image=$(cat "$TEST_DOCKER_STATE/$container")
        source_path="$TEST_DOCKER_STATE/images/$image$source_path"
      else
        source_path="$TEST_CONTAINER_ROOT/$container$source_path"
        if [[ $container == proxy-fixture && $source_path == "$TEST_CONTAINER_ROOT/proxy-fixture/usr/share/nginx/open-webui/chat/static/ui-blocks/"* ]]; then
          source_path="$TEST_UI_ROOT/${source_path#"$TEST_CONTAINER_ROOT/proxy-fixture/usr/share/nginx/open-webui/chat/static/ui-blocks/"}"
        fi
      fi
      if [[ $destination_ref == *:* ]]; then
        destination_path=${destination_ref#*:}
        destination_path="$TEST_CONTAINER_ROOT/${destination_ref%%:*}$destination_path"
        if [[ $source_path == */. ]]; then
          source_path=${source_path%/.}
          mkdir -p "$destination_path"
          cp -a "$source_path/." "$destination_path/"
        elif [[ -d $source_path ]]; then
          mkdir -p "$(dirname -- "$destination_path")"
          cp -a "$source_path" "$destination_path"
        else
          mkdir -p "$(dirname -- "$destination_path")"
          cp -a "$source_path" "$destination_path"
        fi
      else
        if [[ $source_path == */. ]]; then
          source_path=${source_path%/.}
          mkdir -p "$destination_ref"
          cp -a "$source_path/." "$destination_ref/"
        elif [[ -d $source_path ]]; then
          cp -a "$source_path" "$destination_ref"
        else
          mkdir -p "$(dirname -- "$destination_ref")"
          cp -a "$source_path" "$destination_ref"
        fi
      fi
    else
      destination_path=${destination_ref#*:}
      destination_path="$TEST_CONTAINER_ROOT/${destination_ref%%:*}$destination_path"
      if [[ -d $source_ref ]]; then
        if [[ $destination_path == */. ]]; then destination_path=${destination_path%/.}; fi
        mkdir -p "$destination_path"
        cp -a "$source_ref/." "$destination_path/"
      else
        mkdir -p "$(dirname -- "$destination_path")"
        cp -a "$source_ref" "$destination_path"
      fi
    fi
    ;;
  exec)
    container=$2
    command=$3
    case "$command" in
      mkdir) mkdir -p "$TEST_CONTAINER_ROOT/$container/${@: -1}" ;;
      mv) mv -- "$TEST_CONTAINER_ROOT/$container/$4" "$TEST_CONTAINER_ROOT/$container/$5" ;;
      rm) path=${@: -1}; rm -r -- "$TEST_CONTAINER_ROOT/$container/$path" ;;
      test)
        path=${@: -1}
        if [[ $4 == ! ]]; then [[ ! -e "$TEST_CONTAINER_ROOT/$container/$path" ]]; else [[ -e "$TEST_CONTAINER_ROOT/$container/$path" ]]; fi
        ;;
      *) exit 96 ;;
    esac
    ;;
  *) exit 97 ;;
esac
DOCKER
cat > "$t/bin/curl" <<'CURL'
#!/usr/bin/env bash
printf '200'
CURL
cat > "$t/bin/node" <<'NODE'
#!/usr/bin/env bash
set -euo pipefail
[[ ${1##*/} == publish-ui-blocks-static.mjs && $2 == publish ]] || exit 98
artifact=
root=
while (($#)); do
  case "$1" in
    --artifact) artifact=$2; shift 2 ;;
    --root) root=$2; shift 2 ;;
    *) shift ;;
  esac
done
version=$(sha256sum "$artifact/manifest.json" | cut -c1-16)
release=$root/releases/$version
mkdir -p "$release"
cp -a "$artifact/." "$release/"
jq --arg version "$version" '. + {version:$version}' "$artifact/manifest.json" > "$release/manifest.json.next"
mv -- "$release/manifest.json.next" "$release/manifest.json"
if [[ -L $root/current ]]; then
  current_target=$(readlink -- "$root/current")
  ln -s -- "$current_target" "$root/.previous.$BASHPID"
  mv -Tf -- "$root/.previous.$BASHPID" "$root/previous"
fi
ln -s -- "releases/$version" "$root/.current.$BASHPID"
mv -Tf -- "$root/.current.$BASHPID" "$root/current"
NODE
chmod +x "$t/bin/"*

script="$p/hf-apply-webui-static.sh"
if ! env -u NPM_CONFIG_REGISTRY -u npm_config_registry -u NPM_REGISTRY -u ALPINE_MIRROR -u DOCKER_BASE_IMAGE_SOURCE_REGISTRY EXECUTE_REMOTE=1 "$script" "$candidate_sha" install-one "$t/coord.md" > "$t/install.log" 2>&1; then
  cat "$t/install.log" >&2
  exit 1
fi
[[ -d "$TEST_BACKUP_ROOT" ]]
[[ $(cat "$TEST_CONTAINER_ROOT/proxy-fixture/usr/share/nginx/open-webui/chat/static/candidate.js") == proxy-candidate ]]
[[ $(cat "$TEST_CONTAINER_ROOT/proxy-fixture/usr/share/nginx/open-webui/rewrite-artifact.json") == rewrite-candidate ]]
[[ $(cat "$TEST_CONTAINER_ROOT/app-fixture/app/build/index.html") == '<html>candidate</html>' ]]
[[ $(cat "$TEST_CONTAINER_ROOT/app-fixture/app/build/_app/immutable/candidate.js") == frontend-candidate ]]
static_version=$(sha256sum "$TEST_OUTPUT/ui-blocks-static/manifest.json" | cut -c1-16)
[[ $(readlink -- "$TEST_UI_ROOT/current") == "releases/$static_version" ]]
[[ $(readlink -- "$TEST_UI_ROOT/previous") == releases/1111111111111111 ]]
[[ $(cat "$TEST_UI_ROOT/current/assets/ui-blocks-abcdef123456.js") == ui-blocks-candidate-js ]]
grep -Fq -- $'proxy-fixture\t/usr/share/nginx/open-webui/chat/static/candidate.js\tinstalled_from=' "$TEST_REGISTRY"
grep -Fq -- $'app-fixture\t/app/build/index.html\tinstalled_from=' "$TEST_REGISTRY"
grep -Fq -- $'proxy-fixture\t/usr/share/nginx/open-webui/chat/static/ui-blocks/current/manifest.json\tinstalled_from=' "$TEST_REGISTRY"
grep -Fq -- 'verified_files=' "$t/install.log"
jq -se --arg sha "$candidate_sha" 'any(.[]; .ref == $sha and .payload.actor == "tester" and (.payload | keys == ["actor"]))' "$GH_BODY_LOG" >/dev/null
grep -Fq -- 'NPM_REGISTRY=https://registry.example.invalid/npm/' "$COMMANDS"
grep -Fq -- 'ALPINE_MIRROR=https://mirror.example.invalid/alpine' "$COMMANDS"
grep -Fq -- 'registry.invalid/open-webui:base' "$COMMANDS"
grep -Fq -- 'linux/amd64' "$COMMANDS"

if ! "$script" --restore install-one > "$t/restore.log" 2>&1; then
  cat "$t/restore.log" >&2
  exit 1
fi
[[ $(cat "$TEST_CONTAINER_ROOT/proxy-fixture/usr/share/nginx/open-webui/chat/static/live.js") == live-proxy ]]
[[ ! -e "$TEST_CONTAINER_ROOT/proxy-fixture/usr/share/nginx/open-webui/chat/static/candidate.js" ]]
[[ $(cat "$TEST_CONTAINER_ROOT/app-fixture/app/build/index.html") == live-html ]]
[[ ! -e "$TEST_CONTAINER_ROOT/app-fixture/app/build/_app/immutable/candidate.js" ]]
[[ $(readlink -- "$TEST_UI_ROOT/current") == releases/1111111111111111 ]]
[[ $(readlink -- "$TEST_UI_ROOT/previous") == releases/2222222222222222 ]]
cmp "$t/registry-before-install" "$TEST_REGISTRY"
grep -Fq -- 'restored_sha=' "$t/restore.log"

: > "$COMMANDS"
RELEASE_RC=0 "$script" "$candidate_sha" active-test "$t/coord.md" > "$t/active.log" 2>&1 && exit 1
grep -Fq -- 'release is active' "$t/active.log"
! grep -Fq -- 'docker buildx build' "$COMMANDS"

git -C "$repo" checkout -q --detach "$base_sha"
mkdir -p "$repo/infra/open-webui/patches"
printf 'backend patch\n' > "$repo/infra/open-webui/patches/backend.patch"
git -C "$repo" add .
git -C "$repo" commit -qm backend-patch
backend_sha=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" branch -f main "$backend_sha"
git -C "$repo" fetch -q origin main
"$script" "$backend_sha" backend-test "$t/coord.md" > "$t/backend.log" 2>&1 && exit 1
grep -Fq -- '需镜像发版' "$t/backend.log"
! grep -Fq -- 'docker buildx build' "$COMMANDS"

git -C "$repo" checkout -q --detach "$base_sha"
printf 'lock change\n' > "$repo/pnpm-lock.yaml"
git -C "$repo" add .
git -C "$repo" commit -qm lockfile
lock_sha=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" branch -f main "$lock_sha"
git -C "$repo" fetch -q origin main
"$script" "$lock_sha" lock-test "$t/coord.md" > "$t/lock.log" 2>&1 && exit 1
grep -Fq -- '需镜像发版' "$t/lock.log"
! grep -Fq -- 'docker buildx build' "$COMMANDS"

echo 'hf-apply-webui-static.test.sh: ok'
