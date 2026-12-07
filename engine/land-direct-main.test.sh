#!/usr/bin/env bash
set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/land-direct-main-lane.sh"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

fixture="$test_env_root/land-direct-main-sync"
mkdir -p "$fixture/engine/systemd" "$fixture/ops/host"
git -C "$fixture" init -q -b main
git -C "$fixture" config user.name test
git -C "$fixture" config user.email test@example.invalid
printf 'exit 0\n' > "$fixture/engine/systemd/sync-cihost-alpha.sh"
printf 'exit 0\n' > "$fixture/engine/systemd/sync-cihost-beta.sh"
printf 'exit 0\n' > "$fixture/engine/systemd/sync-cihost-alpha.test.sh"
printf 'unit\n' > "$fixture/engine/systemd/cihost-alpha.service"
printf 'source\n' > "$fixture/ops/host/agent.py"
git -C "$fixture" add .
git -C "$fixture" commit -qm 'seed host sync fixture'
ZF_CIHOST_SYNC_ROOTS='engine/systemd ops/host scripts/ops/systemd'

selected="$(cd "$fixture" && land_direct_main_sync_script_paths cihost HEAD HEAD \
  engine/systemd/sync-cihost-alpha.sh \
  engine/systemd/cihost-alpha.service \
  engine/systemd/sync-cihost-alpha.test.sh \
  ops/host/agent.py)"
[[ "$selected" == engine/systemd/sync-cihost-alpha.sh ]] || fail 'selected scripts must be only changed sync sources'

empty_result="$(cd "$fixture" && land_direct_main_sync_script_paths cihost HEAD HEAD \
  engine/systemd/cihost-alpha.service \
  engine/systemd/sync-cihost-removed.sh 2>&1)"
[[ "$empty_result" == 'land-direct-main: no cihost sync scripts selected from changed sources' ]] \
  || fail 'empty selection must print one explicit no-sync result'

mkdir -p "$fixture/scripts/ops/systemd" "$fixture/.zenoforge/build/pack/scripts/agent/systemd"
mkdir -p "$fixture/engine-source/systemd" "$fixture/host-ops/scripts/agent/systemd"
cat > "$fixture/scripts/ops/systemd/sync-mypc-capacity-reclaim.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
[[ -f "$script_dir/build-capacity-gate.sh" ]]
install -D -m 0755 "$script_dir/mypc-build-capacity-reclaim.sh" \
  "$CIHOST_VERIFY_ROOT/usr/local/libexec/vecta/mypc-build-capacity-reclaim.sh"
install -D -m 0644 "$script_dir/mypc-capacity-reclaim.service" \
  "$CIHOST_VERIFY_ROOT/etc/systemd/system/mypc-capacity-reclaim.service"
install -D -m 0644 "$script_dir/mypc-capacity-reclaim.timer" \
  "$CIHOST_VERIFY_ROOT/etc/systemd/system/mypc-capacity-reclaim.timer"
EOF
chmod +x "$fixture/scripts/ops/systemd/sync-mypc-capacity-reclaim.sh"
printf 'old script\n' > "$fixture/.zenoforge/build/pack/scripts/agent/systemd/mypc-build-capacity-reclaim.sh"
printf 'unit\n' > "$fixture/.zenoforge/build/pack/scripts/agent/systemd/mypc-capacity-reclaim.service"
printf 'capacity gate\n' > "$fixture/engine-source/systemd/build-capacity-gate.sh"
printf 'timer\n' > "$fixture/host-ops/scripts/agent/systemd/mypc-capacity-reclaim.timer"
git -C "$fixture" add .
git -C "$fixture" commit -qm 'seed vendored pack host sync fixture'
git -C "$fixture" switch -qc agent/pack-sync-fixture
printf 'new merged script\n' > "$fixture/.zenoforge/build/pack/scripts/agent/systemd/mypc-build-capacity-reclaim.sh"
git -C "$fixture" add .zenoforge/build/pack/scripts/agent/systemd/mypc-build-capacity-reclaim.sh
git -C "$fixture" commit -qm 'change one pack host script'
git -C "$fixture" switch -q main
git -C "$fixture" merge --no-ff -qm 'merge pack host script fixture' agent/pack-sync-fixture

merged_head="$(git -C "$fixture" rev-parse HEAD)"
merged_parent="$(git -C "$fixture" rev-parse HEAD^1)"
mapfile -t pack_changed_paths < <(git -C "$fixture" diff --name-only "$merged_parent...$merged_head")
selected_pack_sync="$(cd "$fixture" && land_direct_main_sync_script_paths mypc "$merged_head" "$merged_head" \
  "${pack_changed_paths[@]}")"
[[ "$selected_pack_sync" == scripts/ops/systemd/sync-mypc-capacity-reclaim.sh ]] \
  || fail 'pack script change must select its installer after a merge'

eval "$(sed -n '/^cihost_sync_archive() {/,/^}/p' "$script_dir/land-direct-main.sh")"
ZF_CIHOST_SYNC_ROOTS='scripts/agent/systemd scripts/ops/systemd'
ZF_ENGINE_DIR="$fixture/engine-source"
ZF_HOST_OPS_DIR="$fixture/host-ops"
archive_tree="$fixture/archive"
install_tree="$fixture/installed"
mkdir -p "$archive_tree" "$install_tree"
cd "$fixture"
cihost_sync_archive "$merged_head" "$selected_pack_sync" "${pack_changed_paths[@]}" \
  | tar -xf - -C "$archive_tree"
grep -Fq '.zenoforge/build/pack/scripts/agent/systemd/mypc-build-capacity-reclaim.sh' \
  < <(find "$archive_tree" -type f -printf '%P\n') || fail 'archive must retain vendored pack script source'
grep -Fq 'scripts/ops/systemd/mypc-build-capacity-reclaim.sh' \
  < <(find "$archive_tree" -type f -printf '%P\n') || fail 'installer archive must stage the pack script beside itself'
grep -Fq 'scripts/ops/systemd/mypc-capacity-reclaim.service' \
  < <(find "$archive_tree" -type f -printf '%P\n') || fail 'installer archive must stage unit templates beside itself'
grep -Fq 'scripts/ops/systemd/mypc-capacity-reclaim.timer' \
  < <(find "$archive_tree" -type f -printf '%P\n') || fail 'installer archive must include host-ops unit templates'
grep -Fq 'scripts/ops/systemd/build-capacity-gate.sh' \
  < <(find "$archive_tree" -type f -printf '%P\n') || fail 'installer archive must include engine helper sources'

CIHOST_VERIFY_ROOT="$install_tree" bash "$archive_tree/$selected_pack_sync"
CIHOST_VERIFY_ROOT="$install_tree" bash "$archive_tree/scripts/ops/systemd/.land-direct-main-verify-host-artifacts.sh" "$archive_tree"
cmp -s "$archive_tree/.zenoforge/build/pack/scripts/agent/systemd/mypc-build-capacity-reclaim.sh" \
  "$install_tree/usr/local/libexec/vecta/mypc-build-capacity-reclaim.sh" \
  || fail 'fixture merge must install the changed script byte-for-byte'
printf 'drift\n' > "$install_tree/usr/local/libexec/vecta/mypc-build-capacity-reclaim.sh"
if CIHOST_VERIFY_ROOT="$install_tree" bash "$archive_tree/scripts/ops/systemd/.land-direct-main-verify-host-artifacts.sh" "$archive_tree"; then
  fail 'post-install cmp must fail when the installed script drifts'
fi

printf 'land direct main sync: PASS\n'
