#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
HERE="$engine_dir/engine/mac-autopilot"
source "$engine_dir/engine/mac-autopilot/scheduler.d/core.sh"
source "$engine_dir/engine/mac-autopilot/scheduler.d/locks-views.sh"

fail() { echo "feature-map-maintain.test.sh: $*" >&2; exit 1; }
fixture="$test_env_root/feature-map-maintain"
repo="$fixture/repo"
export ZF_REPO_DIR="$repo" ZF_CONFIG_ROOT="$repo/.zenoforge" ZF_ENGINE_DIR="$engine_dir/engine"
mkdir -p "$repo/.agents/skills/feature-map-check/features" "$repo/.zenoforge/state"
printf '# Verify feature map\n' > "$repo/.agents/skills/feature-map-check/SKILL.md"
cat > "$repo/.agents/skills/feature-map-check/features/README.md" <<'EOF'
# Feature map

- [Chat](chat.md)
- [Admin](admin.md)
- [Ontology](ontology.md)
EOF
printf '# Chat\n' > "$repo/.agents/skills/feature-map-check/features/chat.md"
printf '# Admin\n' > "$repo/.agents/skills/feature-map-check/features/admin.md"
printf '# Ontology\n' > "$repo/.agents/skills/feature-map-check/features/ontology.md"

node - "$repo/.zenoforge/state/feature-map.json" <<'NODE'
const fs = require('node:fs');
const ids = [
  'dispatch-sheet', 'dispatch-sheet-stated-warehouse', 'received-order',
  'pending-confirmation-reminder', 'settle-price', 'dispatch-freetext',
  'dispatch-edit', 'cash-receipt', 'transfer', 'photo-entry', 'q-inventory',
  'q-receivable', 'proactive-daily-skip', 'q-daily-sheet', 'q-loss-rate',
  'q-sales', 'personal-wechat-web-fallback', 'personal-wechat-ambiguous-web-fallback',
  'a2a-roundtrip', 'personal-daily-dashboard', 'page-chat', 'page-admin', 'page-ontology',
];
const features = Object.fromEntries(ids.map((id) => [id, {
  path: id === 'page-admin' ? '/admin' : id === 'page-ontology' ? '/admin/ontology' : '/chat/',
  selector: id === 'page-admin' ? 'body' : id === 'page-ontology' ? 'button,[role=tab],a' : '#chat-input',
}]));
fs.writeFileSync(process.argv[2], JSON.stringify({ version: 1, features }, null, 2));
NODE
cp "$repo/.zenoforge/state/feature-map.json" "$fixture/feature-map-valid.json"

[[ "$(jq '.features | length' "$repo/.zenoforge/state/feature-map.json")" == 23 ]] \
  || fail 'fixture must cover the 23 existing VectA feature-map entries'
printf '{"feature_map":{}}\n' > "$repo/.zenoforge/night.json"
if feature_map_maintenance_target "$repo" >/dev/null; then
  fail 'feature-map maintenance ran without a configured skill directory'
else
  feature_map_target_rc=$?
  [[ "$feature_map_target_rc" == 1 ]] || fail "missing skill directory returned $feature_map_target_rc instead of 1"
fi
printf '{"feature_map":{"skill_dir":".agents/skills/feature-map-check"}}\n' > "$repo/.zenoforge/night.json"
[[ "$(feature_map_maintenance_target "$repo")" == "$repo/.agents/skills/feature-map-check/SKILL.md" ]] \
  || fail 'configured feature-map verification skill was not located under the target root'

clean="$(feature_map_selector_drift "$repo")" || fail 'clean feature map could not be read'
[[ -z "$clean" ]] || fail "clean run reported selector drift: $clean"
echo 'feature-map selector clean: none'

report="$(feature_map_drift_report "$repo")" || fail 'clean feature map drift report could not be read'
[[ "$(jq -c '{missing,extra,duplicate,selector_outlier}' <<<"$report")" == \
  '{"missing":[],"extra":[],"duplicate":[],"selector_outlier":[]}' ]] \
  || fail "clean feature map drift report was not empty: $report"

mv "$repo/.agents/skills/feature-map-check/features/chat.md" "$fixture/chat.md"
printf '# Extra\n' > "$repo/.agents/skills/feature-map-check/features/extra.md"
cat >> "$repo/.agents/skills/feature-map-check/features/README.md" <<'EOF'
- [Missing](chat.md)
- [Duplicate](admin.md)
EOF
drift_report="$(feature_map_drift_report "$repo")" || fail 'feature map drift report could not be read'
[[ "$(jq -c '{missing,extra,duplicate}' <<<"$drift_report")" == \
  '{"missing":["features/chat.md"],"extra":["features/extra.md"],"duplicate":["features/admin.md","features/chat.md"]}' ]] \
  || fail "feature map index drift was not reported in sorted lists: $drift_report"
[[ "$drift_report" != *"$repo"* && "$drift_report" != *'ZF_REPO_DIR'* ]] \
  || fail "feature map drift report exposed an environment path: $drift_report"

jq '.features["dispatch-sheet"].selector = "#injected-drift"' \
  "$repo/.zenoforge/state/feature-map.json" > "$fixture/feature-map.json"
mv "$fixture/feature-map.json" "$repo/.zenoforge/state/feature-map.json"
drift="$(feature_map_selector_drift "$repo")" || fail 'drifted feature map could not be read'
[[ "$drift" == *'path=/chat/'* && "$drift" == *'feature=dispatch-sheet'* \
  && "$drift" == *'selector=#injected-drift'* && "$drift" == *'expected=#chat-input'* ]] \
  || fail "injected selector drift was not reported: $drift"
printf '%s\n' "$drift"

report="$(feature_map_drift_report "$repo")" || fail 'selector drift report could not be read'
[[ "$(jq -r '.selector_outlier | length' <<<"$report")" == 1 ]] \
  || fail "selector outlier was not included in the structured report: $report"
[[ "$report" == *'dispatch-sheet'* && "$report" == *'#injected-drift'* ]] \
  || fail "structured selector outlier omitted feature evidence: $report"

printf '{\n' > "$repo/.zenoforge/state/feature-map.json"
if feature_map_drift_report "$repo" >/dev/null; then
  fail 'invalid feature map was accepted by the drift report'
else
  drift_report_rc=$?
  [[ "$drift_report_rc" != 0 ]] || fail 'invalid feature map returned zero'
fi
mv "$fixture/chat.md" "$repo/.agents/skills/feature-map-check/features/chat.md"
mv "$fixture/feature-map-valid.json" "$repo/.zenoforge/state/feature-map.json"
cat > "$repo/.agents/skills/feature-map-check/features/README.md" <<'EOF'
# Feature map

- [Chat](chat.md)
- [Admin](admin.md)
- [Ontology](ontology.md)
EOF
clean="$(feature_map_selector_drift "$repo")" || fail 'restored feature map could not be read'
[[ -z "$clean" ]] || fail 'restored clean feature map still reported drift'
grep -Fq 'feature_map_maintenance_schedule' "$engine_dir/engine/mac-autopilot/scheduler.d/locks-views.sh" \
  || fail 'full scheduler views do not schedule the maintenance pass'
grep -Fq '{{FEATURE_MAP_SKILL_DIR}}/SKILL.md' "$engine_dir/engine/mac-autopilot/feature-map-maintain.prompt.md" \
  || fail 'engine-side maintenance prompt does not mark its configured skill path'
if grep -Fq '.agents/skills/verify-vecta' "$engine_dir/engine/mac-autopilot/feature-map-maintain.prompt.md"; then
  fail 'engine-side maintenance prompt still uses a built-in project skill path'
fi
echo 'feature-map-maintain scheduling: wired'

schedule_runtime="$fixture/runtime"
schedule_engine="$fixture/engine"
schedule_log="$schedule_runtime/feature-map-maintain.log"
worker_done="$fixture/worker.done"
worker_scratch="$fixture/worker-scratch"
mkdir -p "$schedule_runtime" "$schedule_engine/engine/bin" "$schedule_engine/engine/mac-autopilot"
cp "$engine_dir/engine/mac-autopilot/feature-map-maintain.prompt.md" \
  "$schedule_engine/engine/mac-autopilot/feature-map-maintain.prompt.md"
cat > "$schedule_engine/engine/bin/worker" <<'EOF'
printf 'fresh worker output\n'
printf 'done\n' > "$WORKER_TEST_DONE"
EOF
chmod +x "$schedule_engine/engine/bin/worker"
export ROOT="$repo" A="$schedule_runtime" ENGINE_ROOT="$schedule_engine" \
  WORKER_SCRATCH_ROOT="$worker_scratch" WORKER_TEST_DONE="$worker_done" \
  NOW_EPOCH=2000000000 STAMP=fixture LOG="$fixture/scheduler.log" \
  ZF_FEATURE_MAP_MAINTAIN_LOG_MAX_BYTES=32

printf 'completed worker output exceeds the configured limit\n' > "$schedule_log"
printf 'older generation\n' > "$schedule_log.1"
feature_map_maintenance_schedule full
for _ in {1..50}; do [[ -e "$worker_done" ]] && break; sleep 0.1; done
[[ -e "$worker_done" ]] || fail 'scheduled feature-map worker did not finish'
generated_prompt="$schedule_runtime/feature-map-maintain.prompt.md"
grep -Fq "Use \`.agents/skills/feature-map-check/SKILL.md\` as the project-local verification skill" "$generated_prompt" \
  || fail 'generated prompt did not use the configured skill directory in its locate instructions'
grep -Fq "Only edit \`.agents/skills/feature-map-check\` and verified selector fields" "$generated_prompt" \
  || fail 'generated prompt did not use the configured skill directory in its edit-scope instructions'
if grep -Fq '{{FEATURE_MAP_SKILL_DIR}}' "$generated_prompt"; then
  fail 'generated prompt retained an unresolved skill-directory placeholder'
fi
if grep -Fq '.agents/skills/verify-vecta' "$generated_prompt"; then
  fail 'generated prompt retained the built-in project-specific skill directory'
fi
[[ "$(cat "$schedule_log.1")" == 'completed worker output exceeds the configured limit' ]] \
  || fail 'completed oversized worker output was not rotated into the single .1 generation'
[[ "$(cat "$schedule_log")" == 'fresh worker output' ]] \
  || fail 'new feature-map worker output was not written to the active log'
[[ "$(cat "$schedule_log.1")" != *'older generation'* ]] \
  || fail 'rotation retained more than one .1 generation'

printf 'active worker output exceeds the configured limit\n' > "$schedule_log"
printf 'retained previous generation\n' > "$schedule_log.1"
mkdir -p "$worker_scratch/luna/feature-map-maintain"
printf '%s\n' "$$" > "$worker_scratch/luna/feature-map-maintain/wrapper.pid"
WORKER_TEST_DONE="$fixture/active-worker-should-not-run"
export WORKER_TEST_DONE NOW_EPOCH=2000604800
feature_map_maintenance_schedule full
sleep 0.1
[[ "$(cat "$schedule_log")" == 'active worker output exceeds the configured limit' ]] \
  || fail 'an active feature-map worker log was moved or appended to'
[[ "$(cat "$schedule_log.1")" == 'retained previous generation' ]] \
  || fail 'an active feature-map worker replaced the retained log generation'
[[ ! -e "$WORKER_TEST_DONE" ]] || fail 'another feature-map worker was scheduled while one was active'
echo 'feature-map-maintain log rotation: bounded and active-worker safe'
