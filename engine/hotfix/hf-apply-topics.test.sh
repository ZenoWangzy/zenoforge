#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../test-env.sh"
p=$(cd "$(dirname "$0")" && pwd)
t=$(mktemp -d "$TMPDIR/hf-apply-topics.XXXXXX")
mkdir -p "$t/engine/hotfix" "$t/engine" "$t/config" "$t/bin" "$t/product" "$t/container-root"
cp "$p/hf-apply-topics.sh" "$p/hf-coverage.sh" "$p/register-release-drift-carried.sh" "$t/engine/hotfix/"
cp "$p/../config.sh" "$t/engine/"
git init -q --bare "$t/origin.git"
git init -q -b main "$t/product"
git -C "$t/product" config user.name fixture
git -C "$t/product" config user.email fixture@example.invalid
git -C "$t/product" remote add origin "$t/origin.git"
hook_path=packages/fruit-industry-pack/runtime/hermes/fruit-v4-workbench-hooks/__init__.py
topic_path=packages/fruit-industry-pack/runtime/vecta/variants/fruit-v4/fruit-v4-workbench/topics/queries.md
migration_path=packages/fruit-industry-pack/migrations/0042-live.sql
mkdir -p "$(dirname "$t/product/$hook_path")" "$(dirname "$t/product/$topic_path")" "$(dirname "$t/product/$migration_path")"
printf 'hook before\n' > "$t/product/$hook_path"
printf 'topic before\n' > "$t/product/$topic_path"
printf 'migration before\n' > "$t/product/$migration_path"
git -C "$t/product" add .
git -C "$t/product" commit -qm base
git -C "$t/product" push -q -u origin main
printf 'hook after\n' > "$t/product/$hook_path"
printf 'topic after\n' > "$t/product/$topic_path"
printf 'migration after\n' > "$t/product/$migration_path"
git -C "$t/product" add .
git -C "$t/product" commit -qm candidate
git -C "$t/product" push -q origin main
candidate=$(git -C "$t/product" rev-parse HEAD)
cat > "$t/product/scripts-setup.tmp" <<'TARGETS'
employee_runtime_targets() {
  [[ "$1" == --fruit-tenant && "$2" == fixture-tenant ]] || return 2
  printf '%s\n' 'tenant:fixture+one@example.invalid|vecta-shard-one|/data/vecta/hermes/profiles/profile-one' \
    'tenant:fixture+two@example.invalid|vecta-shard-one|/data/vecta/hermes/profiles/profile-two'
}
TARGETS
mkdir -p "$t/product/scripts/ops"
mv "$t/product/scripts-setup.tmp" "$t/product/scripts/ops/employee-runtime-target.sh"
chmod +x "$t/product/scripts/ops/employee-runtime-target.sh"
cat > "$t/config/hotfix.json" <<JSON
{"apply_dist":{"host":"local","host_env":"TOPICS_HOST","repo_env":"TOPICS_REPO","repo_home_relative":"unused","release_unit":"release.service","backup_root":"$t/remote-backups","coord_root":"$t/remote-coord","registry":"$t/registry","package_dir":"packages/fruit-industry-pack","container_path":"/app/packages/fruit-industry-pack/dist","containers":["openclaw-fleet-gateway"]},"apply_topics":{"template_container":"openclaw-fleet-gateway","template_root":"/app/industry-packs"}}
JSON
cat > "$t/bin/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
exit "${RELEASE_RC:-1}"
SYSTEMCTL
cat > "$t/bin/scp" <<'SCP'
#!/usr/bin/env bash
[[ "$1" == -q ]] && shift
source_path=$1
destination=${2#*:}
mkdir -p -- "$(dirname -- "$destination")"
cp -- "$source_path" "$destination"
SCP
cat > "$t/bin/ssh" <<'SSH'
#!/usr/bin/env bash
remote_command=${@: -1}
[[ "$remote_command" == 'bash -s -- '* ]] || exit 97
read -r -a remote_args <<< "${remote_command#bash -s -- }"
cat > "$REMOTE_SCRIPT"
bash "$REMOTE_SCRIPT" "${remote_args[@]}"
SSH
cat > "$t/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
container_root="$TEST_CONTAINER_ROOT/$2"
case "$1" in
  cp)
    source_path=$2
    destination=$3
    if [[ "$source_path" == *:* ]]; then
      container=${source_path%%:*}
      source_path="$TEST_CONTAINER_ROOT/$container${source_path#*:}"
      mkdir -p -- "$(dirname -- "$destination")"
      cp -- "$source_path" "$destination"
    else
      container=${destination%%:*}
      destination_path="$TEST_CONTAINER_ROOT/$container${destination#*:}"
      mkdir -p -- "$(dirname -- "$destination_path")"
      cp -- "$source_path" "$destination_path"
      if [[ "${CORRUPT_INSTALL:-0}" == 1 && "$source_path" == *topics-stage-*/files/* ]]; then
        printf 'corrupt\n' >> "$destination_path"
      fi
    fi
    ;;
  exec)
    container=$2
    shift 2
    case "$1" in
      mkdir) shift; [[ "$1" == -p ]]; shift; [[ "$1" == -- ]] && shift; mkdir -p -- "$TEST_CONTAINER_ROOT/$container$1" ;;
      test) [[ "$2" == -f ]] && [[ -f "$TEST_CONTAINER_ROOT/$container$3" ]] ;;
      rm) shift; [[ "$1" == -- ]] && shift; rm -- "$TEST_CONTAINER_ROOT/$container$1" ;;
      *) exit 97 ;;
    esac
    ;;
  *) exit 97 ;;
esac
DOCKER
chmod +x "$t/bin/"*
export PATH="$t/bin:$PATH" ZF_CONFIG_ROOT="$t/config" ZF_REPO_DIR="$t/engine" TOPICS_REPO="$t/product" TOPICS_HOST=local
export REMOTE_SCRIPT="$t/remote-script.sh" TEST_CONTAINER_ROOT="$t/container-root"
coord="$t/coord.md"
printf 'Demo repair\n' > "$coord"
list_output=$("$t/engine/hotfix/hf-coverage.sh" list "$candidate")
[[ "$list_output" == *"NOT-SHIPPED: $hook_path -> hf-apply-hook.sh"* ]]
[[ "$list_output" == *"NOT-SHIPPED: $topic_path -> hf-apply-topics.sh"* ]]
[[ "$list_output" == *"NOT-SHIPPED: $migration_path -> 需镜像发版"* ]]
[[ "${list_output##*$'\n'}" == 'PARTIAL: 3 个文件没送' ]]
template_container=openclaw-fleet-gateway
template_path=/app/industry-packs/fruit-v4/runtime/vecta/variants/fruit-v4/fruit-v4-workbench/topics/queries.md
profile_one=vecta-shard-one/data/vecta/hermes/profiles/profile-one
profile_two=vecta-shard-one/data/vecta/hermes/profiles/profile-two
for target in "$template_container${template_path}" "$profile_one/skills/managed/fruit-v4-workbench/topics/queries.md" \
  "$profile_one/runtime-skills/fruit-v4-workbench/topics/queries.md" \
  "$profile_two/skills/managed/fruit-v4-workbench/topics/queries.md" \
  "$profile_two/runtime-skills/fruit-v4-workbench/topics/queries.md"; do
  mkdir -p "$(dirname "$t/container-root/$target")"
  printf 'topic before\n' > "$t/container-root/$target"
done
: > "$t/registry"
dry_output=$("$t/engine/hotfix/hf-apply-topics.sh" --dry-run "$candidate" fixture-tenant topics-test "$coord")
[[ "$dry_output" == *"WILL-SEND: $topic_path"* ]]
[[ "$dry_output" == *"profile-one"* && "$dry_output" == *"profile-two"* ]]
[[ "$dry_output" == *"WILL-SEND: $topic_path -> template $template_container:$template_path"* ]]
[[ "$dry_output" != *"fixture+one@example.invalid"* && "$dry_output" != *"fixture+two@example.invalid"* ]]
[[ "$dry_output" == *"CANDIDATE: $hook_path -> hf-apply-hook.sh"* ]]
[[ "$dry_output" == *"CANDIDATE: $topic_path -> hf-apply-topics.sh"* ]]
[[ "$dry_output" == *"CANDIDATE: $migration_path -> 需镜像发版"* ]]
[[ "$dry_output" == *"skills/managed/fruit-v4-workbench/topics/queries.md"* ]]
[[ "$dry_output" == *"runtime-skills/fruit-v4-workbench/topics/queries.md"* ]]
[[ "$dry_output" == *"NOT-SHIPPED: $hook_path -> hf-apply-hook.sh"* ]]
[[ "$dry_output" == *"NOT-SHIPPED: $migration_path -> 需镜像发版"* ]]
[[ "${dry_output##*$'\n'}" == 'PARTIAL: 2 个文件没送' ]]
[[ ! -s "$t/registry" ]]
install_output=$("$t/engine/hotfix/hf-apply-topics.sh" "$candidate" fixture-tenant topics-test "$coord")
[[ "${install_output##*$'\n'}" == 'PARTIAL: 2 个文件没送' ]]
[[ "$install_output" != *"fixture+one@example.invalid"* && "$install_output" != *"fixture+two@example.invalid"* ]]
for target in "$template_container${template_path}" "$profile_one/skills/managed/fruit-v4-workbench/topics/queries.md" \
  "$profile_one/runtime-skills/fruit-v4-workbench/topics/queries.md" \
  "$profile_two/skills/managed/fruit-v4-workbench/topics/queries.md" \
  "$profile_two/runtime-skills/fruit-v4-workbench/topics/queries.md"; do
  cmp -s "$t/product/$topic_path" "$t/container-root/$target"
done
[[ $(wc -l < "$t/registry") -eq 5 ]]
grep -Fq "NOT-SHIPPED: $hook_path -> hf-apply-hook.sh" "$coord"
grep -Fq "NOT-SHIPPED: $migration_path -> 需镜像发版" "$coord"
"$t/engine/hotfix/hf-apply-topics.sh" --restore topics-test
for target in "$template_container${template_path}" "$profile_one/skills/managed/fruit-v4-workbench/topics/queries.md" \
  "$profile_one/runtime-skills/fruit-v4-workbench/topics/queries.md" \
  "$profile_two/skills/managed/fruit-v4-workbench/topics/queries.md" \
  "$profile_two/runtime-skills/fruit-v4-workbench/topics/queries.md"; do
  [[ $(cat "$t/container-root/$target") == 'topic before' ]]
done
[[ ! -s "$t/registry" ]]
corrupt_output_status=0
CORRUPT_INSTALL=1 "$t/engine/hotfix/hf-apply-topics.sh" "$candidate" fixture-tenant topics-corrupt "$coord" >/dev/null 2>&1 || corrupt_output_status=$?
[[ "$corrupt_output_status" -ne 0 ]]
  printf 'hf-apply-topics test passed\n'
