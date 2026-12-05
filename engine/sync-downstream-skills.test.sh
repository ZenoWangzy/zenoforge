#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fail() { echo "sync-downstream-skills.test.sh: $*" >&2; exit 1; }

test_root="$test_env_root/downstream-sync"
release_one="$test_root/releases/one"
release_two="$test_root/releases/two"
engine_live="$test_root/engine-live"
private_repo="$HOME/private-home"
overlay_dir="$private_repo/skill-overlays"
export CLAUDE_CONFIG_DIR="$HOME/claude"
export CODEX_HOME="$HOME/codex"
export XDG_DATA_HOME="$HOME/data"
export ZF_CLAUDE_LOG="$test_root/claude.log"
tool_source="$SCRIPT_DIR/../tools/sync-downstream-skills.sh"

make_release() {
  local release="$1" matt_pin="$2" pstack_pin="$3" body="$4"
  mkdir -p "$release/.agents/skills/shared" "$release/.agents/skills/clash" \
    "$release/.agents/skills/ask-zeno" "$release/.agents/skills/solve" \
    "$release/engine/vendor/pstack/skills/shared" "$release/engine/vendor/pstack/skills/unique-pstack" \
    "$release/engine/vendor/ub-mode" "$release/tools"
  printf '{"commit":"%s","files":["shared/SKILL.md"]}\n' "$matt_pin" > "$release/.agents/matt-skills.manifest.json"
  printf 'name: clash\n' > "$release/.agents/skills/clash/SKILL.md"
  printf 'name: ask-zeno\n' > "$release/.agents/skills/ask-zeno/SKILL.md"
  printf 'name: solve\n' > "$release/.agents/skills/solve/SKILL.md"
  printf 'repo: https://example.invalid/plugins\npath: pstack/\nsha: %s\n' "$pstack_pin" > "$release/engine/vendor/pstack/UPSTREAM"
  printf '{"name":"pstack","version":"0.1.0","description":"pstack fixture"}\n' > "$release/engine/vendor/pstack/plugin.json"
  printf 'name: shared\n' > "$release/engine/vendor/pstack/skills/shared/SKILL.md"
  cat > "$release/engine/vendor/pstack/skills/unique-pstack/SKILL.md" <<'EOF'
---
name: unique-pstack
description: fixture skill
---
pstack-body
EOF
  cat > "$release/.agents/skills/shared/SKILL.md" <<EOF
---
name: shared
description: fixture skill
---
$body
EOF
  printf '%s\n' '---' 'name: ub-mode' '---' > "$release/engine/vendor/ub-mode/SKILL.md"
  cp "$tool_source" "$release/tools/sync-downstream-skills.sh"
  chmod +x "$release/tools/sync-downstream-skills.sh"
}

mkdir -p "$test_root/bin" "$overlay_dir/matt-skills" "$overlay_dir/pstack" "$CODEX_HOME/skills" "$private_repo"
cat > "$test_root/bin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ZF_CLAUDE_LOG"
if [[ "$*" == 'plugin list --json' ]]; then
  printf '[{"id":"matt-skills@zenoforge-shared"},{"id":"pstack@zenoforge-shared"}]\n'
fi
EOF
chmod +x "$test_root/bin/claude"
export PATH="$test_root/bin:$PATH"
printf 'keep this user skill\n' > "$CODEX_HOME/skills/clash"
printf '{"model":"overlay-model","effortLevel":"high"}\n' > "$overlay_dir/matt-skills/shared.json"
printf '{"model":"pstack-overlay"}\n' > "$overlay_dir/pstack/unique-pstack.json"

matt_one=0123456789012345678901234567890123456789
pstack_one=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
matt_two=1234567890123456789012345678901234567890
pstack_two=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
make_release "$release_one" "$matt_one" "$pstack_one" first-pin
make_release "$release_two" "$matt_two" "$pstack_two" second-pin
mkdir -p "$release_one/.agents/skills/removed"
printf 'name: removed\n' > "$release_one/.agents/skills/removed/SKILL.md"
ln -s "$release_one" "$engine_live"

marketplace="$XDG_DATA_HOME/zenoforge/claude-marketplace"
mkdir -p "$marketplace/plugins/.matt-skills.999999999.abandoned" "$marketplace/plugins/.pstack.999999999.abandoned"
bash "$engine_live/tools/sync-downstream-skills.sh" --overlay-dir "$overlay_dir" >/dev/null
[[ ! -e "$marketplace/plugins/.matt-skills.999999999.abandoned" && ! -e "$marketplace/plugins/.pstack.999999999.abandoned" ]] || fail 'a later run did not remove abandoned staging directories'
[[ "$(readlink "$CLAUDE_CONFIG_DIR/skills/shared")" == "$engine_live/.agents/skills/shared" ]] || fail 'Claude skill link does not point into the live release'
[[ "$(readlink "$CODEX_HOME/skills/unique-pstack")" == "$engine_live/engine/vendor/pstack/skills/unique-pstack" ]] || fail 'Codex pstack skill link is missing'
[[ "$(readlink "$CLAUDE_CONFIG_DIR/skills/ub-mode")" == "$engine_live/engine/vendor/ub-mode" ]] || fail 'ub-mode skill link is missing'
[[ "$(readlink "$CODEX_HOME/skills/ask-zeno")" == "$engine_live/.agents/skills/ask-zeno" ]] || fail 'ask-zeno skill link is missing'
[[ "$(readlink "$CODEX_HOME/skills/solve")" == "$engine_live/.agents/skills/solve" ]] || fail 'solve skill link is missing'
[[ -L "$CODEX_HOME/skills/removed" ]] || fail 'a first-pin skill link was not created'
[[ "$(cat "$CODEX_HOME/skills/clash")" == 'keep this user skill' ]] || fail 'an existing Codex skill was overwritten'
[[ "$(jq -r '.version' "$marketplace/plugins/matt-skills/.claude-plugin/plugin.json")" == "$matt_one" ]] || fail 'Matt plugin version does not match its pin'
[[ "$(jq -r '.version' "$marketplace/plugins/pstack/.claude-plugin/plugin.json")" == "$pstack_one" ]] || fail 'pstack plugin version does not match its pin'
jq -e '.plugins | map(.name) | sort == ["matt-skills", "pstack"]' "$marketplace/.claude-plugin/marketplace.json" >/dev/null || fail 'local marketplace entries are incomplete'
jq -e --arg matt "$matt_one" --arg pstack "$pstack_one" '[.plugins[] | {(.name): .version}] | add == {"matt-skills": $matt, "pstack": $pstack}' \
  "$marketplace/.claude-plugin/marketplace.json" >/dev/null || fail 'marketplace entry versions do not match their pins'
grep -Fqx 'model: "overlay-model"' "$marketplace/plugins/matt-skills/skills/shared/SKILL.md" || fail 'private frontmatter overlay was not applied'
grep -Fqx 'effortLevel: "high"' "$marketplace/plugins/matt-skills/skills/shared/SKILL.md" || fail 'additional frontmatter patch was not applied'
grep -Fqx 'model: "pstack-overlay"' "$marketplace/plugins/pstack/skills/unique-pstack/SKILL.md" || fail 'pstack frontmatter overlay was not applied'
grep -Fqx 'first-pin' "$marketplace/plugins/matt-skills/skills/shared/SKILL.md" || fail 'source skill body was not copied'
! grep -Fq 'overlay-model' "$engine_live/.agents/skills/shared/SKILL.md" || fail 'Matt overlay changed the live source skill'
! grep -Fq 'pstack-overlay' "$engine_live/engine/vendor/pstack/skills/unique-pstack/SKILL.md" || fail 'pstack overlay changed the live source skill'
[[ "$(find "$private_repo" -type f -name SKILL.md | wc -l | tr -d ' ')" == 0 ]] || fail 'shared skills were copied into the private repo'
grep -Fq 'plugin marketplace update zenoforge-shared' "$ZF_CLAUDE_LOG" || fail 'Claude marketplace cache was not refreshed'
grep -Fq 'plugin update matt-skills@zenoforge-shared' "$ZF_CLAUDE_LOG" || fail 'Matt plugin cache was not refreshed'
grep -Fq 'plugin update pstack@zenoforge-shared' "$ZF_CLAUDE_LOG" || fail 'pstack plugin cache was not refreshed'
! grep -Fq 'plugin install ' "$ZF_CLAUDE_LOG" || fail 'the tool changed plugin installation state'

snapshot="$test_root/snapshot"
private_snapshot="$test_root/private-snapshot"
link_snapshot="$test_root/links-before"
cp -a "$marketplace" "$snapshot"
cp -a "$private_repo" "$private_snapshot"
ls -id "$CLAUDE_CONFIG_DIR/skills/shared" "$CODEX_HOME/skills/unique-pstack" "$CLAUDE_CONFIG_DIR/skills/ub-mode" > "$link_snapshot"
bash "$engine_live/tools/sync-downstream-skills.sh" --overlay-dir "$overlay_dir" >/dev/null
diff -qr "$snapshot" "$marketplace" >/dev/null || fail 'a second run changed marketplace output'
diff -qr "$private_snapshot" "$private_repo" >/dev/null || fail 'a second run changed the private overlay directory'
ls -id "$CLAUDE_CONFIG_DIR/skills/shared" "$CODEX_HOME/skills/unique-pstack" "$CLAUDE_CONFIG_DIR/skills/ub-mode" > "$test_root/links-after"
diff -q "$link_snapshot" "$test_root/links-after" >/dev/null || fail 'a second run replaced skill links'

ln -sfn "$release_two" "$engine_live"
bash "$engine_live/tools/sync-downstream-skills.sh" --overlay-dir "$overlay_dir" >/dev/null
[[ "$(jq -r '.version' "$marketplace/plugins/matt-skills/.claude-plugin/plugin.json")" == "$matt_two" ]] || fail 'Matt plugin did not follow the next pin'
[[ "$(jq -r '.version' "$marketplace/plugins/pstack/.claude-plugin/plugin.json")" == "$pstack_two" ]] || fail 'pstack plugin did not follow the next pin'
jq -e --arg matt "$matt_two" --arg pstack "$pstack_two" '[.plugins[] | {(.name): .version}] | add == {"matt-skills": $matt, "pstack": $pstack}' \
  "$marketplace/.claude-plugin/marketplace.json" >/dev/null || fail 'marketplace entries did not follow the next pin'
grep -Fqx 'second-pin' "$marketplace/plugins/matt-skills/skills/shared/SKILL.md" || fail 'plugin contents did not follow the next pin'
[[ "$(tail -n 1 "$CLAUDE_CONFIG_DIR/skills/shared/SKILL.md")" == second-pin ]] || fail 'skill links did not follow the live release'
[[ ! -L "$CODEX_HOME/skills/removed" ]] || fail 'a removed pin skill left a dangling link'

echo 'sync-downstream-skills.test.sh: PASS'
