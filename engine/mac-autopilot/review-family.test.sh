#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/../test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/review-family"
sup="$fixture/supervisor"
autopi="$sup/autopi"
mkdir -p "$autopi/alerts" "$fixture/repo/.zenoforge/mac-autopilot" "$fixture/zcode" "$test_env_bin"
cp "$script_dir/config.template.json" "$autopi/config.json"
cp "$repo_root/engine/model-policy.default.json" "$fixture/model-policy.json"
export MODEL_POLICY_DEFAULT="$fixture/model-policy-default.json"
jq '.allow_roles.sonnet += ["review_fallback"]' "$repo_root/engine/model-policy.default.json" > "$MODEL_POLICY_DEFAULT"
export MODEL_POLICY_FILE="$fixture/model-policy.json"
export ZCODE_PROVIDER_CONFIG_FILE="$fixture/zcode/provider_config.json"
export ZF_REPO_DIR="$repo_root" ZF_ENGINE_DIR="$repo_root/engine"
export MAC_AUTOPILOT_ROOT="$repo_root" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$autopi"
export REQUIRED_PR_CHECKS_FILE="$fixture/repo/.zenoforge/mac-autopilot/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
printf '%s\n' '{"units":[]}' > "$autopi/units.json"
printf '%s\n' '{"workers":[]}' > "$autopi/workers.json"
printf '%s\n' '{"zcode":0,"claude":0,"codex":0}' > "$autopi/cooldown.json"
touch "$AGENT_HOME/codex-probe-passed"
export ZCODE_QUOTA_SNAPSHOT_FILE="$fixture/zc-quota.json"
glm_quota() { jq -n --argjson read_at "$(( $(date +%s) - ${2:-0} ))" --argjson pct "$1" '{freshness:"fresh",read_at:$read_at,max_age_seconds:900,five_h_pct:$pct,week_pct:1,cap_5h:60,cap_week:100}' > "$ZCODE_QUOTA_SNAPSHOT_FILE"; }
glm_quota 0
jq -n '{config:{defaultModelSelection:{modelId:"GLM-5.3"}}}' > "$ZCODE_PROVIDER_CONFIG_FILE"
cat > "$test_env_bin/zcode" <<'SH'
#!/usr/bin/env bash
echo 'review output'
SH
cat > "$test_env_bin/claude" <<'SH'
#!/usr/bin/env bash
echo 'review output'
SH
cat > "$test_env_bin/codex" <<'SH'
#!/usr/bin/env bash
echo 'review output'
SH
chmod +x "$test_env_bin/zcode" "$test_env_bin/claude" "$test_env_bin/codex"

AUTOPI_TEST_LIBRARY_ONLY=true source "$script_dir/scheduler.sh"
SCHED_LOCK_HELD=true
unset AUTOPI_TEST_LIBRARY_ONLY

fail() { echo "review-family.test.sh: $*" >&2; exit 1; }
python3 -B "$script_dir/../lib.d/codex-credit-log.test.py" || fail 'credit log retention failed'
set_config() { jq "$1" "$script_dir/config.template.json" > "$autopi/config.json"; CFG="$(cat "$autopi/config.json")"; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=(); }
set_policy() { jq "$1" "$repo_root/engine/model-policy.default.json" > "$MODEL_POLICY_FILE"; }
set_review_scope() {
  printf '{"quota_marker_scope":{"%s":{"review":"%s"}}}\n' "$1" "$2" > "$AGENT_HOME/model-routing.json"
  CFG="$(jq -c --arg file "$AGENT_HOME/model-routing.json" '.models.routing_file = $file' <<<"$CFG")"
}
unit_for() {
  local id="$1" author="$2"
  jq -cn --arg id "$id" --arg author "$author" \
    '{id:$id,issue:9001,pr:9001,stage:"review-pending",implement_identity:$author,history:[]}'
}
write_units() { printf '%s\n' "$1" > "$UNITS"; }
write_workers() { printf '%s\n' "$1" > "$WORKERS"; }
DISPATCH_COUNT=0
DISPATCH_MODEL=""
DISPATCH_EFFORT=""
dispatch_if_room() {
  DISPATCH_COUNT=$((DISPATCH_COUNT + 1))
  DISPATCH_MODEL="$6"
  DISPATCH_EFFORT="$7"
  return 0
}
dispatch_selected_review() {
  local unit_json="$1" id
  id="$(jqf -r '.id' <<<"$unit_json")"
  pick_review_for_unit "$unit_json" || return 75
  dispatch_if_room "$id" review review review.log review.md "$PICK_MODEL" "$PICK_EFFORT" prompt "" "$ROOT" "" "" "$unit_json"
}
if [[ "${1:-}" == --plant-old ]]; then
  review_model_for_implementer() { printf '%s\n' "$2"; }
  set_config '.models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["gpt-6-luna","max"] | .models.review_fallback=null'
  set_policy '.'
  unit_json="$(unit_for planted-old 'codex:gpt-6-luna:max')"
  write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
  write_workers '{"workers":[]}'
  if dispatch_selected_review "$unit_json"; then
    echo "FAIL planted pre-fix helper dispatched same-family reviewer=$DISPATCH_MODEL"
    exit 1
  fi
  echo 'unexpected-pass: planted pre-fix helper was not caught'
  exit 0
fi
set_cooldowns() {
  local zcode_until="$1" claude_until="$2"
  jq -cn --argjson zcode "$zcode_until" --argjson claude "$claude_until" '{zcode:$zcode,claude:$claude,codex:0}' > "$COOLDOWN"
}

set_config '.models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["claude-haiku-5-5","high"] | .models.review_fallback=["claude-sonnet-4-5","high"]'
set_policy '.allow_roles.sonnet=["hand-claude","review_fallback"]'
unit_json="$(unit_for codex-author 'codex:gpt-6-luna:max')"
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{workers:[]}'
DISPATCH_COUNT=0
dispatch_selected_review "$unit_json" || fail 'Luna-authored review did not dispatch'
[[ "$DISPATCH_MODEL:$DISPATCH_EFFORT" == 'claude-haiku-5-5:high' ]] || fail "Luna-authored review selected $DISPATCH_MODEL:$DISPATCH_EFFORT"
[[ "$(provider_of "$DISPATCH_MODEL")" == claude ]] || fail 'Haiku review did not resolve to the Claude backend'
grep -Fq 'pick_review_for_unit "$u" || { dispatch_skip reviewer-wait; continue; }' "$script_dir/scheduler.d/dispatch-queue.sh" || fail 'review/rereview dispatch path bypasses family selection'
grep -Fq 'pick_review_for_unit "$u" || continue' "$script_dir/scheduler.d/health-release.sh" || fail 'new PR review dispatch path bypasses family selection'

# A GLM-authored repair worker is read from the worker ledger and its review runs on Luna.
unit_json='{"id":"glm-author","issue":9002,"pr":9002,"stage":"rereview-pending","history":[]}'
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{"workers":[{"unit":"glm-author","type":"repair","provider":"zcode","model":"GLM-5.3","effort":"max","started":"2026-11-03T01:00:00Z","harvested":true}]}'
dispatch_selected_review "$unit_json" || fail 'GLM-authored rereview did not dispatch'
[[ "$DISPATCH_MODEL:$DISPATCH_EFFORT" == 'gpt-6-luna:max' ]] || fail "GLM-authored review selected $DISPATCH_MODEL:$DISPATCH_EFFORT"
[[ "$(provider_of "$DISPATCH_MODEL")" == codex ]] || fail 'Luna review did not resolve to Codex'

(
  set_config '.models.review=["gpt-6.1-terra","max"] | .models.review_cross=["GLM-5.3","max"] | .models.review_fallback=null'
  set_policy '.'
  unit_json="$(unit_for forbidden-review 'zcode:GLM-5.3:max')"
  write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
  write_workers '{"workers":[]}'
  if CODEX_MODEL=gpt-6-luna pick_review_for_unit "$unit_json"; then
    fail 'a forbidden configured reviewer bypassed the model policy'
  fi
)

# A Claude-authored head (hand-claude implement) is reviewed by a different family, never by Claude.
set_config '.models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["claude-haiku-5-5","high"] | .models.review_fallback=["claude-sonnet-5-5","high"]'
set_policy '.allow_roles.sonnet=["hand-claude","review_fallback"]'
set_cooldowns 0 0
unit_json="$(unit_for claude-author 'claude:claude-sonnet-5-5:high')"
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{workers:[]}'
dispatch_selected_review "$unit_json" || fail 'Claude-authored review did not dispatch'
[[ "$DISPATCH_MODEL:$DISPATCH_EFFORT" == 'gpt-6-luna:max' ]] || fail "Claude-authored review selected $DISPATCH_MODEL:$DISPATCH_EFFORT"
# A PR with no worker record: Co-Authored-By on all its commits names the author, and without that it waits.
outside_pr='{"id":"pr-901","pr":901,"stage":"review-pending"}'
write_units "$(jq -cn --argjson unit "$outside_pr" '{units:[$unit]}')"
HEAD_BODY=""
gh() { case "$*" in *messageBody*) printf '%s\n' "$HEAD_BODY" ;; *) printf '%s\n' "$ALL_COMMITS_CLAUDE" ;; esac; }
ALL_COMMITS_CLAUDE=true
dispatch_selected_review "$outside_pr" || fail 'a Claude-authored PR from outside the pipeline never reached a reviewer'
[[ "$DISPATCH_MODEL:$DISPATCH_EFFORT" == 'gpt-6-luna:max' ]] || fail "outside PR review selected $DISPATCH_MODEL:$DISPATCH_EFFORT"
# An orphan PR whose head has no Co-Authored-By trailer has an unknown author: the fallback reviewer takes it and the fallback is logged.
ALL_COMMITS_CLAUDE=false
: > "$LOG"
dispatch_selected_review "$outside_pr" || fail 'an orphan PR with no author trailer never got the fallback reviewer'
[[ "$DISPATCH_MODEL:$DISPATCH_EFFORT" == 'claude-sonnet-5-5:high' ]] || fail "orphan PR without trailer selected $DISPATCH_MODEL:$DISPATCH_EFFORT"
grep -Fq 'review-family fallback unit=pr-901 author=unknown reviewer=claude-sonnet-5-5 reason=author-unknown' "$LOG" || fail 'orphan fallback line was not logged'
# An orphan PR whose head Co-Authored-By names Claude has a known author: a non-Claude reviewer is picked.
outside_trailer='{"id":"pr-902","pr":902,"stage":"review-pending"}'
write_units "$(jq -cn --argjson unit "$outside_trailer" '{units:[$unit]}')"
HEAD_BODY=$'Fix the outage\n\nCo-Authored-By: Claude Haiku 5.5 <noreply@anthropic.com>'
dispatch_selected_review "$outside_trailer" || fail 'an orphan PR whose head trailer names Claude never reached a reviewer'
[[ "$DISPATCH_MODEL:$DISPATCH_EFFORT" == 'gpt-6-luna:max' ]] || fail "orphan PR with Claude trailer selected $DISPATCH_MODEL:$DISPATCH_EFFORT"
HEAD_BODY=""
unset -f gh
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
dispatch_selected_review "$unit_json" || fail 'Claude-authored review did not fall back to the Codex family'
[[ "$(provider_of "$DISPATCH_MODEL")" == codex ]] || fail "Claude-authored review fell back to $DISPATCH_MODEL, not Codex"

# A same-family reviewer setting is logged and never dispatched.
set_config '.models.implement_share={"codex":100,"claude":0,"zcode":0} | .models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["gpt-6.1-terra","high"] | .models.review_fallback=null'
set_policy '.'
set_cooldowns 0 0
if pick_implementer '{"issue":9000,"labels":[]}'; then fail 'cross-family-required config selected a Codex implementer without another family reviewer'; fi
unit_json="$(unit_for same-family 'codex:gpt-6-luna:max')"
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{workers:[]}'
before_dispatch="$DISPATCH_COUNT"
if dispatch_selected_review "$unit_json"; then fail 'same-family configuration dispatched'; fi
[[ "$DISPATCH_COUNT" == "$before_dispatch" ]] || fail 'same-family configuration reached dispatch_if_room'
grep -Fq 'review-family refused unit=same-family author=codex reviewer=codex reason=same-family-or-unknown' "$LOG" || fail 'same-family refusal was not logged'

set_config '.models.require_cross_family_review=false | .models.implement_share={"codex":100,"claude":0,"zcode":0} | .models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["gpt-6.1-terra","high"] | .models.review_fallback=null'
set_policy '.'
set_cooldowns 0 0
pick_implementer '{"issue":9001,"labels":[]}' || fail 'Codex-only configuration rejected a same-family reviewer'
[[ "$PICK_PROVIDER:$PICK_MODEL:$PICK_EFFORT" == 'codex:gpt-6-luna:max' ]] || fail "Codex-only config selected $PICK_PROVIDER:$PICK_MODEL:$PICK_EFFORT"
unit_json="$(unit_for luna-terra "$PICK_PROVIDER:$PICK_MODEL:$PICK_EFFORT")"
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{"workers":[]}'
dispatch_selected_review "$unit_json" || fail 'Terra High did not dispatch for the opted-in Luna author'
[[ "$DISPATCH_MODEL:$DISPATCH_EFFORT" == 'gpt-6.1-terra:high' ]] || fail "opted-in Luna review selected $DISPATCH_MODEL:$DISPATCH_EFFORT"
dispatch_model_allowed gpt-6.1-terra review codex false "$unit_json" high || fail 'dispatch policy rejected the opted-in Terra reviewer'
review_family_verdict "$unit_json" 'codex:gpt-6.1-terra:high' READY || fail 'the opted-in independent Terra READY was discarded'
[[ "$(jqf -r '.units[0].reviewer_identity' "$UNITS")" == 'codex:gpt-6.1-terra:high' ]] || fail 'the approved reviewer identity was not retained for merge validation'
review_ready="$(jq -c '.stage="ready-to-merge" | .approved_sha="0123456789abcdef0123456789abcdef01234567" | .history=[{"stage":"review-approve"}]' <<<"$(jq -c '.units[0]' "$UNITS")")"
review_family_merge_gate "$review_ready" || fail 'the independent Terra approval failed merge validation'
if review_family_verdict "$unit_json" 'codex:gpt-6.1-terra:medium' READY; then fail 'an unconfigured reviewer effort was accepted'; fi
review_ready="$(jq -c '.reviewer_identity=null | .history=[{"stage":"review-approve","final_fix":true}]' <<<"$review_ready")"
review_family_merge_gate "$review_ready" || fail 'the approved reviewer final fix was sent back for review'

(
  routing_configured() { return 0; }
  routing_implement_family_order() { printf 'codex\n'; }
  routing_review_candidates() { :; }
  set_config '.models.require_cross_family_review=false | .models.implement_share={"codex":100,"claude":0,"zcode":0} | .models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["gpt-6.1-terra","high"] | .models.review_fallback=null'
  set_policy '.'
  set_cooldowns 0 0
  pick_implementer '{"issue":9002,"labels":[]}' || fail 'routed Codex-only configuration rejected a same-family reviewer'
  [[ "$PICK_PROVIDER:$PICK_MODEL:$PICK_EFFORT" == 'codex:gpt-6-luna:max' ]] || fail 'routed Codex-only config selected a different implementer'
  unit_json="$(unit_for routed-luna-terra "$PICK_PROVIDER:$PICK_MODEL:$PICK_EFFORT")"
  write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
  write_workers '{"workers":[]}'
  dispatch_selected_review "$unit_json" || fail 'routed same-family candidate was filtered from review selection'
  [[ "$DISPATCH_MODEL:$DISPATCH_EFFORT" == 'gpt-6.1-terra:high' ]] || fail 'routed same-family review selected a different candidate'
) || fail 'same-family review failed under configured routing'

set_config '.models.require_cross_family_review=false | .models.implement_share={"codex":0,"claude":100,"zcode":0} | .models.review=["claude-haiku-5-5","high"] | .models.review_cross=["claude-sonnet-4-6","high"] | .models.review_fallback=null'
set_policy '.'
set_cooldowns 0 0
pick_implementer '{"issue":9003,"labels":[]}' || fail 'Claude-only configuration rejected a same-family reviewer'
[[ "$PICK_PROVIDER:$PICK_MODEL:$PICK_EFFORT" == 'claude:claude-haiku-5-5:high' ]] || fail "Claude-only config selected $PICK_PROVIDER:$PICK_MODEL:$PICK_EFFORT"
unit_json="$(unit_for haiku-sonnet "$PICK_PROVIDER:$PICK_MODEL:$PICK_EFFORT")"
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{"workers":[]}'
dispatch_selected_review "$unit_json" || fail 'Sonnet did not dispatch for the opted-in Haiku author'
[[ "$DISPATCH_MODEL:$DISPATCH_EFFORT" == 'claude-sonnet-4-6:high' ]] || fail "Claude-only config selected $DISPATCH_MODEL:$DISPATCH_EFFORT"
dispatch_model_allowed "$DISPATCH_MODEL" review claude false "$unit_json" "$DISPATCH_EFFORT" || fail 'dispatch policy rejected the opted-in Sonnet reviewer'
review_family_verdict "$unit_json" "claude:$DISPATCH_MODEL:$DISPATCH_EFFORT" READY || fail 'the opted-in Sonnet READY was discarded'
[[ "$(jqf -r '.units[0].reviewer_identity' "$UNITS")" == "claude:$DISPATCH_MODEL:$DISPATCH_EFFORT" ]] || fail 'the Sonnet reviewer identity was not retained for merge validation'
review_ready="$(jq -c '.stage="ready-to-merge" | .approved_sha="0123456789abcdef0123456789abcdef01234567" | .history=[{"stage":"review-approve"}]' <<<"$(jq -c '.units[0]' "$UNITS")")"
review_family_merge_gate "$review_ready" || fail 'the independent Sonnet approval failed merge validation'
if review_family_verdict "$(unit_for unknown '')" 'claude:claude-sonnet-4-6:high' READY; then fail 'unknown author passed independent review'; fi

set_policy '.allow_roles.terra -= ["unit-review-same-family"]'
set_config '.models.require_cross_family_review=false | .models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["gpt-6.1-terra","high"] | .models.review_fallback=null'
unit_json="$(unit_for disabled-terra 'codex:gpt-6-luna:max')"
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{"workers":[]}'
if dispatch_selected_review "$unit_json"; then fail 'a disabled same-family reviewer was dispatched'; fi
if review_family_verdict "$unit_json" 'codex:gpt-6.1-terra:high' READY; then fail 'a disabled same-family reviewer READY was accepted'; fi

set_policy '.'
set_config '.models.require_cross_family_review=false | .models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["gpt-6.1-terra","medium"] | .models.review_fallback=null'
unit_json="$(unit_for terra-medium 'codex:gpt-6-luna:max')"
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{"workers":[]}'
dispatch_selected_review "$unit_json" || fail 'configured Terra Medium candidate was refused'
[[ "$DISPATCH_MODEL:$DISPATCH_EFFORT" == 'gpt-6.1-terra:medium' ]] || fail 'the configured review effort was not preserved'
review_family_verdict "$unit_json" 'codex:gpt-6.1-terra:medium' READY || fail 'the configured Terra Medium READY was discarded'

unit_json="$(unit_for luna-self-review 'codex:gpt-6-luna:max')"
review_ready="$(jq -c '.stage="ready-to-merge" | .approved_sha="0123456789abcdef0123456789abcdef01234567" | .reviewer_identity="codex:gpt-6-luna:high" | .history=[{"stage":"review-approve"}]' <<<"$unit_json")"
write_units "$(jq -cn --argjson unit "$review_ready" '{units:[$unit]}')"
if review_family_merge_gate "$review_ready"; then fail 'same-model review passed the merge gate'; fi
[[ "$(jqf -r '.units[0].stage' "$UNITS")" == review-pending \
    && "$(jqf -r '.units[0].approved_sha // "none"' "$UNITS")" == none ]] || fail 'the merge gate did not clear same-model approval'

review_ready="$(jq -c '.stage="ready-to-merge" | .approved_sha="0123456789abcdef0123456789abcdef01234567" | .history=[{"stage":"review-approve"}]' <<<"$unit_json")"
write_units "$(jq -cn --argjson unit "$review_ready" '{units:[$unit]}')"
if review_family_merge_gate "$review_ready"; then fail 'approval without reviewer identity passed the merge gate'; fi
[[ "$(jqf -r '.units[0].stage' "$UNITS")" == review-pending ]] || fail 'missing reviewer identity did not return the unit to review'

unit_json="$(unit_for luna-self-review 'codex:gpt-6-luna:max')"
unit_json="$(jq -c '.issue=91119' <<<"$unit_json")"
set_config '.models.require_cross_family_review=false | .models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["gpt-6-luna","high"] | .models.review_fallback=null'
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{"workers":[]}'
before_dispatch="$DISPATCH_COUNT"
if dispatch_selected_review "$unit_json"; then fail 'the same Luna model reviewed itself at a different effort'; fi
[[ "$DISPATCH_COUNT" == "$before_dispatch" ]] || fail 'self-review reached dispatch_if_room'
if dispatch_model_allowed gpt-6-luna review codex false "$unit_json" high; then fail 'Luna fallback reached the review worker for a Luna author'; fi
if review_family_verdict "$unit_json" 'codex:gpt-6-luna:high' READY; then fail 'the same Luna model READY passed at a different effort'; fi
[[ "$(jqf -r '.units[0].stage' "$UNITS")" == review-pending ]] || fail 'self-review did not return to review-pending'

set_config '.models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["GLM-5.3","max"] | .models.review_fallback=["claude-haiku-5-5","high"]'
set_policy '.'
unit_json="$(unit_for glm-policy-haiku 'codex:gpt-6-luna:max')"
unit_json="$(jq '.issue=91117' <<<"$unit_json")"
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{workers:[]}'
dispatch_selected_review "$unit_json" || fail 'Haiku fallback did not dispatch when GLM was refused by policy'
[[ "$DISPATCH_MODEL:$DISPATCH_EFFORT" == 'claude-haiku-5-5:high' ]] || fail "GLM policy refusal selected $DISPATCH_MODEL:$DISPATCH_EFFORT instead of Haiku"
grep -Fq 'review-family fallback unit=glm-policy-haiku author=codex reviewer=claude-haiku-5-5 reason=policy refused' "$LOG" || fail 'Haiku fallback line did not record the GLM policy refusal'
fallback_state="$AGENT_HOME/state/91117.json"
jq -e '.review_provider_fallback_history[-1].used == "claude:claude-haiku-5-5:high"
  and .review_provider_fallback_history[-1].reason == "policy refused"' "$fallback_state" >/dev/null \
  || fail 'Haiku fallback was missing from the issue fallback history'

# The posted report identifies a reviewer using the implementer's provider.
same_provider_unit="$(unit_for same-provider-review 'codex:gpt-6-luna:max')"
same_provider_unit="$(jq '.issue=91118' <<<"$same_provider_unit")"
write_units "$(jq -cn --argjson unit "$same_provider_unit" '{units:[$unit]}')"
same_provider_report="$sup/same-provider-review.md"
printf 'VERDICT: READY\n' > "$same_provider_report"
review_report_harvest "$same_provider_report" same-provider-review '{"provider":"codex","model":"gpt-6-luna"}'
grep -Fq "Reviewer shares the implementer's provider: codex." "$same_provider_report" \
  || fail 'same-provider review was not identified in the posted report'
cross_provider_report="$sup/cross-provider-review.md"
printf 'VERDICT: READY\n' > "$cross_provider_report"
review_report_harvest "$cross_provider_report" same-provider-review '{"provider":"claude","model":"claude-sonnet-5-5"}'
if grep -Fq "Reviewer shares the implementer's provider:" "$cross_provider_report"; then
  fail 'cross-provider review was incorrectly identified as same-provider'
fi

PYTHONPATH="$repo_root/engine/mac-autopilot" python3 - <<'PY' || fail 'same-provider daily health counter is wrong'
import datetime as dt
import node_health
import worker_cost

now = dt.datetime(2026, 11, 19, 12, tzinfo=dt.timezone.utc)
units = [
    {"id": "codex-author", "pr": 101, "implement_identity": "codex:gpt-6-luna:max"},
    {"id": "claude-author", "implement_identity": "claude:claude-sonnet-5-5:high"},
]
rows = [
    {"unit": "codex-author", "phase": "review", "start": now - dt.timedelta(hours=1), "provider": "codex"},
    {"unit": "codex-author", "phase": "rereview", "start": now - dt.timedelta(hours=23), "provider": "codex"},
    {"unit": "101", "phase": "review", "start": now - dt.timedelta(hours=12), "provider": "codex"},
    {"unit": "codex-author", "phase": "review", "start": now - dt.timedelta(hours=1), "provider": "claude"},
    {"unit": "codex-author", "phase": "review", "start": now - dt.timedelta(hours=25), "provider": "codex"},
    {"unit": "claude-author", "phase": "review", "start": now - dt.timedelta(hours=1), "provider": "claude"},
]
assert worker_cost.same_provider_reviews_per_day(rows, units, now) == 4
assert "review.same_provider_per_day" in node_health.CRITERIA
assert node_health.MEANING["review.same_provider_per_day"]
assert node_health.SOURCE["review.same_provider_per_day"]
PY

set_cooldowns 0 "$((NOW_EPOCH + 1800))"
set_config '.models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["GLM-5.3","max"] | .models.review_fallback=["claude-haiku-5-5","high"]'
set_policy '.'
TICK_REVIEW_WAITS=""
: > "$LOG"
unit_json="$(unit_for both-held 'codex:gpt-6-luna:max')"
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{workers:[]}'
before_dispatch="$DISPATCH_COUNT"
if dispatch_selected_review "$unit_json"; then fail 'review dispatched while the Haiku reviewer was held'; fi
grep -Fq 'detail=no-cross-reviewer:policy-refused,claude-hold' "$LOG" \
  || fail 'held review did not record policy refusal and Claude wait reasons'
unit_json="$(jq -c '.units[0]' "$UNITS")"
if dispatch_selected_review "$unit_json"; then fail 'review escaped its wait state on the next attempt'; fi
[[ "$DISPATCH_COUNT" == "$before_dispatch" ]] || fail 'held review reached dispatch_if_room'
[[ "$(jq -r '.units[0].stage' "$UNITS")" == rereview-pending || "$(jq -r '.units[0].stage' "$UNITS")" == review-pending ]] || fail 'held review left its pending stage'
[[ "$(grep -Fc 'review-family wait unit=both-held ' "$LOG")" == 1 ]] || fail 'wait alert was not deduplicated to one line'
grep -Fq 'review-family wait unit=' "$script_dir/bell.sh" && grep -Fq 'sched-review-family-wait' "$script_dir/bell.sh" || fail 'wait alert is not wired to bell incident intake'

# A Luna-authored unit never falls back to Terra, which is both Codex-family and policy-forbidden.
set_config '.models.review=["gpt-6-luna","max","fast"] | .models.review_cross=["GLM-5.3","max"] | .models.review_fallback=["gpt-6.1-terra","high"]'
set_policy '.'
set_cooldowns "$((NOW_EPOCH + 1800))" 0
unit_json="$(unit_for luna-no-terra 'codex:gpt-6-luna:max')"
write_units "$(jq -cn --argjson unit "$unit_json" '{units:[$unit]}')"
write_workers '{workers:[]}'
before_dispatch="$DISPATCH_COUNT"
if dispatch_selected_review "$unit_json"; then fail 'a Luna-authored unit dispatched a Terra reviewer'; fi
[[ "$DISPATCH_COUNT" == "$before_dispatch" && "$DISPATCH_MODEL" != gpt-6.1-terra ]] \
  || fail 'a Luna-authored unit reached Terra review dispatch'

# The Claude exception is limited to the fallback role and to Haiku or Sonnet; implement identity checks stay Codex-only.
set_policy '.allow_roles.sonnet=["hand-claude","review_fallback"]'
model_policy_model_allowed_for_role claude-sonnet-4-5 review_fallback || fail 'named Sonnet review role was not permitted by allow_roles'
set_policy '.allow_roles.sonnet=["hand-claude","review_fallback"] | .allow_roles.haiku=["triage-haiku","hand-claude","review_fallback","unit-review-fallback"]'
model_policy_model_allowed_for_role claude-haiku-5-5 review_fallback || fail 'a granted Haiku review role was not permitted'
set_policy '.allow_roles.sonnet=["hand-claude","review_fallback"]'
if model_policy_model_allowed_for_role claude-opus-4-5 review_fallback; then fail 'the exception allowed a Claude model above Sonnet'; fi
if model_policy_model_allowed_for_role claude-sonnet-4-5 implement; then fail 'Sonnet exception leaked into implement'; fi
if model_policy_validate_json <<<"$(jq '.allow_roles.claude=["review_fallback"]' "$MODEL_POLICY_FILE")"; then fail 'a broad Claude exception was accepted by model-policy schema'; fi
model_policy_require_stage_identity review claude:claude-sonnet-4-5:high || fail 'policy-authorized Sonnet was refused for review'
if model_policy_require_implementer_identity claude:claude-sonnet-4-5:high >/dev/null 2>&1; then fail 'Claude identity was accepted for implement'; fi
build_codex_command implement claude-sonnet-5-5 high claude-impl 'prompt' 'prompt' "$fixture/repo" claude || fail 'Claude implement command was refused'
[[ "${CODEX_COMMAND[0]}" == claude && " ${CODEX_COMMAND[*]} " == *' --output-format stream-json '* ]] || fail 'Claude implement command is not claude -p stream-json'
# The hand-claude role is the only implement grant; opus and fable stay refused for every role.
model_policy_model_allowed_for_role claude-sonnet-5-5 hand-claude || fail 'hand-claude was not permitted for Sonnet'
model_policy_model_allowed_for_role claude-haiku-5-5 hand-claude || fail 'hand-claude was not permitted for its default Haiku'
for refused in claude-opus-5-5 claude-fable-5; do
  if model_policy_model_allowed_for_role "$refused" hand-claude; then fail "$refused was permitted for hand-claude"; fi
done
if model_policy_validate_json <<<"$(jq '.roles["hand-claude"].model="claude-opus-5-5"' "$MODEL_POLICY_DEFAULT")"; then fail 'an opus hand-claude role passed the model-policy schema'; fi

set +e
planted_output="$(bash "$script_dir/review-family.test.sh" --plant-old 2>&1)"
planted_status=$?
set -e
[[ "$planted_status" == 1 ]] || fail "planted pre-fix selector exited $planted_status instead of failing"
grep -Fq 'FAIL planted pre-fix helper dispatched same-family reviewer=gpt-6-luna' <<<"$planted_output" || fail 'planted pre-fix selector did not reproduce the same-family dispatch'
printf 'PLANTED_OLD_EXIT_CODE=%s\n%s\n' "$planted_status" "$planted_output"

# Credits route: past the Codex hold only ZCode-authored review and the arbiter may run, up to a hard cap.
set_config '.models.review_cross=["claude-haiku-5-5","high"] | .models.review_fallback=null'; set_policy '.'
printf '%s\n' '{"zcode":0,"claude":0,"codex":0}' > "$COOLDOWN"
rm -f "$(_quota_marker_file zcode)" "$(_quota_marker_file claude)"
sessions="$fixture/sessions/2026/11/06"; mkdir -p "$sessions"
export CODEX_SESSIONS_DIR="$fixture/sessions"
balance() { printf '{"payload":{"rate_limits":{"credits":{"has_credits":true,"balance":"%s"}}}}\n' "$1" > "$sessions/rollout-a.jsonl"; }
printf '%s\n' "$(($(date +%s) + 3600))" > "$(_quota_marker_file codex)"
: > "$AGENT_HOME/codex-credits.log"
glm_unit="$(unit_for credit-glm zcode:GLM-5.3:max)"
codex_unit="$(unit_for credit-codex codex:gpt-6-luna:max)"
balance 29000.5
if pick_review_for_unit "$glm_unit"; then fail 'credits route must be closed without config'; fi
CODEX_CREDITS_ROLES="review arbiter"; CODEX_CREDITS_CAP=5000; CODEX_CREDITS_START_BALANCE=29582
pick_review_for_unit "$glm_unit" || fail 'a ZCode unit must get a reviewer on credits'
[[ "$PICK_PROVIDER" == codex ]] || fail "a ZCode unit was reviewed by $PICK_PROVIDER"
grep -Fq $'review\tcredit-glm\tbalance=29000.5\tspent=582' "$AGENT_HOME/codex-credits.log" || fail 'a credit-funded review must be logged per unit'
pick_review_for_unit "$codex_unit" || fail 'a Codex unit must keep its Claude Haiku reviewer'
[[ "$PICK_PROVIDER" == claude && "$PICK_MODEL" == claude-haiku-5-5 ]] || fail "a Codex unit was reviewed by $PICK_PROVIDER/$PICK_MODEL"
codex_credits_open arbiter || fail 'the arbiter must be open under the cap'
if codex_credits_open implement || codex_credits_open triage; then fail 'implement and triage must never spend credits'; fi
balance 24583
codex_credits_open arbiter || fail 'one credit under the cap must stay open'
balance 24582
if pick_review_for_unit "$glm_unit"; then fail 'spending past the cap must refuse the review'; fi
if codex_credits_open arbiter; then fail 'spending past the cap must close the arbiter'; fi
grep -Fq 'codex-credits-stop' "$AGENT_HOME/supervisor-inbox" || fail 'the stop must alert'
rm -f "$sessions/rollout-a.jsonl"
if codex_credits_open review; then fail 'an unreadable balance must close the route'; fi
rm -f "$(_quota_marker_file codex)"
pick_review_for_unit "$glm_unit" || fail 'after the reset a ZCode unit must get normal Codex'
[[ "$PICK_PROVIDER" == codex ]] || fail 'after the reset the reviewer must be Codex'
# Head's unavailable marker closes credits and reads as a Codex hold; codex-quota's exhausted marker (5h/weekly) keeps them open.
CODEX_CREDITS_ROLES="arbiter"; CODEX_CREDITS_CAP=5000; CODEX_CREDITS_START_BALANCE=29582
balance 29000.5
rm -f "$(_quota_marker_file codex)" "$AGENT_HOME/codex-unavailable-until"
printf '%s\n' "$(($(date +%s) + 3600))" > "$AGENT_HOME/codex-unavailable-until"
if codex_credits_open arbiter; then fail 'an unavailable Codex account must close credits'; fi
provider_quota_exhausted codex || fail 'an unavailable Codex account must read as a Codex hold'
rm -f "$AGENT_HOME/codex-unavailable-until"
printf '%s\n' "$(($(date +%s) + 3600))" > "$(_quota_marker_file codex)"
codex_credits_open arbiter || fail 'a 5h or weekly hold must keep credits open'
rm -f "$(_quota_marker_file codex)"
printf '%s\n' "$(($(date +%s) - 1))" > "$AGENT_HOME/codex-unavailable-until"
codex_credits_open arbiter || fail 'an expired unavailable marker must keep credits open'
rm -f "$AGENT_HOME/codex-unavailable-until"
CODEX_CREDITS_ROLES="review arbiter"; CODEX_CREDITS_CAP=5000; CODEX_CREDITS_START_BALANCE=29582
rm -f "$(_quota_marker_file codex)" "$AGENT_HOME/codex-unavailable-until"
printf '%s\n' "$(($(date +%s) + 3600))" > "$(_quota_marker_file codex)"
printf '%s\n' "$(($(date +%s) + 3600))" > "$(_quota_marker_file zcode)"
balance 29000.5
review_identity_available "codex:gpt-6-luna:max" review claude || fail '(a) a Claude author must get Codex credits while GLM is held'
balance 24582
if review_identity_available "codex:gpt-6-luna:max" review claude; then fail '(b) a Claude author must wait at the credits cap'; fi
balance 29000.5
rm -f "$(_quota_marker_file zcode)"; glm_quota 0
NOW_EPOCH="$(date +%s)" review_identity_available "codex:gpt-6-luna:max" review claude \
  || fail '(c) a policy-refused GLM reviewer must not block Codex credits for a Claude author'
printf '%s\n' "$(($(date +%s) + 3600))" > "$(_quota_marker_file zcode)"
review_identity_available "codex:gpt-6-luna:max" review glm || fail '(d) a GLM author must keep credits under the cap'
if review_identity_available "codex:gpt-6-luna:max" review codex; then fail '(e) a Codex author must never spend credits'; fi
: > "$AGENT_HOME/codex-credits.log"
claude_unit="$(unit_for claude-credit 'claude:claude-sonnet-5-5:high')"
pick_review_for_unit "$claude_unit" || fail 'a Claude unit must get a Codex reviewer on credits while GLM is held'
[[ "$PICK_PROVIDER" == codex ]] || fail "a Claude unit was reviewed by $PICK_PROVIDER on credits"
[[ "$(grep -Fc $'\treview\tclaude-credit\t' "$AGENT_HOME/codex-credits.log")" == 1 ]] || fail 'a credit-funded Claude review must be logged once'
rm -f "$(_quota_marker_file codex)" "$(_quota_marker_file zcode)" "$AGENT_HOME/codex-unavailable-until"
CODEX_CREDITS_ROLES=""; CODEX_CREDITS_CAP=""; CODEX_CREDITS_START_BALANCE=""

rm -f "$CODEX_PROVIDER_PROBE_REQUIRED_FILE" "$AGENT_HOME/codex-unavailable-until"
printf '%s\n' "$(($(date +%s) + 3600))" > "$(_quota_marker_file codex)"
set_review_scope codex allow
review_identity_available "codex:gpt-6-luna:max" review codex || fail 'a Codex marker with review allowed by scope must keep the reviewer available'
set_review_scope codex block
if review_identity_available "codex:gpt-6-luna:max" review codex; then fail 'a Codex marker with review blocked by scope must refuse the reviewer'; fi
set_review_scope codex allow
implement_route_review_identity_available "codex:gpt-6-luna:max" review codex || fail 'an implement route must respect an allowed Codex review scope'
set_review_scope codex block
if implement_route_review_identity_available "codex:gpt-6-luna:max" review codex; then fail 'an implement route must refuse a reviewer blocked by Codex review scope'; fi
[[ "$IMPLEMENT_REVIEWER_REASON" == codex-hold ]] || fail "a Codex review scope block must report codex-hold, got ${IMPLEMENT_REVIEWER_REASON:-empty}"

set_policy '.allow_roles.sonnet=["hand-claude","review_fallback"]'
printf '%s\n' "$(($(date +%s) + 3600))" > "$(_quota_marker_file claude)"
set_review_scope claude allow
review_identity_available "claude:claude-sonnet-5-5:high" review_fallback codex || fail 'a Claude marker with review allowed by scope must keep the reviewer available'
set_review_scope claude block
if review_identity_available "claude:claude-sonnet-5-5:high" review_fallback codex; then fail 'a Claude marker with review blocked by scope must refuse the reviewer'; fi

glm_quota 0
printf '%s\n' "$(($(date +%s) + 3600))" > "$(_quota_marker_file zcode)"
set_review_scope zcode allow
if NOW_EPOCH="$(date +%s)" review_identity_available "zcode:GLM-5.3:max" review codex; then fail 'a ZCode reviewer was available outside production'; fi

export CLAUDE_QUOTA_SNAPSHOT_FILE="$fixture/claude-quota.json"
rm -f "$CLAUDE_QUOTA_SNAPSHOT_FILE"
NOW_EPOCH="$(date +%s)"
set_cooldowns 0 "$((NOW_EPOCH + 1800))"
claude_marker="$(_quota_marker_file claude)"
printf '%s\n' "$(($(date +%s) + 3600))" > "$claude_marker"
[[ "$(review_identity_unavailable_reason 'claude:claude-sonnet-5-5:high' review_fallback)" == 'claude hold' ]] || fail 'an exhausted Claude marker must be named as a Claude hold'
[[ "$(review_wait_reason 'codex:gpt-6-luna:max' 'codex:gpt-6-luna:max' '' 'claude:claude-sonnet-5-5:high')" == 'no-cross-reviewer:claude-hold' ]] || fail 'a Claude-only fallback wait must name the Claude hold'
rm -f "$claude_marker"
jq -n --argjson pct 95 --argjson reset "$(($(date +%s) + 3600))" '{week_pct:$pct,week_reset:$reset}' > "$CLAUDE_QUOTA_SNAPSHOT_FILE"
[[ "$(review_identity_unavailable_reason 'claude:claude-sonnet-5-5:high' review_fallback)" == 'claude week-stop' ]] || fail 'a Claude week stop must be named separately from an exhausted marker'
rm -f "$CLAUDE_QUOTA_SNAPSHOT_FILE"
set_cooldowns 0 0
[[ "$(review_identity_unavailable_reason 'claude:claude-sonnet-5-5:high' review_fallback)" == 'claude unavailable' ]] || fail 'an unmarked unavailable Claude identity must use the general reason'
no_claude_bin="$fixture/no-claude-bin"
mkdir -p "$no_claude_bin"
for utility in jq cat date; do
  ln -s "$(type -P "$utility")" "$no_claude_bin/$utility"
done
original_path="$PATH"
PATH="$no_claude_bin"
set_cooldowns 0 "$((NOW_EPOCH + 1800))"
missing_cli_reason="$(review_identity_unavailable_reason 'claude:claude-sonnet-5-5:high' review_fallback)"
PATH="$original_path"
[[ "$missing_cli_reason" == 'claude cli missing' ]] || fail "a missing Claude CLI must have its own reason, got $missing_cli_reason"

export ZF_CONFIG_ROOT="$fixture/park-config"
mkdir -p "$ZF_CONFIG_ROOT"
printf '%s\n' '{"parked_issues":[31]}' > "$ZF_CONFIG_ROOT/parked-issues.json"
write_units '{"units":[{"id":"parked-fixture","issue":31,"stage":"implement-pending","history":[]}]}'
write_workers '{"workers":[]}'
if dispatch_start implement gpt-6-luna max parked-fixture worker.log report.md prompt; then
  fail 'parked issue was launched'
fi
jq -e '.workers | length == 0' "$WORKERS" >/dev/null || fail 'parked issue created a worker'
grep -Fq 'reason=parked-issue' "$LOG" || fail 'missing parked issue refusal'

echo 'PASS review family dispatch, fallback, wait, alert, and role policy'

