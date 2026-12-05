#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fail() { echo "sync-downstream-skills.test.sh: $*" >&2; exit 1; }

source_repo="$test_env_root/source"
consumer="$test_env_root/consumer"
mkdir -p "$source_repo/tools" "$source_repo/.agents/skills/alpha/nested" "$source_repo/.agents/skills/beta" \
  "$consumer/.agents/skills/alpha" "$consumer/.agents/skills/other"
cp "$SCRIPT_DIR/../tools/sync-downstream-skills.sh" "$source_repo/tools/"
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
