#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../test-env.sh"
p=$(cd "$(dirname "$0")" && pwd)
t=$(mktemp -d -p "$p/../../.git")
mkdir -p "$t/engine/hotfix" "$t/bin" "$t/config" "$t/pack/hotfix" "$t/repo"
cp "$p/hf-apply-hook.sh" "$p/hf-coverage.sh" "$t/engine/hotfix/"
cp "$p/../config.sh" "$t/engine/"
cp -a "$p/../lib.d" "$t/engine/"
cat > "$t/engine/hotfix/hf-source-check.sh" <<'STUB'
#!/usr/bin/env bash
exit "${SOURCE_RC:-0}"
STUB
cat > "$t/engine/hotfix/hf-accept.sh" <<'STUB'
#!/usr/bin/env bash
printf 'accept:%s\n' "$HF_SHA" >> "$CALLS"
STUB
hook_path=packages/fruit-industry-pack/runtime/hermes/fruit-v4-workbench-hooks/__init__.py
mkdir -p "$(dirname "$t/repo/$hook_path")"
git init -q --bare "$t/origin.git"
git init -q -b main "$t/repo"
git -C "$t/repo" config user.name fixture
git -C "$t/repo" config user.email fixture@example.invalid
git -C "$t/repo" remote add origin "$t/origin.git"
printf 'hook content\n' > "$t/repo/$hook_path"
git -C "$t/repo" add "$hook_path"
git -C "$t/repo" commit -qm candidate
git -C "$t/repo" push -q -u origin main
for c in scp ssh systemctl; do
  cat > "$t/bin/$c" <<'STUB'
#!/usr/bin/env bash
case "${0##*/}" in
  systemctl) exit "${RELEASE_RC:-1}" ;;
  git) exit 1 ;;
  ssh) printf 'ssh:' >> "$CALLS"; printf ' <%s>' "$@" >> "$CALLS"; printf '\n' >> "$CALLS"; cat > "$REMOTE" ;;
  *) printf 'scp:' >> "$CALLS"; printf ' <%s>' "$@" >> "$CALLS"; printf '\n' >> "$CALLS" ;;
esac
STUB
done
mkdir -p "$t/repo/scripts/ops"
cat > "$t/repo/scripts/ops/restart-when-idle.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ ${1:-} == shard-stop && ${2:-} == gateway ]] || exit 2
count_file=${SHARD_BUSY_COUNT_FILE:-$CALLS.stop-count}
stop_count=$(cat "$count_file" 2>/dev/null || printf 0)
busy_limit=${SHARD_BUSY_REMAINING:-0}
if [[ $busy_limit == forever || ( $busy_limit =~ ^[0-9]+$ && $stop_count -lt $busy_limit ) ]]; then
  stop_count=$((stop_count + 1))
  printf '%s' "$stop_count" > "$count_file"
  printf 'shard-stop-busy:%s\n' "$stop_count" >> "$CALLS"
  echo 'BUSY shard has active employee turns' >&2
  exit 3
fi
echo shard-stop-idle >> "$CALLS"
STUB
cat > "$t/bin/restart" <<'STUB'
#!/usr/bin/env bash
printf 'restart:%s\n' "$*" >> "$CALLS"
STUB
chmod +x "$t/bin/"* "$t/engine/hotfix/"*.sh
CALLS="$t/calls"
test_home="$t/home"
mkdir -p "$test_home"
printf '#!/usr/bin/env bash\nprintf legacy > "$CALLS"\n' > "$t/pack/hotfix/hf-apply-hook.sh"
printf c > "$t/coord"
for config_root in "$t/repo" "$test_home"; do
  mkdir -p "$config_root/.zenoforge"
  printf '{}\n' > "$config_root/.zenoforge/hotfix.json"
  : > "$CALLS"
  if ! (cd "$config_root" && env PATH="$t/bin:$PATH" HOME="$test_home" ZF_CONFIG_ROOT="$config_root/.zenoforge" \
    ZF_PACK_DIR="$t/pack" ZF_REPO_DIR="$config_root" CALLS="$CALLS" REMOTE="$t/remote" \
    "$t/engine/hotfix/hf-apply-hook.sh" "$t/repo/$hook_path" tag "$t/coord"); then
    echo "hook did not use legacy pack from cwd $config_root" >&2
    exit 1
  fi
  [[ $(cat "$CALLS") == legacy ]] || {
    echo "hook selected a different path from cwd $config_root: $(cat "$CALLS")" >&2
    exit 1
  }
done
: > "$CALLS"
export PATH="$t/bin:$PATH" ZF_CONFIG_ROOT=$t/config ZF_PACK_DIR=$t/pack ZF_REPO_DIR=$t/repo CALLS=$t/calls REMOTE=$t/remote
printf c > "$t/coord"
cat > "$t/config/hotfix.json" <<'JSON'
{"apply_hook":{"host":"override","host_env":"TEST_HOST","release_unit":"release.service","backup_root":"/backups","coord_root":"/coord","container":"gateway","container_path":"/app/hook.py","profiles_root":"/profiles","profile_path":"plugins/hook.py","registry":"/registry","restart":["restart","target"]}}
JSON
sed 's/override/packhost/' "$t/config/hotfix.json" > "$t/pack/hotfix.json"
SOURCE_RC=1 "$t/engine/hotfix/hf-apply-hook.sh" "$t/repo/$hook_path" tag "$t/coord" >/dev/null 2>&1 && exit 1
[[ ! -s $CALLS ]]
RELEASE_RC=0 "$t/engine/hotfix/hf-apply-hook.sh" "$t/repo/$hook_path" tag "$t/coord" >/dev/null 2>&1 && exit 1
[[ ! -s $CALLS ]]
rc=0
idle_output=$(SHARD_BUSY_REMAINING=2 SHARD_BUSY_COUNT_FILE="$t/stop-count" \
  HF_RUNTIME_IDLE_WAIT_SECONDS=10 HF_RUNTIME_IDLE_POLL_SECONDS=0 \
  "$t/engine/hotfix/hf-apply-hook.sh" "$t/repo/$hook_path" tag "$t/coord" 2>&1) || rc=$?
[[ $rc == 0 ]] || { echo "hook should install after two BUSY responses; exit=$rc output=$idle_output" >&2; exit 1; }
idle_one=$(grep -n '^shard-stop-busy:1$' "$CALLS" | cut -d: -f1 || true)
idle_two=$(grep -n '^shard-stop-busy:2$' "$CALLS" | cut -d: -f1 || true)
idle_ready=$(grep -n '^shard-stop-idle$' "$CALLS" | cut -d: -f1 || true)
first_scp=$(grep -n '^scp:' "$CALLS" | head -1 | cut -d: -f1 || true)
[[ -n $idle_one && -n $idle_two && -n $idle_ready && -n $first_scp && \
  $idle_one -lt $idle_two && $idle_two -lt $idle_ready && $idle_ready -lt $first_scp ]] || {
  echo "hook did not wait for idle before writing: $(cat "$CALLS")" >&2
  exit 1
}
grep -Fq '<override:/backups/tag-patched.py>' "$CALLS"
grep -Fq 'restart:target' "$CALLS"
grep -Fq 'accept:' "$CALLS"
grep -Fq 'docker cp "$N" "$container:$target"' "$REMOTE"
: > "$CALLS"
rc=0
timeout_output=$(SHARD_BUSY_REMAINING=forever SHARD_BUSY_COUNT_FILE="$t/stop-count-timeout" \
  HF_RUNTIME_IDLE_WAIT_SECONDS=1 HF_RUNTIME_IDLE_POLL_SECONDS=1 \
  "$t/engine/hotfix/hf-apply-hook.sh" "$t/repo/$hook_path" timeout "$t/coord" 2>&1) || rc=$?
[[ $rc == 3 ]] || { echo "hook should retain BUSY exit 3 at the wait limit; exit=$rc output=$timeout_output" >&2; exit 1; }
grep -Eq 'waiting [0-9]+s' <<<"$timeout_output" || { echo "busy timeout omitted elapsed seconds: $timeout_output" >&2; exit 1; }
grep -Fq 'shard-stop-busy:1' "$CALLS" && grep -Fq 'shard-stop-busy:2' "$CALLS" || {
  echo "hook did not poll until the timeout: $(cat "$CALLS")" >&2
  exit 1
}
! grep -Eq '^(scp:|ssh:|restart:)' "$CALLS" || { echo "hook wrote after timeout: $(cat "$CALLS")" >&2; exit 1; }
mv "$t/config/hotfix.json" "$t/config/saved"
"$t/engine/hotfix/hf-apply-hook.sh" "$t/repo/$hook_path" tag "$t/coord"
grep -Fq '<packhost:/backups/tag-patched.py>' "$CALLS"
mv "$t/pack/hotfix.json" "$t/pack/saved"
! "$t/engine/hotfix/hf-apply-hook.sh" "$t/repo/$hook_path" tag "$t/coord" >/dev/null 2>&1
printf '#!/usr/bin/env bash\nprintf legacy > "$CALLS"\n' > "$t/pack/hotfix/hf-apply-hook.sh"
"$t/engine/hotfix/hf-apply-hook.sh" "$t/repo/$hook_path" tag "$t/coord"
[[ $(cat "$CALLS") == legacy ]]
