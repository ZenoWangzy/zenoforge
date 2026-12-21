#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$0")/../test-env.sh"

p=$(cd -- "$(dirname -- "$0")" && pwd -P)
t=$test_env_root/hf-runtime-dist-test
trap 'rm -rf -- "$test_env_root"' EXIT
mkdir -p "$t" "$t/engine/hotfix" "$t/engine/lib.d" "$t/engine/repo" "$t/config" "$t/bin" "$t/remote-bin" "$t/remote/tmp" "$t/product/scripts/ops" "$t/product/packages/employee-runtime" "$t/remote" "$t/containers/openclaw-fleet-gateway/app/packages/fleet-gateway/dist" "$t/agent"
cp "$p/hf-apply-runtime-dist.sh" "$p/hf-coverage.sh" "$p/register-release-drift-carried.sh" "$t/engine/hotfix/"
cp "$p/../config.sh" "$t/engine/"
cp -a "$p/../lib.d/." "$t/engine/lib.d/"
REAL_GIT=$(command -v git)
export REAL_GIT
export PATH="$t/bin:$PATH"
export AGENT_HOME="$t/agent" ZF_CONFIG_ROOT="$t/config" ZF_REPO_DIR="$t/engine/repo" VECTA_REPO_DIR="$t/product"
export TEST_SHA=0123456789012345678901234567890123456789 BASE_SHA=0123456789012345678901234567890123456789
export TEST_BUILD_CONTAINER=build-container TEST_CONTAINER_ROOT="$t/containers"
export CALLS="$t/calls" REMOTE="$t/remote-script" REMOTE_BIN="$t/remote-bin" REMOTE_TMP="$t/remote/tmp" GH_LOG="$t/gh-log" PR_QUERY_LOG="$t/pr-query-log" RESTART_BUSY_FLAG="$t/restart-busy" OLD_RESTART="$t/remote/old-restart-when-idle.sh" LEGACY_RESTART_PATH=/remote/installed/restart-when-idle.sh
export RELEASE_RC=1 FAKE_DIFF_PATHS='' HF_RUNTIME_IDLE_WAIT_SECONDS=10 HF_RUNTIME_IDLE_POLL_SECONDS=0 RESTART_BUSY_ONCE=0
: > "$CALLS"

cat > "$t/config/hotfix.json" << JSON
{"apply_dist":{"host":"fixture","host_env":"TEST_HOST","repo_env":"VECTA_REPO_DIR","release_unit":"release.service","backup_root":"$t/remote/backups","registry":"$t/remote/registry","repo_home_relative":"checkout"}}
JSON
cat > "$t/product/scripts/ops/restart-when-idle.sh" << 'RESTART'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} != --local ]]; then
  printf -v call '%q ' "$LEGACY_RESTART_PATH" --local "$@"
  exec ssh -o ConnectTimeout=8 "$ZF_PROD_SSH" "$call"
fi
shift
[[ ${1:-} == container && $# -ge 2 ]] || exit 2
container=$2
shift 2
[[ ${1:-} == --reason && $# == 2 ]] || exit 2
printf 'restart:container %s --reason %s\n' "$container" "$2" >> "$CALLS"
[[ ${RESTART_FAIL:-0} != 1 ]] || exit 4
if [[ $RESTART_BUSY_ONCE == 1 && ! -e "$RESTART_BUSY_FLAG" ]]; then
  : > "$RESTART_BUSY_FLAG"
  exit 3
fi
RESTART
chmod +x "$t/product/scripts/ops/restart-when-idle.sh"
printf 'resolver from source\n' > "$t/product/scripts/ops/employee-runtime-target.sh"
printf 'busy probe from source\n' > "$t/product/scripts/ops/hermes-busy-turns.py"
cat > "$OLD_RESTART" << 'OLD_RESTART'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} == --local ]]; then shift; fi
if [[ $# != 2 || ${1:-} != container ]]; then
  printf 'unknown option: %s\n' "${3:-${1:-missing}}" >&2
  exit 2
fi
printf 'old-restart:container %s\n' "$2" >> "$CALLS"
OLD_RESTART
chmod +x "$OLD_RESTART"
cat > "$t/product/scripts/ops/employee-runtime-target.sh" << 'TARGETS'
#!/usr/bin/env bash
printf 'employee-1|openclaw-employee-one|/data/openclaw/hermes\n'
TARGETS
chmod +x "$t/product/scripts/ops/employee-runtime-target.sh"
printf 'RUN python3 -m venv /opt/fixture-python-runner\n' > "$t/product/packages/employee-runtime/Dockerfile"
printf 'old gateway dist\n' > "$t/containers/openclaw-fleet-gateway/app/packages/fleet-gateway/dist/server.js"
for path in app/packages/shared/dist app/packages/auth-tokens/dist app/packages/agent-runtime/dist app/packages/doc-tools/dist app/packages/workflow-engine/dist app/packages/fruit-industry-pack/dist app/packages/sports-rights-industry-pack/dist app/packages/fleet-gateway/assets; do
  mkdir -p "$t/containers/openclaw-fleet-gateway/$path"
  printf 'old release artifact\n' > "$t/containers/openclaw-fleet-gateway/$path/old.js"
done
printf 'openclaw-fleet-gateway\t/app/packages/fleet-gateway/dist/removed.js\tinstalled_from=%s\t%s\n' \
  "$BASE_SHA" "$t/remote/stale-copy" > "$t/remote/registry"
cp "$t/remote/registry" "$t/remote/registry.before-build-only"
for path in app/employee-runtime app/scripts/office opt/fixture-python-runner opt/hermes; do
  mkdir -p "$t/containers/openclaw-employee-one/$path"
  printf 'old employee artifact\n' > "$t/containers/openclaw-employee-one/$path/server.js"
done

cat > "$t/bin/systemctl" << 'STUB'
#!/usr/bin/env bash
exit "$RELEASE_RC"
STUB
cat > "$t/bin/git" << 'STUB'
#!/usr/bin/env bash
if [[ ${SOURCE_LOOKUP_MODE:-} == real ]]; then exec "$REAL_GIT" "$@"; fi
case "$*" in
  *'rev-parse --show-toplevel'*) printf '%s\n' "$VECTA_REPO_DIR" ;;
  *'rev-parse --verify '*^1*) printf '%s\n' "$TEST_SHA" ;;
  *'rev-parse --verify'*) printf '%s\n' "$TEST_SHA" ;;
  *'show '*) cat "$VECTA_REPO_DIR/packages/employee-runtime/Dockerfile" ;;
  *'archive --format=tar '*)
    printf 'git-archive:%s\n' "$*" >> "$CALLS"
    tar -C "$VECTA_REPO_DIR" -cf - \
      scripts/ops/restart-when-idle.sh scripts/ops/employee-runtime-target.sh scripts/ops/hermes-busy-turns.py ;;
  *'worktree add'*)
    previous=
    current=
    for arg in "$@"; do previous=$current; current=$arg; done
    mkdir -p "$previous"
    printf 'local worktree pointer\n' > "$previous/.git" ;;
  *'worktree remove'*) exit 0 ;;
  *'merge-base --is-ancestor'*) exit 0 ;;
  *'diff --no-renames --name-only'*)
    while IFS= read -r path; do
      [[ -n $path ]] && printf '%s\0' "$path"
    done <<< "$FAKE_DIFF_PATHS" ;;
  *'fetch -q origin main'*) exit 0 ;;
  *) exit 0 ;;
esac
STUB
cat > "$t/bin/gh" << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ $1 == repo && $2 == view ]]; then
  printf 'ZenoWangzy/vecta\n'
  exit 0
fi
if [[ $1 == pr && $2 == list ]]; then
  printf '%s\n' "$*" >> "$PR_QUERY_LOG"
  printf '%s\n' "${HOTFIX_PR_JSON:-[]}"
  exit 0
fi
[[ $1 == api ]] || exit 1
case "$2" in
  repos/ZenoWangzy/vecta/deployments\?environment=production\&per_page=100)
    jq -n --arg sha "$BASE_SHA" '[{id:1,sha:$sha,payload:{sha:$sha}}]' ;;
  repos/ZenoWangzy/vecta/deployments/1/statuses?per_page=100)
    printf '[{"state":"success","created_at":"2026-12-20T00:00:00Z"}]\n' ;;
  repos/ZenoWangzy/vecta/deployments)
    cat >> "$GH_LOG"
    printf '{"id":2}\n' ;;
  repos/ZenoWangzy/vecta/deployments/2/statuses*)
    printf 'status %s\n' "$*" >> "$GH_LOG" ;;
  *) exit 1 ;;
esac
STUB
cat > "$t/bin/scp" << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'scp:%s\n' "$*" >> "$CALLS"
[[ $1 != -q ]] || shift
source_file=$1
destination=
for arg in "$@"; do destination=$arg; done
destination=$(sed 's/^[^:]*://' <<< "$destination")
mkdir -p -- "$(dirname -- "$destination")"
cp -- "$source_file" "$destination"
STUB
cat > "$t/bin/ssh" << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
no_stdin=0
while (($#)); do
  case $1 in
    -n) no_stdin=1; shift ;;
    -o) shift 2 ;;
    *) break ;;
  esac
done
[[ $# == 2 && $1 == fixture ]] || exit 97
shift
remote_command=$1
if ((no_stdin)); then
  exec </dev/null
  prefix=ssh-n
else
  prefix=ssh
fi
printf '%s:%s\n' "$prefix" "$remote_command" >> "$CALLS"
remote_prefix=/tmp/hf-runtime-dist.fixture
local_prefix=$REMOTE_TMP/hf-runtime-dist.fixture
if [[ $remote_command == "$LEGACY_RESTART_PATH"* ]]; then
  printf 'ssh-old:%s\n' "$remote_command" >> "$CALLS"
  remote_args=${remote_command#"$LEGACY_RESTART_PATH "}
  read -r -a args <<< "$remote_args"
  bash "$OLD_RESTART" "${args[@]}"
  exit $?
fi
if [[ $remote_command == *hf-runtime-dist-restart.* ]]; then
  REMOTE_DOCKER=1 PATH="$REMOTE_BIN:$PATH" bash -c "$remote_command"
  exit $?
fi
case "$remote_command" in
  'mktemp -d /tmp/hf-runtime-dist.XXXXXXXXXX')
    mkdir -p -- "$local_prefix"
    printf '%s\n' "$remote_prefix" ;;
  'bash -s -- '*)
    remote_command=${remote_command//"$remote_prefix"/"$local_prefix"}
    cat > "$REMOTE"
    REMOTE_DOCKER=1 PATH="$REMOTE_BIN:$PATH" bash -c "$remote_command" < "$REMOTE" ;;
  'tar -xzf - -C '*)
    remote_command=${remote_command//"$remote_prefix"/"$local_prefix"}
    REMOTE_DOCKER=1 PATH="$REMOTE_BIN:$PATH" bash -c "$remote_command" ;;
  'cat -- '*)
    remote_command=${remote_command//"$remote_prefix"/"$local_prefix"}
    REMOTE_DOCKER=1 PATH="$REMOTE_BIN:$PATH" bash -c "$remote_command" ;;
  'rm -rf -- '*)
    remote_command=${remote_command//"$remote_prefix"/"$local_prefix"}
    REMOTE_DOCKER=1 PATH="$REMOTE_BIN:$PATH" bash -c "$remote_command" ;;
  *) exit 98 ;;
esac
STUB
cat > "$t/bin/docker" << 'STUB'
#!/usr/bin/env bash
printf 'local-docker:%s\n' "$*" >> "$CALLS"
exit 127
STUB
cat > "$t/remote-bin/docker" << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${REMOTE_DOCKER:-0} == 1 ]]; then prefix=remote-docker; else prefix=local-docker; fi
case "$1" in
  build) printf '%s-build:%s\n' "$prefix" "$*" >> "$CALLS" ;;
  create) printf '%s\n' "$TEST_BUILD_CONTAINER" ;;
  rm|image) printf '%s:%s\n' "$prefix" "$*" >> "$CALLS" ;;
  cp)
    printf '%s:%s\n' "$prefix" "$*" >> "$CALLS"
    [[ $# == 3 ]] || exit 97
    source=$2
    destination=$3
    if [[ "$source" == "$TEST_BUILD_CONTAINER":* ]]; then
      mkdir -p -- "$destination"
      printf 'built runtime artifact\n' > "$destination/server.js"
    elif [[ "$source" == */. ]]; then
      container=$(cut -d: -f1 <<< "$destination")
      target=$(sed 's/^[^:]*://' <<< "$destination")
      target=$(sed 's:/$::' <<< "$target")
      source_path=$(sed 's/^[^:]*://' <<< "$source")
      source_path=$(sed 's:/\.$::' <<< "$source_path")
      mkdir -p -- "$TEST_CONTAINER_ROOT/$container$target"
      cp -a -- "$source_path/." "$TEST_CONTAINER_ROOT/$container$target/"
    else
      container=$(cut -d: -f1 <<< "$source")
      source_path=$(sed 's/^[^:]*://' <<< "$source")
      source_on_host="$TEST_CONTAINER_ROOT/$container$source_path"
      if [[ -d "$source_on_host" ]]; then
        mkdir -p -- "$destination"
        cp -a -- "$source_on_host/." "$destination/"
      else
        mkdir -p -- "$(dirname -- "$destination")"
        cp -a -- "$source_on_host" "$destination"
      fi
    fi ;;
  exec)
    printf '%s:%s\n' "$prefix" "$*" >> "$CALLS"
    [[ $2 == --user && $3 == 0 ]] || {
      echo 'container release files require a root exec user' >&2
      exit 94
    }
    container=$4
    shift 4
    target=
    for arg in "$@"; do target=$arg; done
    case "$1" in
      rm) rm -rf -- "$TEST_CONTAINER_ROOT/$container$target" ;;
      mkdir) mkdir -p -- "$TEST_CONTAINER_ROOT/$container$target" ;;
      *) exit 96 ;;
    esac ;;
  *) exit 95 ;;
esac
STUB
cat > "$t/remote-bin/mktemp" << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} == -d && ${2:-} == /tmp/hf-runtime-dist-restart.XXXXXXXXXX ]]; then
  path=$REMOTE_TMP/restart-$BASHPID
  mkdir -p -- "$path"
  printf '%s\n' "$path"
else
  exec /usr/bin/mktemp "$@"
fi
STUB
chmod +x "$t/bin/"* "$t/remote-bin/"* "$t/engine/hotfix/"*.sh

run() { bash "$t/engine/hotfix/hf-apply-runtime-dist.sh" "$@"; }
build_only_output=$(run fleet-gateway "$TEST_SHA" gateway-build-only --build-only)
[[ $(grep -Fc 'artifact_ready=' <<< "$build_only_output") == 9 ]] || {
  echo 'build-only did not retrieve all nine fleet gateway artifacts' >&2
  printf '%s\n' "$build_only_output" >&2
  exit 1
}
for path in \
  app/packages/shared/dist \
  app/packages/auth-tokens/dist \
  app/packages/agent-runtime/dist \
  app/packages/doc-tools/dist \
  app/packages/workflow-engine/dist \
  app/packages/fruit-industry-pack/dist \
  app/packages/sports-rights-industry-pack/dist \
  app/packages/fleet-gateway/dist \
  app/packages/fleet-gateway/assets; do
  grep -Fxq "artifact_ready=$path" <<< "$build_only_output" || {
    echo "build-only did not retrieve the mapped artifact: $path" >&2
    printf '%s\n' "$build_only_output" >&2
    exit 1
  }
done
grep -Fq 'remote-docker-build:' "$CALLS" || {
  echo 'build-only did not run Docker on the configured SSH host' >&2
  cat "$CALLS" >&2
  exit 1
}
grep -Fq "ssh-n:cat -- '/tmp/hf-runtime-dist.fixture/artifact.tar.gz'" "$CALLS" || {
  echo 'build-only did not retrieve the artifacts through an ssh -n tar stream' >&2
  cat "$CALLS" >&2
  exit 1
}
grep -Fq "ssh-n:rm -rf -- '/tmp/hf-runtime-dist.fixture'" "$CALLS" || {
  echo 'build-only did not clean its remote build context' >&2
  cat "$CALLS" >&2
  exit 1
}
[[ -z $(find "$REMOTE_TMP" -mindepth 1 -maxdepth 1 -print -quit) ]] || {
  echo 'build-only left its remote build context behind' >&2
  find "$REMOTE_TMP" -mindepth 1 -maxdepth 1 -print >&2
  exit 1
}
if [[ -e "$t/remote/backups/gateway-build-only" ]] || ! cmp -s "$t/remote/registry.before-build-only" "$t/remote/registry"; then
  echo 'build-only changed remote backup or registry state' >&2
  exit 1
fi
[[ ! -s "$GH_LOG" ]] || {
  echo 'build-only created a deployment record' >&2
  cat "$GH_LOG" >&2
  exit 1
}
if grep -Fq 'scp:' "$CALLS" || grep -Fq 'restart:' "$CALLS" || grep -Fq 'remote-docker:exec' "$CALLS"; then
  echo 'build-only reached install, backup transfer, or restart work' >&2
  cat "$CALLS" >&2
  exit 1
fi
! grep -Fq 'local-docker:' "$CALLS" || {
  echo 'runtime artifacts were built by the local Docker CLI' >&2
  cat "$CALLS" >&2
  exit 1
}
: > "$CALLS"
install_status=0
install_output=$(RESTART_BUSY_ONCE=1 run fleet-gateway "$TEST_SHA" gateway-test 2>&1) || install_status=$?
[[ $install_status == 0 ]] || {
  echo "install returned $install_status" >&2
  printf '%s\n' "$install_output" >&2
  cat "$CALLS" >&2
  exit 1
}
[[ -s "$ZF_REPO_DIR/tmp/hf-apply-runtime-dist-gateway-test.md" ]] || {
  echo 'install did not record candidate coverage' >&2
  exit 1
}
grep -Fq 'OK' "$ZF_REPO_DIR/tmp/hf-apply-runtime-dist-gateway-test.md" || {
  echo 'install did not record its coverage result' >&2
  exit 1
}
[[ -d "$HOME/.zenoforge/scratch" ]] || {
  echo 'install did not use the external runtime scratch directory' >&2
  exit 1
}
[[ -z $(find "$HOME/.zenoforge/scratch" -mindepth 1 -maxdepth 1 -name 'hf-runtime-dist.*' -print -quit) ]] || {
  echo 'install left a runtime work directory after EXIT cleanup' >&2
  exit 1
}
grep -Fq 'restart:container openclaw-fleet-gateway --reason hf-apply-runtime-dist-fleet-gateway-gateway-test' "$CALLS" || {
  echo 'install did not use the idle restart helper' >&2
  grep '^restart:' "$CALLS" >&2
  exit 1
}
[[ $(grep -Fc 'restart:container openclaw-fleet-gateway --reason hf-apply-runtime-dist-fleet-gateway-gateway-test' "$CALLS") == 2 ]] || {
  echo 'install did not retry the idle restart after the busy result' >&2
  grep '^restart:' "$CALLS" >&2
  exit 1
}
grep -Fq "git-archive:-C $VECTA_REPO_DIR archive --format=tar $TEST_SHA -- scripts/ops/restart-when-idle.sh" "$CALLS" || {
  echo 'install did not stream the restart helper from the requested source SHA' >&2
  grep 'git-archive:' "$CALLS" >&2
  exit 1
}
! grep -Fq 'ssh-old:' "$CALLS" || {
  echo 'install used the stale remote restart helper' >&2
  grep 'ssh-old:' "$CALLS" >&2
  exit 1
}
grep -Fq 'state=success' "$GH_LOG" || {
  echo 'successful install did not set the deployment status to success' >&2
  cat "$GH_LOG" >&2
  exit 1
}
grep -Fq 'container=openclaw-fleet-gateway cmp=passed files=' <<< "$install_output" || {
  echo 'install did not compare the installed files against the build artifacts' >&2
  printf '%s\n' "$install_output" >&2
  exit 1
}
[[ -f "$t/remote/backups/gateway-test/files/openclaw-fleet-gateway/app/packages/fleet-gateway/dist/server.js" ]] || {
  echo 'install did not preserve the gateway dist backup' >&2
  exit 1
}
[[ $(cat "$t/containers/openclaw-fleet-gateway/app/packages/fleet-gateway/dist/server.js") == 'built runtime artifact' ]] || {
  echo 'install did not replace the gateway dist' >&2
  exit 1
}
! grep -Fq '/app/packages/fleet-gateway/dist/removed.js' "$t/remote/registry" || {
  echo 'install retained stale carried files under the replaced dist path' >&2
  cat "$t/remote/registry" >&2
  exit 1
}

: > "$GH_LOG"
: > "$CALLS"
restart_failure_status=0
RESTART_FAIL=1 run fleet-gateway "$TEST_SHA" gateway-restart-failed > "$t/out" 2>&1 || restart_failure_status=$?
[[ $restart_failure_status == 4 ]] || {
  echo "restart failure returned $restart_failure_status" >&2
  cat "$t/out" >&2
  exit 1
}
grep -Fq 'state=failure' "$GH_LOG" || {
  echo 'restart failure did not set the deployment status to failure' >&2
  cat "$GH_LOG" >&2
  exit 1
}
printf -v manual_script '%q' "$VECTA_REPO_DIR/scripts/ops/restart-when-idle.sh"
grep -Fq "manual recovery: TEST_HOST=fixture bash $manual_script container openclaw-fleet-gateway" "$t/out" || {
  echo 'restart failure did not print the manual recovery command' >&2
  cat "$t/out" >&2
  exit 1
}
! grep -Fq 'state=success' "$GH_LOG" || {
  echo 'restart failure also set the deployment status to success' >&2
  cat "$GH_LOG" >&2
  exit 1
}

run --restore gateway-test
[[ $(cat "$t/containers/openclaw-fleet-gateway/app/packages/fleet-gateway/dist/server.js") == 'old gateway dist' ]] || {
  echo 'restore did not restore the gateway dist' >&2
  exit 1
}
grep -Fq $'openclaw-fleet-gateway\t/app/packages/fleet-gateway/dist/removed.js\tinstalled_from=' "$t/remote/registry" || {
  echo 'restore did not restore the drift registry' >&2
  cat "$t/remote/registry" >&2
  exit 1
}
grep -Fq 'restart:container openclaw-fleet-gateway --reason hf-apply-runtime-dist-restore-gateway-test' "$CALLS" || {
  echo 'restore did not use the idle restart helper' >&2
  grep '^restart:' "$CALLS" >&2
  exit 1
}
employee_output=$(run employee-runtime "$TEST_SHA" employee-test)
grep -Fq 'restart:container openclaw-employee-one --reason hf-apply-runtime-dist-employee-runtime-employee-test' "$CALLS" || {
  echo 'employee install did not use the idle restart helper' >&2
  grep '^restart:' "$CALLS" >&2
  exit 1
}
grep -Fq 'container=openclaw-employee-one cmp=passed files=' <<< "$employee_output" || {
  echo 'employee install did not compare installed files against build artifacts' >&2
  printf '%s\n' "$employee_output" >&2
  exit 1
}
run --restore employee-test
[[ $(cat "$t/containers/openclaw-employee-one/app/employee-runtime/server.js") == 'old employee artifact' ]] || {
  echo 'employee restore did not restore runtime files' >&2
  exit 1
}
: > "$CALLS"
status=0
denied_coord="$t/denied-lockfile.md"
printf 'denied lockfile case\n' > "$denied_coord"
FAKE_DIFF_PATHS=pnpm-lock.yaml run fleet-gateway "$TEST_SHA" denied "$denied_coord" > "$t/out" 2>&1 || status=$?
[[ $status == 3 ]] || {
  echo "lockfile diff returned $status" >&2
  cat "$t/out" >&2
  exit 1
}
grep -Fq '需镜像发版' "$t/out" || {
  cat "$t/out" >&2
  exit 1
}
grep -Fq 'PARTIAL: 1 个文件没送' "$t/out" || {
  echo 'lockfile refusal did not report its undelivered file' >&2
  cat "$t/out" >&2
  exit 1
}
! grep -Fq 'docker-build:' "$CALLS" || {
  echo 'release-only diff reached the image build' >&2
  exit 1
}
! grep -Fq 'scp:' "$CALLS" || {
  echo 'release-only diff reached remote copy' >&2
  exit 1
}
release_index=0
for release_path in package.json packages/fleet-gateway/Dockerfile compose.yml migrations/001/up.sql \
  .zenoforge/pnpm-lock.yaml .zenoforge/migrations/001/up.sql .zenoforge/build/Dockerfile .zenoforge/build/compose.yml; do
  release_index=$((release_index + 1))
  denied_coord="$t/denied-release-$release_index.md"
  printf 'denied release case\n' > "$denied_coord"
  status=0
  FAKE_DIFF_PATHS=$release_path run fleet-gateway "$TEST_SHA" denied "$denied_coord" > "$t/out" 2>&1 || status=$?
  if [[ $status != 3 ]] || ! grep -Fq '需镜像发版' "$t/out" || \
    ! grep -Fq 'PARTIAL: 1 个文件没送' "$t/out" || \
    ! grep -Fq "NOT-SHIPPED: $release_path -> 需镜像发版" "$denied_coord"; then
    echo "release-only path was not refused: $release_path" >&2
    cat "$t/out" >&2
    exit 1
  fi
done
nonruntime_paths=$'packages/employee-runtime/tests/unit/runtime.test.ts\npackages/employee-runtime/test/unit/route.spec.ts\npackages/employee-runtime/src/__tests__/route.ts\npackages/employee-runtime/fixtures/runtime.json\npackages/employee-runtime/src/route.test.ts\npackages/employee-runtime/src/route.spec.ts\npackages/employee-runtime/src/test_route.py\nlessons/hf-coverage.md\ndocs/hotfix.md\n.github/workflows/coverage.yml\n.agents/skills/coverage/SKILL.md\n.zenoforge/build/pack/scripts/agent/hotfix/hf-coverage.sh'
nonruntime_coord="$t/nonruntime.md"
printf 'nonruntime candidate case\n' > "$nonruntime_coord"
status=0
FAKE_DIFF_PATHS=$nonruntime_paths run fleet-gateway "$TEST_SHA" nonruntime "$nonruntime_coord" > "$t/out" 2>&1 || status=$?
[[ $status == 0 ]] || {
  echo "tests and lessons diff returned $status" >&2
  cat "$t/out" >&2
  exit 1
}
while IFS= read -r nonruntime_path; do
  grep -Fxq "NOT-NEEDED: $nonruntime_path -> 不需要发" "$nonruntime_coord" || {
    echo "non-runtime path was not reported as not needed: $nonruntime_path" >&2
    cat "$nonruntime_coord" >&2
    exit 1
  }
done <<< "$nonruntime_paths"
grep -Fxq 'OK' "$nonruntime_coord" || {
  echo 'non-runtime-only candidate did not finish coverage cleanly' >&2
  cat "$nonruntime_coord" >&2
  exit 1
}
! grep -Fq 'PARTIAL:' "$nonruntime_coord" || {
  echo 'non-runtime paths were counted as undelivered' >&2
  cat "$nonruntime_coord" >&2
  exit 1
}
: > "$CALLS"
status=0
RELEASE_RC=0 run fleet-gateway "$TEST_SHA" release-active > "$t/out" 2>&1 || status=$?
[[ $status == 1 ]] || {
  echo "active release returned $status" >&2
  cat "$t/out" >&2
  exit 1
}
! grep -Fq 'docker-build:' "$CALLS" || {
  echo 'active release reached the image build' >&2
  exit 1
}
! grep -Fq 'scp:' "$CALLS" || {
  echo 'active release reached remote copy' >&2
  exit 1
}

source_origin=$t/pr-origin.git
source_checkout=$t/pr-source-checkout
source_author=$t/pr-author
source_no_pr=$t/no-pr-checkout
"$REAL_GIT" init --bare -q "$source_origin"
"$REAL_GIT" -C "$source_origin" symbolic-ref HEAD refs/heads/main
"$REAL_GIT" init -q -b main "$source_checkout"
"$REAL_GIT" -C "$source_checkout" remote add origin "$source_origin"
printf 'base source\n' > "$source_checkout/source.js"
"$REAL_GIT" -C "$source_checkout" add source.js
"$REAL_GIT" -C "$source_checkout" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm 'fixture main source'
"$REAL_GIT" -C "$source_checkout" push -q -u origin main
PR_BASE_SHA=$("$REAL_GIT" -C "$source_checkout" rev-parse HEAD)
"$REAL_GIT" clone -q --branch main "$source_origin" "$source_no_pr"
"$REAL_GIT" clone -q --branch main "$source_origin" "$source_author"
"$REAL_GIT" -C "$source_author" switch -q -c agent/runtime-dist-test
printf 'PR source\n' > "$source_author/source.js"
"$REAL_GIT" -C "$source_author" add source.js
"$REAL_GIT" -C "$source_author" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm 'fixture hotfix PR source'
PR_HEAD_SHA=$("$REAL_GIT" -C "$source_author" rev-parse HEAD)
"$REAL_GIT" -C "$source_author" push -q origin HEAD:refs/pull/42/head
PR_SHORT_SHA=${PR_HEAD_SHA:0:7}
source_status=0
source_output=$(HOTFIX_PR_JSON="[{\"number\":42,\"headRefOid\":\"$PR_HEAD_SHA\"}]" \
  SOURCE_LOOKUP_MODE=real BASE_SHA="$PR_BASE_SHA" VECTA_REPO_DIR="$source_checkout" \
  run fleet-gateway "$PR_SHORT_SHA" gateway-pr-head --build-only 2>&1) || source_status=$?
[[ $source_status == 0 ]] || {
  echo "missing local PR head returned $source_status" >&2
  printf '%s\n' "$source_output" >&2
  exit 1
}
[[ $("$REAL_GIT" -C "$source_checkout" rev-parse --verify 'FETCH_HEAD^{commit}') == "$PR_HEAD_SHA" ]] || {
  echo 'missing local PR head did not fetch the matching PR head' >&2
  exit 1
}
[[ $(wc -l < "$PR_QUERY_LOG") == 1 ]] || {
  echo 'missing local PR head did not reuse one open-hotfix PR query' >&2
  cat "$PR_QUERY_LOG" >&2
  exit 1
}
grep -Fq "artifact_ready=app/packages/fleet-gateway/dist" <<< "$source_output" || {
  echo 'missing local PR head did not reach a successful runtime artifact build' >&2
  printf '%s\n' "$source_output" >&2
  exit 1
}
grep -Fq 'NOT-SHIPPED: source.js -> 需镜像发版' <<< "$source_output" && \
  grep -Fq 'PARTIAL: 1 个文件没送' <<< "$source_output" || {
  echo 'build-only did not report its undelivered image path' >&2
  printf '%s\n' "$source_output" >&2
  exit 1
}

duplicate_suffix=$(printf '%033d' 0)
duplicate_head_sha=$PR_SHORT_SHA$duplicate_suffix
duplicate_status=0
HOTFIX_PR_JSON="[{\"number\":42,\"headRefOid\":\"$PR_HEAD_SHA\"},{\"number\":43,\"headRefOid\":\"$duplicate_head_sha\"}]" \
  SOURCE_LOOKUP_MODE=real BASE_SHA="$PR_BASE_SHA" VECTA_REPO_DIR="$source_no_pr" \
  run fleet-gateway "$PR_SHORT_SHA" gateway-duplicate-pr --build-only > "$t/out" 2>&1 || duplicate_status=$?
[[ $duplicate_status == 1 ]] || {
  echo "short SHA matching multiple PR heads returned $duplicate_status" >&2
  cat "$t/out" >&2
  exit 1
}
grep -Fxq 'hf-apply-runtime-dist: source SHA matches multiple open hotfix PR heads' "$t/out" || {
  echo 'short SHA matching multiple PR heads did not fail as ambiguous' >&2
  cat "$t/out" >&2
  exit 1
}

local_non_pr_status=0
HOTFIX_PR_JSON='[]' SOURCE_LOOKUP_MODE=real BASE_SHA="$PR_BASE_SHA" VECTA_REPO_DIR="$source_checkout" \
  run fleet-gateway "$PR_SHORT_SHA" gateway-local-non-pr --build-only > "$t/out" 2>&1 || local_non_pr_status=$?
[[ $local_non_pr_status == 1 ]] || {
  echo "local non-PR SHA returned $local_non_pr_status" >&2
  cat "$t/out" >&2
  exit 1
}
grep -Fxq 'hf-apply-runtime-dist: source is neither on main nor an open hotfix PR head' "$t/out" || {
  echo 'local non-PR SHA changed its original error' >&2
  cat "$t/out" >&2
  exit 1
}

unavailable_status=0
HOTFIX_PR_JSON='[]' SOURCE_LOOKUP_MODE=real BASE_SHA="$PR_BASE_SHA" VECTA_REPO_DIR="$source_no_pr" \
  run fleet-gateway "$PR_SHORT_SHA" gateway-no-pr --build-only > "$t/out" 2>&1 || unavailable_status=$?
[[ $unavailable_status == 1 ]] || {
  echo "missing SHA without a PR returned $unavailable_status" >&2
  cat "$t/out" >&2
  exit 1
}
grep -Fxq 'fatal: Needed a single revision' "$t/out" || {
  echo 'missing SHA without a PR changed the original Git error' >&2
  cat "$t/out" >&2
  exit 1
}
grep -Fxq 'hf-apply-runtime-dist: source SHA is unavailable' "$t/out" || {
  echo 'missing SHA without a PR changed its original error' >&2
  cat "$t/out" >&2
  exit 1
}
printf 'hf-apply-runtime-dist.test.sh: ok\n'
