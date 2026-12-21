#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../test-env.sh"
p=$(cd "$(dirname "$0")" && pwd); t=$(mktemp -d -p "$p/../../.git")
mkdir -p "$t/engine/hotfix" "$t/bin" "$t/config" "$t/pack/hotfix" "$t/repo" "$t/work" "$t/caller"
cp "$p/hf-apply-dist.sh" "$p/hf-coverage.sh" "$p/register-release-drift-carried.sh" "$t/engine/hotfix/"; cp "$p/../config.sh" "$t/engine/"; cp -a "$p/../lib.d" "$t/engine/"
printf '#!/usr/bin/env bash\nprintf "accept:%%s\\n" "$HF_SHA" >> "$CALLS"\n' > "$t/engine/hotfix/hf-accept.sh"
for c in git gh systemctl scp ssh tar build install restart date; do
  cat > "$t/bin/$c" <<'STUB'
#!/usr/bin/env bash
case "${0##*/}" in
  systemctl) exit "${RELEASE_RC:-1}" ;;
  git)
    case "$*" in
      *'merge-base --is-ancestor'*) [[ ${FORCE_NON_ANCESTOR:-0} != 1 ]] ;;
      *'rev-parse --verify'*) printf '%040d\n' 1 ;;
      *'worktree add'*) mkdir -p "${@: -2:1}/pkg" ;;
    esac ;;
  gh)
    if [[ ${1:-} == repo && ${2:-} == view ]]; then
      repo_root=$(cd "$TEST_REPO" && pwd -P)
      [[ $(pwd -P) == "$repo_root" ]] || exit 92
      printf 'repo-view:%s\n' "$repo_root" >> "$GH_LOG"
      printf 'ZenoWangzy/vecta\n'
    elif [[ ${1:-} == pr && ${2:-} == list ]]; then
      repo=
      while (($#)); do
        case $1 in
          -R|--repo) repo=${2:-}; shift 2 ;;
          *) shift ;;
        esac
      done
      [[ $repo == ZenoWangzy/vecta ]] || exit 93
      printf 'pr-list:%s\n' "$repo" >> "$GH_LOG"
      printf '42\n'
    else
      exit 1
    fi ;;
  ssh)
    printf 'ssh:' >> "$CALLS"; printf ' <%s>' "$@" >> "$CALLS"; printf '\n' >> "$CALLS"; cat > "$REMOTE"
    if [[ ${EXECUTE_REMOTE:-0} == 1 ]]; then
      remote_command="${@: -1}"
      [[ "$remote_command" == 'bash -s -- '* ]] || exit 98
      read -r -a remote_args <<< "${remote_command#bash -s -- }"
      bash "$REMOTE" "${remote_args[@]}"
    fi ;;
  scp)
    printf 'scp:' >> "$CALLS"; printf ' <%s>' "$@" >> "$CALLS"; printf '\n' >> "$CALLS"
    source_file=$1
    [[ "$source_file" != -q ]] || source_file=$2
    if [[ ${EXECUTE_REMOTE:-0} == 1 && "$source_file" == *register-release-drift-carried.sh ]]; then
      destination="${@: -1}"
      destination=${destination#*:}
      mkdir -p -- "$(dirname -- "$destination")"
      cp -- "$source_file" "$destination"
    fi ;;
  date)
    case "$*" in
      '-u +%Y%m%dT%H%MZ') printf '20261208T0000Z\n' ;;
      '-u +%Y%m%d') printf '20261208\n' ;;
      *) exit 97 ;;
    esac ;;
  *) printf '%s:' "${0##*/}" >> "$CALLS"; printf ' <%s>' "$@" >> "$CALLS"; printf '\n' >> "$CALLS" ;;
esac
STUB
done
cat > "$t/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == cp && $# == 3 ]] || exit 97
source=$2 destination=$3
if [[ "$source" == "$TEST_REMOTE_STAGE/dist/." ]]; then
  container=${destination%%:*}
  container_path=${destination#*:}
  container_path=${container_path%/}
  mkdir -p -- "$TEST_CONTAINER_ROOT/$container$container_path"
  cp -a -- "$TEST_REMOTE_STAGE/dist/." "$TEST_CONTAINER_ROOT/$container$container_path/"
else
  container=${source%%:*}
  source_path=${source#*:}
  source_on_host="$TEST_CONTAINER_ROOT/$container$source_path"
  if [[ -d "$source_on_host" ]]; then
    mkdir -p -- "$destination"
    cp -a -- "$source_on_host/." "$destination/"
  else
    mkdir -p -- "$(dirname -- "$destination")"
    cp -a -- "$source_on_host" "$destination"
  fi
fi
DOCKER
chmod +x "$t/bin/"* "$t/engine/hotfix/"*.sh
export PATH="$t/bin:$PATH" ZF_CONFIG_ROOT=$t/config ZF_PACK_DIR=$t/pack ZF_REPO_DIR=$t/repo PREPUSH_TMP=$t/work CALLS=$t/calls GH_LOG=$t/gh-log REMOTE=$t/remote TEST_REPO=$t/repo TEST_REMOTE_STAGE="$t/backups/tag-20261208T0000Z/stage" TEST_CONTAINER_ROOT="$t/containers"
printf c > "$t/coord"
cat > "$t/config/hotfix.json" <<'JSON'
{"apply_dist":{"host":"override","host_env":"TEST_HOST","repo_env":"TEST_REPO","repo_home_relative":"checkout","release_unit":"release.service","backup_root":"/backups","coord_root":"/coord","registry":"/registry","package_dir":"pkg","container_path":"/app/dist","containers":["first","second"],"install":["install","one argument"],"build":["build"],"restart":["restart","container"]}}
JSON
sed 's/override/packhost/' "$t/config/hotfix.json" > "$t/pack/hotfix.json"
! "$t/engine/hotfix/hf-apply-dist.sh" invalid tag "$t/coord" >/dev/null 2>&1
RELEASE_RC=0 "$t/engine/hotfix/hf-apply-dist.sh" abcdef1 tag "$t/coord" >/dev/null 2>&1 && exit 1
[[ ! -s $CALLS ]]
"$t/engine/hotfix/hf-apply-dist.sh" abcdef1 tag "$t/coord"
grep -Fq 'install: <one argument>' "$CALLS"
grep -Fq '<override:/backups/tag-dist.tgz>' "$CALLS"
grep -Fq 'restart: <container> <first>' "$CALLS"
grep -Fq 'restart: <container> <second>' "$CALLS"
grep -Fq 'accept:abcdef1' "$CALLS"
grep -Fq 'docker cp "$S/dist/." "$c:$target/"' "$REMOTE"
: > "$CALLS"
: > "$GH_LOG"
status=0
(cd "$t/caller" && FORCE_NON_ANCESTOR=1 "$t/engine/hotfix/hf-apply-dist.sh" abcdef1 tag "$t/coord") > "$t/out" 2>&1 || status=$?
[[ $status == 0 ]] || { echo "external cwd open-PR lookup returned $status" >&2; cat "$t/out" >&2; exit 1; }
repo_root=$(cd "$TEST_REPO" && pwd -P)
grep -Fxq "repo-view:$repo_root" "$GH_LOG" || { echo 'repo lookup did not enter the target checkout' >&2; exit 1; }
grep -Fxq 'pr-list:ZenoWangzy/vecta' "$GH_LOG" || { echo 'open-PR lookup omitted the target repository argument' >&2; exit 1; }
: > "$CALLS"
mkdir -p "$TEST_REMOTE_STAGE/dist" "$TEST_CONTAINER_ROOT/first/app/dist"
printf 'unchanged\n' > "$TEST_REMOTE_STAGE/dist/unchanged.js"
cp "$TEST_REMOTE_STAGE/dist/unchanged.js" "$TEST_CONTAINER_ROOT/first/app/dist/unchanged.js"
cat > "$t/config/hotfix.json" <<JSON
{"apply_dist":{"host":"override","host_env":"TEST_HOST","repo_env":"TEST_REPO","repo_home_relative":"checkout","release_unit":"release.service","backup_root":"$t/backups","coord_root":"/coord","registry":"$t/registry","package_dir":"pkg","container_path":"/app/dist","containers":["first"],"install":["install","one argument"],"build":["build"],"restart":["restart","container"]}}
JSON
: > "$t/registry"
EXECUTE_REMOTE=1 "$t/engine/hotfix/hf-apply-dist.sh" abcdef1 tag "$t/coord"
last_registry_row=$(tail -n 1 "$t/registry")
[[ "$last_registry_row" == *$'\t/app/dist/unchanged.js\t'* ]] || { printf 'last registry row omitted unchanged dist file: %s\n' "$last_registry_row" >&2; exit 1; }
[[ $(wc -l < "$t/registry") -eq 1 ]]
mv "$t/config/hotfix.json" "$t/config/saved"
"$t/engine/hotfix/hf-apply-dist.sh" abcdef1 tag "$t/coord"
grep -Fq '<packhost:/backups/tag-dist.tgz>' "$CALLS"
mv "$t/pack/hotfix.json" "$t/pack/saved"
! "$t/engine/hotfix/hf-apply-dist.sh" abcdef1 tag "$t/coord" >/dev/null 2>&1
printf '#!/usr/bin/env bash\nprintf legacy > "$CALLS"\n' > "$t/pack/hotfix/hf-apply-dist.sh"
"$t/engine/hotfix/hf-apply-dist.sh" abcdef1 tag "$t/coord"
[[ $(cat "$CALLS") == legacy ]]
