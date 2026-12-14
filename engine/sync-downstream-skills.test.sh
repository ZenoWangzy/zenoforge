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
  cp "$SCRIPT_DIR/../tools/sync-downstream-skills-files.sh" "$release/tools/"
  mkdir -p "$release/engine/vendor/pstack/agents"
  cat > "$release/engine/vendor/pstack/agents/poteto-agent.md" <<'EOF'
---
name: poteto-agent
model: cursor-opus-fixture
---
pstack agent fixture
EOF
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
printf '{"poteto-agent":"haiku"}\n' > "$overlay_dir/pstack/agent-models.json"

matt_one=0123456789012345678901234567890123456789
pstack_one=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
matt_two=1234567890123456789012345678901234567890
pstack_two=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
make_release "$release_one" "$matt_one" "$pstack_one" first-pin
make_release "$release_two" "$matt_two" "$pstack_two" second-pin
override_fixture="$test_root/agent-overrides/agents"
mkdir -p "$override_fixture"
cp "$release_one/engine/vendor/pstack/agents/poteto-agent.md" "$override_fixture/poteto-agent.md"
bash "$SCRIPT_DIR/../tools/sync-downstream-skills-files.sh" apply-agent-model-overrides "$override_fixture" "$overlay_dir/pstack/agent-models.json" >/dev/null
grep -Fqx 'model: haiku' "$override_fixture/poteto-agent.md" || fail 'agent override helper did not apply its map'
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
grep -Fqx 'model: haiku' "$marketplace/plugins/pstack/agents/poteto-agent.md" || fail 'poteto-agent override was not applied'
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
bash "$engine_live/tools/sync-downstream-skills.sh" >/dev/null
diff -qr "$engine_live/engine/vendor/pstack/agents" "$marketplace/plugins/pstack/agents" >/dev/null || fail 'no-map pstack agent mirror differs from the vendor tree'

stale_bin="$test_root/stale-bin"
mkdir -p "$stale_bin"
cat > "$stale_bin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ZF_CLAUDE_LOG"
if [[ "$*" == 'plugin list --json' ]]; then
  count=0
  [[ -f "$ZF_CLAUDE_LIST_COUNT_FILE" ]] && read -r count < "$ZF_CLAUDE_LIST_COUNT_FILE"
  count=$((count + 1))
  printf '%s\n' "$count" > "$ZF_CLAUDE_LIST_COUNT_FILE"
  if (( count % 2 == 1 )); then
    printf '[{"id":"matt-skills@zenoforge-shared"},{"id":"pstack@zenoforge-shared"}]\n'
  else
    printf '[{"id":"matt-skills@zenoforge-shared"},{"id":"pstack@local","version":"0.15.48"},{"id":"pstack@zenoforge-shared","version":"%s"}]\n' "$ZF_TEST_PSTACK_PIN"
  fi
fi
EOF
chmod +x "$stale_bin/claude"
export ZF_CLAUDE_LIST_COUNT_FILE="$test_root/claude-list-count"
export ZF_TEST_PSTACK_PIN="$pstack_two"
rm -f "$ZF_CLAUDE_LIST_COUNT_FILE"
if output="$(PATH="$stale_bin:$PATH" bash "$engine_live/tools/sync-downstream-skills.sh" 2>&1)"; then
  fail 'sync accepted a stale installed pstack plugin'
else
  rc=$?
fi
[[ $rc == 1 && "$output" == *'pstack@local'* && "$output" == *'0.15.48'* ]] || fail "stale pstack was not identified: $output"
[[ "$(cat "$ZF_CLAUDE_LIST_COUNT_FILE")" == 2 ]] || fail 'sync did not re-read the installed plugin list after updates'

source_repo="$test_env_root/source"
consumer="$test_env_root/consumer"
mkdir -p "$source_repo/tools" "$source_repo/.agents/skills/alpha/nested" "$source_repo/.agents/skills/beta" \
  "$consumer/.agents/skills/alpha" "$consumer/.agents/skills/other"
cp "$SCRIPT_DIR/../tools/sync-downstream-skills.sh" "$source_repo/tools/"
cp "$SCRIPT_DIR/../tools/sync-downstream-skills-files.sh" "$source_repo/tools/"
printf 'alpha pinned\n' > "$source_repo/.agents/skills/alpha/SKILL.md"
printf 'nested pinned\n' > "$source_repo/.agents/skills/alpha/nested/guide.md"
printf 'beta pinned\n' > "$source_repo/.agents/skills/beta/SKILL.md"
printf 'MIT\n' > "$source_repo/.agents/skills/LICENSE-mattpocock-skills"
jq -n '{files:["alpha/SKILL.md","alpha/nested/guide.md","beta/SKILL.md","LICENSE-mattpocock-skills"]}' \
  > "$source_repo/.agents/matt-skills.manifest.json"
git -C "$consumer" init -q
printf 'alpha stale\n' > "$consumer/.agents/skills/alpha/SKILL.md"
printf 'local alpha\n' > "$consumer/.agents/skills/alpha/local.md"
printf 'local other\n' > "$consumer/.agents/skills/other/SKILL.md"
printf 'unrelated\n' > "$consumer/README.md"

bash "$source_repo/tools/sync-downstream-skills.sh" sync "$consumer" > /dev/null
for path in alpha/SKILL.md alpha/nested/guide.md beta/SKILL.md LICENSE-mattpocock-skills; do
  cmp "$source_repo/.agents/skills/$path" "$consumer/.agents/skills/$path" || fail "pinned file did not sync: $path"
done
[[ "$(cat "$consumer/.agents/skills/alpha/local.md")" == 'local alpha' ]] || fail 'local file under a pinned skill changed'
[[ "$(cat "$consumer/.agents/skills/other/SKILL.md")" == 'local other' ]] || fail 'unlisted skill changed'
[[ "$(cat "$consumer/README.md")" == unrelated ]] || fail 'unrelated root file changed'
bash "$source_repo/tools/sync-downstream-skills.sh" check "$consumer" > /dev/null

printf 'alpha edited\n' > "$consumer/.agents/skills/alpha/SKILL.md"
if output="$(bash "$source_repo/tools/sync-downstream-skills.sh" check "$consumer" 2>&1)"; then
  fail 'check accepted a modified pinned file'
else
  rc=$?
fi
[[ $rc == 1 && "$output" == *'drift: modified alpha/SKILL.md'* ]] || fail "modified drift was not reported: $output"
bash "$source_repo/tools/sync-downstream-skills.sh" sync "$consumer" > /dev/null

mv "$consumer/.agents/skills/beta/SKILL.md" "$test_env_root/missing-pinned-file"
if output="$(bash "$source_repo/tools/sync-downstream-skills.sh" check "$consumer" 2>&1)"; then
  fail 'check accepted a missing pinned file'
else
  rc=$?
fi
[[ $rc == 1 && "$output" == *'drift: missing beta/SKILL.md'* ]] || fail "missing drift was not reported: $output"

printf 'outside\n' > "$test_env_root/outside-file"
ln -s "$test_env_root/outside-file" "$consumer/.agents/skills/beta/SKILL.md"
if bash "$source_repo/tools/sync-downstream-skills.sh" sync "$consumer" > /dev/null 2>&1; then
  fail 'sync followed a symlinked pinned destination'
fi
[[ "$(cat "$test_env_root/outside-file")" == outside ]] || fail 'sync changed a file outside the pinned destination'

echo 'sync-downstream-skills.test.sh: PASS'
