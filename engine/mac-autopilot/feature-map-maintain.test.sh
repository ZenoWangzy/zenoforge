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
grep -Fq '.agents/skills/verify-vecta/SKILL.md' "$engine_dir/engine/mac-autopilot/feature-map-maintain.prompt.md" \
  || fail 'engine-side maintenance prompt does not use the VectA skill path'
if grep -Fq '.cursor/skills/' "$engine_dir/engine/mac-autopilot/feature-map-maintain.prompt.md"; then
  fail 'engine-side maintenance prompt still uses Cursor skill paths'
fi
echo 'feature-map-maintain scheduling: wired'
