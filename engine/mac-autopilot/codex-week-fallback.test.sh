#!/usr/bin/env bash
set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

A="$test_env_root/codex-week/autopi"
mkdir -p "$A"
LOG="$A/scheduler.log"; UNITS="$A/units.json"; COOLDOWN="$A/cooldown.json"; STAMP=2026-11-05T00:00:00Z
NOW_EPOCH=1793836800
: > "$LOG"; echo '{"units":[]}' > "$UNITS"; echo '{}' > "$COOLDOWN"
export CODEX_QUOTA_SNAPSHOT_FILE="$A/codex-quota.json" CODEX_EXHAUSTED_MARKER_FILE="$A/codex-exhausted-until" CODEX_PROVIDER_PROBE_REQUIRED_FILE="$A/probe-required"
export CODEX_WEEK_STOP_PCT=100 CODEX_IMPLEMENT_STOP_PCT=95
source "$script_dir/scheduler.d/core.sh"
source "$script_dir/../matt-skills.sh"
source "$script_dir/../lib.d/codex-budget.sh" && source "$script_dir/../lib.d/model-policy.sh" && source "$script_dir/../lib.d/locks.sh"
source "$script_dir/scheduler.d/models.sh"
SCHEDULER_AGENT_LIB="$script_dir/../lib.sh"

fail() { echo "not ok - $*" >&2; cat "$LOG" >&2; exit 1; }
# Claude workers stop at 95 of the week until its reset; sessions keep the rest.
export CLAUDE_QUOTA_SNAPSHOT_FILE="$A/claude-quota.json" CLAUDE_EXHAUSTED_MARKER_FILE="$A/claude-exhausted-until"
cw() { jq -n --argjson p "$1" --argjson r "$2" '{week_pct:$p,week_reset:$r}' > "$CLAUDE_QUOTA_SNAPSHOT_FILE"; }
cw 94 $((NOW_EPOCH + 3600)); if provider_quota_exhausted claude; then fail 'Claude stopped at 94%'; fi
cw 95 $((NOW_EPOCH + 3600)); provider_quota_exhausted claude || fail 'Claude ran at 95%'
cw 95 $((NOW_EPOCH - 1)); if provider_quota_exhausted claude; then fail 'a past Claude week_reset did not end the stop'; fi
provider_quota_exhausted() { [[ "$1" == codex && -f "${CODEX_EXHAUSTED_MARKER_FILE:-}" ]] && (( $(<"$CODEX_EXHAUSTED_MARKER_FILE") > NOW_EPOCH )); }
# ZCode's weekly hold sits at 100: zc-quota spends a weekly reset at 98.
zc_status() { jq -n --argjson w "$1" --argjson now "$NOW_EPOCH" '{five_h_pct:1,week_pct:$w,read_at:$now,freshness:"fresh"}' > "$A/zc.json"; ZCODE_QUOTA_SNAPSHOT_FILE="$A/zc.json" zcode_quota_status; }
[[ "$(zc_status 99)" == available && "$(zc_status 100)" == exhausted ]] || fail "ZCode week hold: 99=$(zc_status 99) 100=$(zc_status 100)"
provider_of() { case "$1" in gpt-*) echo codex ;; claude-*) echo claude ;; *) echo unknown ;; esac; }
model_forbidden_by_policy() { return 1; }
model_policy_model_allowed_for_role() { [[ "$2" == review || "$2" == review_fallback ]]; }
zcode_quota_status() { echo unknown; }
pick_zcode_implementer() { return 1; }
claude() { :; }
SCOPE_ROUTING_FILE="$A/quota-routing.json"
scope_cell() { printf '{"quota_marker_scope":{"%s":{"implement":"%s"}}}\n' "$1" "$2" > "$SCOPE_ROUTING_FILE"; }
(
  routing_file_path() { printf '%s' "$SCOPE_ROUTING_FILE"; }
  model_policy_role_fields() { printf 'claude\tclaude-sonnet-5-5\thigh\t\n'; }
  model_policy_model_allowed_for_role() { return 0; }
  cooling() { return 1; }
  provider_quota_exhausted() {
    if [[ "$1" == claude ]]; then [[ -f "$CLAUDE_EXHAUSTED_MARKER_FILE" ]] && (( $(<"$CLAUDE_EXHAUSTED_MARKER_FILE") > $(date +%s) ))
    else [[ "$1" == codex && -f "$CODEX_EXHAUSTED_MARKER_FILE" ]] && (( $(<"$CODEX_EXHAUSTED_MARKER_FILE") > NOW_EPOCH )); fi
  }
  printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$CLAUDE_EXHAUSTED_MARKER_FILE"
  scope_cell claude block
  if pick_claude_implementer; then fail 'Claude implement ignored the default marker scope'; fi
  scope_cell claude allow
  pick_claude_implementer || fail 'Claude implement ignored the scope allow override'
)
(
  routing_file_path() { printf '%s' "$SCOPE_ROUTING_FILE"; }
  cooling() { return 1; }
  model_policy_model_allowed_for_role() { return 0; }
  provider_quota_exhausted() { [[ "$1" == claude && -f "$CLAUDE_EXHAUSTED_MARKER_FILE" ]] && (( $(<"$CLAUDE_EXHAUSTED_MARKER_FILE") > $(date +%s) )); }
  printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$CLAUDE_EXHAUSTED_MARKER_FILE"
  scope_cell claude block
  if provider_runtime_ready claude claude-sonnet-5-5 production '{}'; then fail 'Claude runtime ignored the default marker scope'; fi
  scope_cell claude allow
  provider_runtime_ready claude claude-sonnet-5-5 production '{}' || fail 'Claude runtime ignored the scope allow override'
)
rm -f "$CLAUDE_EXHAUSTED_MARKER_FILE" "$CLAUDE_QUOTA_SNAPSHOT_FILE" "$SCOPE_ROUTING_FILE"
pick_claude_implementer() { PICK_PROVIDER=claude; PICK_MODEL=claude-sonnet-5-5; PICK_EFFORT=high; PICK_HARD=false; }
codex() { :; }
codex_probe_ok() { return 0; }
CFG='{"models":{"review":["gpt-6-luna","max"],"review_fallback":["claude-sonnet-5-5","high"],"implement":["gpt-6-luna","max"],"implement_share":{"claude":50,"codex":50,"zcode":0},"hard":{"provider":"codex","model":"gpt-6.1-terra","effort":"high"}}}'
export SCHED_MODEL_POLICY_JSON='{}' MODEL_POLICY_DEFAULT="$script_dir/../model-policy.default.json"
week() { jq -n --argjson p "$1" --argjson r "$2" '{week_pct:$p,week_reset:$r}' > "$CODEX_QUOTA_SNAPSHOT_FILE"; }
sticky='{"id":"u","implement_provider":"codex","implement_route_provider":"codex"}'
(
  routing_file_path() { printf '%s' "$SCOPE_ROUTING_FILE"; }
  printf '%s\n' "$((NOW_EPOCH + 3600))" > "$CODEX_EXHAUSTED_MARKER_FILE"
  scope_cell codex block
  codex_quota_held || fail 'Codex implement marker did not select the zcode dispatch backend'
  dispatch_known_zcode_start '{}' || fail 'Codex implement marker did not select a zcode start'
  scope_cell codex allow
  if codex_quota_held; then fail 'Codex implement dispatch backend ignored the scope allow override'; fi
  if dispatch_known_zcode_start '{}'; then fail 'Codex implement start ignored the scope allow override'; fi
)
rm -f "$CODEX_EXHAUSTED_MARKER_FILE" "$CLAUDE_EXHAUSTED_MARKER_FILE" "$CLAUDE_QUOTA_SNAPSHOT_FILE" "$SCOPE_ROUTING_FILE"
(
  routing_file_path() { printf '%s' "$SCOPE_ROUTING_FILE"; }
  routing_configured() { return 1; }
  model_policy_role_fields() { printf 'codex\tgpt-6-luna\tmax\t\n'; }
  model_policy_model_allowed_for_role() { return 0; }
  implement_route_family_reviewable() { return 0; }
  pick_zcode_implementer() { PICK_PROVIDER=zcode; PICK_MODEL=GLM-5.3; PICK_EFFORT=max; PICK_HARD=false; }
  codex_week_paced() { return 1; }
  CFG='{"models":{"implement_share":{"claude":0,"codex":100,"zcode":0}}}'
  week 0 $((NOW_EPOCH + 3600))
  printf '%s\n' "$((NOW_EPOCH + 3600))" > "$CODEX_EXHAUSTED_MARKER_FILE"
  scope_cell codex block
  pick_implementer '{"id":"codex-marker-route","implement_provider":"codex"}' || fail 'Codex marker did not route a fallback implementer'
  [[ "$PICK_PROVIDER" == zcode ]] || fail "Codex marker fallback picked $PICK_PROVIDER"
  scope_cell codex allow
  pick_implementer '{"id":"codex-marker-override","implement_provider":"codex"}' || fail 'Codex implement did not run under the scope allow override'
  [[ "$PICK_PROVIDER" == codex ]] || fail "Codex implement scope override picked $PICK_PROVIDER"
)
rm -f "$CODEX_EXHAUSTED_MARKER_FILE" "$CODEX_QUOTA_SNAPSHOT_FILE" "$SCOPE_ROUTING_FILE"

week 100 $((NOW_EPOCH + 3600))
pick_configured_model review '{}' || fail 'review had no model at the wall'
[[ "$PICK_PROVIDER" == claude ]] || fail "review stayed on $PICK_PROVIDER at the wall"
pick_implementer "$sticky" || fail 'sticky Codex repair stopped at the wall'
[[ "$PICK_PROVIDER" == claude && "$PICK_REASON" == quota-fallback-to-claude ]] || fail "repair went to $PICK_PROVIDER/$PICK_REASON"
pick_implementer '{"id":"h","history":[{"stage":"hard-escalation"}]}' || fail 'hard unit stopped at the wall'
[[ "$PICK_PROVIDER" == claude && "$PICK_REASON" == hard-fallback-claude && "$PICK_HARD" == true ]] || fail "hard went to $PICK_PROVIDER/$PICK_REASON"

(
  model_policy_role_fields() { printf 'codex\tgpt-6-luna\tmax\t\n'; }; model_policy_model_allowed_for_role() { return 0; }
  codex_credits_spent() { echo 100; }; CODEX_CREDITS_CAP=5000; CODEX_CREDITS_START_BALANCE=29582
  CODEX_CREDITS_ROLES="implement"; pick_codex_work_identity '{"id":"credit-impl"}' || fail 'implement on credits was refused past the weekly hold'
  [[ "$PICK_PROVIDER" == codex ]] || fail "credit implement went to $PICK_PROVIDER"
  CODEX_CREDITS_ROLES="review arbiter"; if pick_codex_work_identity '{"id":"credit-impl"}'; then fail 'implement picked past the weekly hold without implement in the credit roles'; fi
)
(
  codex_credits_spent() { echo 100; }; CODEX_CREDITS_CAP=5000; CODEX_CREDITS_START_BALANCE=29582
  model_policy_model_allowed_for_role() { return 0; }
  CODEX_CREDITS_ROLES="implement"; provider_runtime_ready codex gpt-6-luna production '{}' || fail 'hard codex refused past the weekly hold with implement in the credit roles'
  CODEX_CREDITS_ROLES="review arbiter"; if provider_runtime_ready codex gpt-6-luna production '{}'; then fail 'hard codex picked past the weekly hold without implement in the credit roles'; fi
  CODEX_CREDITS_ROLES="implement"; if provider_runtime_ready codex gpt-6-luna work '{}'; then fail 'work role got the implement credit route through provider_runtime_ready'; fi
)

CFG="$(jq '.models.implement_share.claude=0' <<<"$CFG")"
if pick_implementer "$sticky"; then fail 'claude share 0 still routed to Claude'; fi
CFG="$(jq '.models.implement_share.claude=50' <<<"$CFG")"

CFG="$(jq '.models.implement_share={claude:100,codex:0,zcode:0}' <<<"$CFG")"; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
MAX=8; printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$CODEX_EXHAUSTED_MARKER_FILE"
# A timed Codex hold defers the Claude route instead of refusing it (queue row 942): one deferred log line, no alert.
pick_implementer '{"id":"deferred-claude"}' || fail 'Claude implement refused while the Codex reviewer is on a timed hold'
[[ "$PICK_PROVIDER" == claude ]] || fail "deferred Claude route went to $PICK_PROVIDER"
[[ "$(grep -Fc 'implement-route deferred-review family=claude' "$LOG")" == 1 ]] || fail 'deferred route not logged once'
! grep -Fq 'IMPLEMENT-ROUTE-UNREVIEWABLE family=claude' "$AGENT_HOME/logs/head-watch.alerts" 2>/dev/null || fail 'deferred route alerted'
rm -f "$CODEX_EXHAUSTED_MARKER_FILE"; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
pick_implementer '{"id":"reviewable-claude"}' || fail 'Claude route changed when the Codex hold was absent'
[[ "$PICK_PROVIDER" == claude ]] || fail "available Claude share routed to $PICK_PROVIDER"
CFG="$(jq '.models.implement_share={claude:50,codex:50,zcode:0}' <<<"$CFG")"

week 100 $((NOW_EPOCH - 1))
pick_configured_model review '{}' && [[ "$PICK_PROVIDER" == codex ]] || fail 'a past week_reset did not end the stop'
week 80 $((NOW_EPOCH + 3600))
pick_configured_model review '{}' && [[ "$PICK_PROVIDER" == codex ]] || fail 'review left Codex at 80%'

# Implementation stops at 95 and moves to ZCode; reviews stay on Codex up to the wall. With Claude off, every path that used it reaches ZCode.
pick_zcode_implementer() { PICK_PROVIDER=zcode; PICK_MODEL=GLM-5.3; PICK_EFFORT=max; PICK_HARD=false; }
CFG="$(jq '.models.implement_share.claude=0 | .models.review_cross=["GLM-5.3","max"] | del(.models.review_fallback)' <<<"$CFG")"; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
review_identity_available() { return 0; }
week 98 $((NOW_EPOCH + 3600))
pick_configured_model review '{}' && [[ "$PICK_PROVIDER" == codex ]] || fail 'review left Codex below the wall'
pick_implementer "$sticky" && [[ "$PICK_PROVIDER" == zcode ]] || fail "Codex route did not fall back to ZCode at 98% ($PICK_PROVIDER)"
pick_implementer '{"id":"c","implement_provider":"claude"}' || fail 'sticky Claude unit had no route at share 0'
[[ "$PICK_PROVIDER" == zcode && "$PICK_REASON" == claude-share-off-zcode ]] || fail "sticky Claude went to $PICK_PROVIDER/$PICK_REASON"
# Row 980: a day into the week the pace line is 95/7 + 2 = 15.6%; implementation above it moves to ZCode, reviews stay on Codex.
week 30 $((NOW_EPOCH + 6 * 86400)); IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
pick_implementer "$sticky" && [[ "$PICK_PROVIDER" == zcode ]] || fail "Codex implement ran above the week pace line ($PICK_PROVIDER)"
pick_configured_model review '{}' && [[ "$PICK_PROVIDER" == codex ]] || fail 'the week pace line moved review off Codex'
CODEX_WEEK_PACE_PCT=0; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
pick_implementer "$sticky" && [[ "$PICK_PROVIDER" == codex ]] || fail "CODEX_WEEK_PACE_PCT=0 still paced ($PICK_PROVIDER)"
unset CODEX_WEEK_PACE_PCT; week 10 $((NOW_EPOCH + 6 * 86400)); IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
pick_implementer "$sticky" && [[ "$PICK_PROVIDER" == codex ]] || fail "Codex implement paused under the week pace line ($PICK_PROVIDER)"
week 100 $((NOW_EPOCH + 3600))
pick_implementer '{"id":"h","history":[{"stage":"hard-escalation"}]}' || fail 'hard unit had no route at the wall'
[[ "$PICK_PROVIDER" == zcode && "$PICK_REASON" == hard-fallback-zcode && "$PICK_HARD" == true ]] || fail "hard went to $PICK_PROVIDER/$PICK_REASON"
if pick_configured_model review '{}'; then fail 'review had a model at the wall with no fallback'; fi

# A share-off Claude route skips its zero-share family check; the Codex result is cached for this tick.
CFG="$(jq '.models.implement_share={claude:0,codex:50,zcode:0}' <<<"$CFG")"
week 80 $((NOW_EPOCH + 3600))
review_checks=0; review_identity_available() { review_checks=$((review_checks+1)); [[ "$3" != claude ]]; }
review_identity_unavailable_reason() { echo 'codex hold'; }; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
claude_alerts_before="$(grep -Fc 'IMPLEMENT-ROUTE-UNREVIEWABLE family=claude' "$AGENT_HOME/logs/head-watch.alerts" 2>/dev/null || true)"
for id in share-off-one share-off-two; do
  pick_implementer "{\"id\":\"$id\",\"implement_provider\":\"claude\"}" || fail 'share-off Claude had no Codex route'
  [[ "$PICK_PROVIDER" == codex && "$PICK_REASON" == claude-share-off-codex ]] || fail "share-off route went to $PICK_PROVIDER/$PICK_REASON"
done
[[ "$review_checks" == 1 ]] || fail "reviewability checked $review_checks times in one tick"
claude_alerts_after="$(grep -Fc 'IMPLEMENT-ROUTE-UNREVIEWABLE family=claude' "$AGENT_HOME/logs/head-watch.alerts" 2>/dev/null || true)"
[[ "$claude_alerts_after" == "$claude_alerts_before" ]] || fail 'share-off Claude route emitted an alert for an unavailable Claude reviewer'

CFG="$(jq '.models.implement_share={claude:0,codex:100,zcode:0}' <<<"$CFG")"; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
review_identity_available() { return 0; }
pick_implementer '{"id":"sticky-zcode-zero-share","implement_provider":"zcode"}' || fail 'reviewable sticky ZCode had no route at share 0'
[[ "$PICK_PROVIDER" == zcode && "$PICK_REASON" == sticky-zcode ]] || fail "reviewable sticky ZCode went to $PICK_PROVIDER/$PICK_REASON"
codex_probe_ok() { return 1; }; review_identity_available() { [[ "$3" != glm ]]; }; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
pick_implementer '{"id":"sticky-zcode-reviewer-fallback","implement_provider":"zcode"}' || fail 'unreviewable sticky ZCode had no Codex fallback'
[[ "$PICK_PROVIDER" == codex && "$PICK_REASON" == reviewer-fallback-codex ]] || fail "reviewer fallback went to $PICK_PROVIDER/$PICK_REASON"

CODEX_PROVIDER_BACKOFF_SECONDS=3600; CODEX_PROVIDER_PROBE_NOTICE_FILE="$A/probe-notice"; CODEX_PROVIDER_FAILURE_EVENTS_FILE="$A/probe-events"; CODEX_SANDBOX_MODE=read-only; REPO_DIR="$script_dir"; model_policy() { [[ "$1" == tier ]]; }; provider_quota_write_until() { return 0; }; premium_call_provider_outage_kind() { return 0; }; supervisor_inbox_append() { return 0; }
probe_calls=0; probe_due_during_call=''
pipeline_execution_run() { probe_calls=$((probe_calls+1)); probe_due_during_call="$(<"$CODEX_PROVIDER_PROBE_REQUIRED_FILE")"; return 1; }
printf '0\n' > "$CODEX_PROVIDER_PROBE_REQUIRED_FILE"
if codex_provider_recovery_probe_if_due codex:gpt-6-luna:max; then fail 'failed recovery probe was reported as a pass'; fi
[[ "$probe_due_during_call" =~ ^[0-9]+$ ]] && (( probe_due_during_call > $(date +%s) )) || fail 'probe-due stamp was not future-dated before the probe'
if codex_provider_recovery_probe_if_due codex:gpt-6-luna:max; then fail 'held recovery probe was reported as a pass'; fi
[[ "$probe_calls" == 1 ]] || fail 'failed recovery probe repeated before its next-due time'

route_probe_calls=0
codex_provider_recovery_probe_if_due() { route_probe_calls=$((route_probe_calls+1)); return 1; }
review_identity_available() {
  if [[ "$1" == codex:* ]]; then codex_quota_exhausted "$1" && return 1; fi
  return 0
}
CFG="$(jq '.models.implement_share={claude:0,codex:0,zcode:100}' <<<"$CFG")"; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
if pick_implementer '{"id":"probe-latched-zcode","implement_provider":"zcode"}'; then fail 'route picked ZCode without an available independent reviewer'; fi
[[ "$route_probe_calls" == 0 ]] || fail "route selection started the Codex recovery probe $route_probe_calls times"
grep -Fq 'no implementation family has an eligible other-family reviewer reason=codex-probe-required' "$LOG" \
  || fail 'route refusal omitted the Codex probe-latch reason'

# Quota routing (models.routing_file): the most-quota family leads, reserved or stale families sit out, Sonnet is the last reviewer.
(
  now_real="$(date +%s)"; R="$A/routing"; mkdir -p "$R"; rq() { jq -n --argjson p "$2" --argjson r "$now_real" '{week_pct:$p,read_at:$r}' > "$R/$1.json"; }
  rq claude 4; rq codex 90; rq glm 10 # week left: claude 96, codex 10, glm 90
  routing() { # glm-reserve claude-read-at glm-week-pct → writes the routing file and quota files
    rq glm "$3"; jq --argjson r "$2" '.read_at=$r' "$R/claude.json" > "$R/claude.tmp" && mv "$R/claude.tmp" "$R/claude.json"
    jq -n --argjson g "$1" --arg d "$R" '{stale_after_seconds:3600,families:{claude:{quota_file:($d+"/claude.json"),reserve:null},codex:{quota_file:($d+"/codex.json"),reserve:null},glm:{quota_file:($d+"/glm.json"),reserve:$g}}}' > "$R/model-routing.json"
  }
  RESERVED='{"for":"production","until":null}'
  CFG='{"models":{"review":["gpt-6-luna","max"],"review_cross":["GLM-5.3","max"],"review_fallback":["claude-sonnet-5-5","high"],"implement_share":{"claude":0,"codex":100,"zcode":0}}}'
  UNAVAIL=""; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
  review_identity_available() { [[ " $UNAVAIL " != *" ${1%%:*} "* ]]; }
  implement_route_review_identity_available() { [[ " $UNAVAIL " != *" ${1%%:*} "* ]]; }
  review_identity_unavailable_reason() { echo "${1%%:*} hold"; }
  review_family_candidate_selected() { :; }
  pick_claude_implementer() { [[ " $UNAVAIL " != *" claude "* ]] && { PICK_PROVIDER=claude; PICK_MODEL=claude-haiku-5-5; PICK_EFFORT=max; PICK_HARD=false; }; }
  pick_codex_work_identity() { [[ " $UNAVAIL " != *" codex "* ]] && { PICK_PROVIDER=codex; PICK_MODEL=gpt-6-luna; PICK_EFFORT=max; PICK_HARD=false; }; }
  pick_zcode_implementer() { [[ " $UNAVAIL " != *" zcode "* ]] && { PICK_PROVIDER=zcode; PICK_MODEL=GLM-5.3; PICK_EFFORT=max; PICK_HARD=false; }; }

  # glm reserved, Claude has the most week quota: implement goes to Claude.
  routing "$RESERVED" "$now_real" 10; CFG="$(jq --arg f "$R/model-routing.json" '.models.routing_file=$f' <<<"$CFG")"
  pick_implementer '{"id":"routed-claude"}' && [[ "$PICK_PROVIDER" == claude && "$PICK_ROUTE_PROVIDER" == claude && "$PICK_REASON" == routed-primary ]] \
    || fail "routed implement did not pick the most-quota family: $PICK_PROVIDER/$PICK_REASON"
  # Claude unavailable: the next routed helper (Codex, glm unreserved as its reviewer) takes it.
  routing null "$now_real" 100
  UNAVAIL=claude; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
  pick_implementer '{"id":"routed-codex"}' && [[ "$PICK_PROVIDER" == codex && "$PICK_REASON" == routed-fallback-codex ]] \
    || fail "routed implement did not fall back to the next helper: $PICK_PROVIDER/$PICK_REASON"
  UNAVAIL=claude; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=(); routing null "$now_real" 10
  pick_implementer '{"id":"routed-glm"}' && [[ "$PICK_PROVIDER" == zcode ]] || fail "unreserved glm with more quota than Codex was not the implementer: $PICK_PROVIDER/$PICK_REASON"
  jq '.families.glm.implement = false' "$R/model-routing.json" > "$R/r.tmp" && mv "$R/r.tmp" "$R/model-routing.json"; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
  pick_implementer '{"id":"routed-glm-review-only"}' && [[ "$PICK_PROVIDER" == codex ]] || fail "glm with implement=false still implemented: $PICK_PROVIDER/$PICK_REASON"
  got="$(review_model_for_implementer 4 codex:gpt-6-luna:max codex:gpt-6-luna:max zcode:GLM-5.3:max claude:claude-sonnet-5-5:high u4)" && [[ "$got" == zcode:GLM-5.3:max ]] \
    || fail "glm with implement=false no longer reviews a Codex author: $got"
  UNAVAIL=""; IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=(); routing "$RESERVED" "$now_real" 10
  hard_implementer_fields() { PICK_PROVIDER=codex; PICK_MODEL=gpt-6-luna; PICK_EFFORT=max; }; provider_runtime_ready() { return 1; }
  jq '.families.claude.implement = false' "$R/model-routing.json" > "$R/r.tmp" && mv "$R/r.tmp" "$R/model-routing.json"
  pick_implementer '{"id":"hard-claude-off","history":[{"stage":"hard-escalation"}]}' && [[ "$PICK_PROVIDER" == zcode && "$PICK_REASON" == hard-fallback-zcode ]] \
    || fail "hard escalation picked an implement=false family: $PICK_PROVIDER/$PICK_REASON"
  jq 'del(.families.claude.implement)' "$R/model-routing.json" > "$R/r.tmp" && mv "$R/r.tmp" "$R/model-routing.json"
  pick_implementer '{"id":"hard-claude-on","history":[{"stage":"hard-escalation"}]}' && [[ "$PICK_PROVIDER" == claude && "$PICK_REASON" == hard-fallback-claude ]] \
    || fail "hard escalation without the implement field changed: $PICK_PROVIDER/$PICK_REASON"
  routing "$RESERVED" "$now_real" 10

  # Reviewer for a Codex author with glm reserved: the routed Claude, as Sonnet.
  codex_id=codex:gpt-6-luna:max; glm_id=zcode:GLM-5.3:max; sonnet_id=claude:claude-sonnet-5-5:high
  got="$(review_model_for_implementer 1 "$codex_id" "$codex_id" "$glm_id" "$sonnet_id" u1)" && [[ "$got" == "$sonnet_id" ]] \
    || fail "Codex author with glm reserved did not get the Sonnet reviewer: $got"

  # Everything except the fallback out (Claude stale, glm reserved, Codex the author): Sonnet still reviews, no refusal.
  routing "$RESERVED" 1 10; CFG="$(jq --arg f "$R/model-routing.json" '.models.routing_file=$f' <<<"$CFG")"
  got="$(review_model_for_implementer 2 "$codex_id" "$codex_id" "$glm_id" "$sonnet_id" u2)" && [[ "$got" == "$sonnet_id" ]] \
    || fail "stale-family routing refused the review instead of the Sonnet fallback: rc=$? got=$got"
  UNAVAIL=claude; if review_model_for_implementer 3 "$codex_id" "$codex_id" "$glm_id" "$sonnet_id" u3; then fail 'a review was picked with the Sonnet fallback unavailable'; fi

  # No routing_file: the legacy cross-family order is untouched, so the reserved glm is still the Codex author's reviewer.
  CFG='{"models":{"review":["gpt-6-luna","max"],"review_cross":["GLM-5.3","max"],"review_fallback":["claude-sonnet-5-5","high"],"implement_share":{"claude":0,"codex":100,"zcode":0}}}'
  if routing_configured; then fail 'routing_configured without routing_file'; fi
  got="$(review_model_for_implementer 4 "$codex_id" "$codex_id" "$glm_id" "$sonnet_id" u4)" && [[ "$got" == "$glm_id" ]] \
    || fail "legacy reviewer changed without routing_file: $got"
  pick_implementer '{"id":"legacy"}' && [[ "$PICK_PROVIDER" == codex && "$PICK_REASON" == share-codex ]] \
    || fail "legacy implement changed without routing_file: $PICK_PROVIDER/$PICK_REASON"
)

printf 'ok - codex weekly fallback preserves sticky routes, reviewer independence, and nonblocking recovery checks\n'
