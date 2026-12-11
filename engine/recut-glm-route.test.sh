#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-lib-helpers.sh"
eval "$(sed -n '/^dispatch_policy_unit() {/,/^}/p' "$SCRIPT_DIR/issue-pipeline.sh")"
ZCODE_QUOTA_SNAPSHOT_FILE="$AGENT_HOME/zc-quota.json"
GLM="$(model_policy identity hand-zcode 2>/dev/null || true)"
assert_eq "the disabled ZCode identity remains unavailable" "" "$GLM"
glm_quota() { jq -n --argjson now "$(date +%s)" --argjson pct "$1" '{freshness:"fresh",read_at:$now,max_age_seconds:900,five_h_pct:$pct,week_pct:10,cap_5h:60,cap_week:100}' > "$ZCODE_QUOTA_SNAPSHOT_FILE"; }
codex_exhausted() { printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$CODEX_EXHAUSTED_MARKER_FILE"; }
CLAUDE_EXHAUSTED_MARKER_FILE="$AGENT_HOME/claude-exhausted-until"
claude_exhausted() { printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$CLAUDE_EXHAUSTED_MARKER_FILE"; }

state_read() { echo '{}'; }
state_merge() { printf '%s\n' "$2" >> "$AGENT_HOME/merged"; }
state_bump_attempts() { :; }
issue_spend_budget_status() { printf 'clear\t0\t0\n'; }
recover_stale_policy_unit() { return 1; }
model_policy_begin_unit() { :; }
agent_implement_dispatch_resources_allow() { return 0; }
issue_model_failure_backoff_remaining() { echo 0; }
codex_probe_ok() { return 0; }
codex_provider_recovery_probe_if_due() { return 0; }
ensure_issue_roadmap_parent_for_dispatch() { return 0; }
pipeline_claim_begin() { :; }
pipeline_claim_drop() { :; }
coord_assert_owned() { :; }
PIPELINE_CLAIM_KEY=key PIPELINE_CLAIM_OWNER=owner
dispatch() { echo "$1" > "$AGENT_HOME/dispatched"; }
touch "$AGENT_HOME/supervisor-inbox"
inbox_lines() { grep -c policy-route-held "$AGENT_HOME/supervisor-inbox" || true; }

rm -f "$CODEX_EXHAUSTED_MARKER_FILE"
rm -f "$CLAUDE_EXHAUSTED_MARKER_FILE"
claude_exhausted
glm_quota 10
assert_eq "recut stays on Codex while Codex is open" "" "$(recut_glm_identity || true)"

codex_exhausted
assert_eq "recut does not use the disabled ZCode route while Codex is exhausted" "" "$(recut_glm_identity || true)"
routing_file="$AGENT_HOME/codex-recut-allow.json"
original_cfg="${CFG:-}"
printf '%s\n' '{"quota_marker_scope":{"codex":{"recut":"allow"}}}' > "$routing_file"
CFG="$(jq -cn --arg file "$routing_file" '{models:{routing_file:$file}}')"
assert_eq "recut scope allow keeps the Codex route" "" "$(recut_glm_identity || true)"
CFG="$original_cfg"
mkdir -p "$AGENT_HOME/claude-bin"; printf '#!/bin/sh\n' > "$AGENT_HOME/claude-bin/claude"; chmod +x "$AGENT_HOME/claude-bin/claude"
PATH="$AGENT_HOME/claude-bin:$PATH"
: > "$CLAUDE_EXHAUSTED_MARKER_FILE"
RECUT_IDENTITY="$(recut_glm_identity)"
dispatch_policy_unit recut 910701 needs-recut
assert_eq "recut dispatches past the marker" recut "$(cat "$AGENT_HOME/dispatched")"
assert_contains "the dispatch records the Claude identity" "$(cat "$AGENT_HOME/merged")" "$RECUT_IDENTITY"
assert_eq "no hold alert while recut moves" 0 "$(inbox_lines)"

rm -f "$AGENT_HOME/dispatched"
glm_quota 90
assert_contains "recut uses Claude when ZCode reaches the 5h cap" "$(recut_glm_identity)" 'claude:claude-haiku-5-5'
claude_exhausted
assert_eq "no recut route remains when ZCode is capped and Claude is exhausted" "" "$(recut_glm_identity || true)"
status=0; dispatch_policy_unit recut 910702 needs-recut 2>"$AGENT_HOME/err" || status=$?
assert_eq "both routes closed hold the queue" 77 "$status"
assert_contains "the hold is logged" "$(cat "$AGENT_HOME/err")" 'recut route held'
assert_eq "the hold reaches the supervisor" 1 "$(inbox_lines)"
dispatch_policy_unit recut 910703 needs-recut 2>/dev/null || :
assert_eq "one alert a day" 1 "$(inbox_lines)"

rm -f "$CLAUDE_EXHAUSTED_MARKER_FILE"
assert_contains "recut takes Claude haiku when Codex and GLM are closed" "$(recut_glm_identity 910705)" 'claude:claude-haiku-5-5'
state_read() { echo '{"recut_claude_haiku_failed_at":"2026-11-22T05:00:00Z"}'; }
assert_contains "a failed haiku recut moves that issue to sonnet" "$(recut_glm_identity 910705)" 'claude:claude-sonnet-5-5'
state_read() { echo '{}'; }
claude_exhausted
assert_eq "a Claude hold closes the fallback" "" "$(recut_glm_identity 910705 || true)"
(
  routing_configured() { return 0; }; routing_family_order() { echo claude; }; routing_file_path() { echo "$AGENT_HOME/routing-off.json"; }
  rm -f "$CLAUDE_EXHAUSTED_MARKER_FILE"
  printf '{"families":{"claude":{"implement":false}}}' > "$AGENT_HOME/routing-off.json"
  assert_eq "implement=false keeps Claude out of recut" "" "$(recut_glm_identity 910705 || true)"
  printf '{"families":{"claude":{}}}' > "$AGENT_HOME/routing-off.json"
  assert_contains "without the implement field recut still takes Claude" "$(recut_glm_identity 910705)" 'claude:claude-haiku-5-5'
)
claude_exhausted
routing_file="$AGENT_HOME/claude-recut-allow.json"
quota_file="$AGENT_HOME/claude-quota.json"
jq -n --argjson now "$(date +%s)" '{read_at:$now,week_pct:10}' > "$quota_file"
jq -cn --arg quota "$quota_file" '{families:{claude:{quota_file:$quota}},quota_marker_scope:{claude:{recut:"allow"}}}' > "$routing_file"
CFG="$(jq -cn --arg file "$routing_file" '{models:{routing_file:$file}}')"
assert_contains "recut scope allow permits the Claude fallback through its marker" "$(recut_glm_identity 910705)" 'claude:claude-haiku-5-5'
CFG="$original_cfg"

glm_quota 10
status=0; dispatch_policy_unit implement 910704 ready-for-agent 2>/dev/null || status=$?
assert_eq "implement never leaves Codex here" 77 "$status"
assert_true "the alert is per unit, not recut only" grep -q 'unit=implement' "$AGENT_HOME/supervisor-inbox"

pace_case() { # 5h-pct elapsed-seconds|none inflight -> status
  local now=1800000000; jq -n --argjson now "$now" --argjson pct "$1" --arg elapsed "$2" \
    '{freshness:"fresh",read_at:$now,max_age_seconds:900,five_h_pct:$pct,week_pct:1,cap_5h:60,cap_week:100}
     + (if $elapsed == "none" then {} else {five_h_reset:($now + 18000 - ($elapsed | tonumber))} end)' > "$pace_file"
  NOW_EPOCH=$now ZCODE_QUOTA_SNAPSHOT_FILE="$pace_file" ZCODE_PACE_INFLIGHT="$3" zcode_quota_status
}
pace_file="$(mktemp)"
assert_eq "no pacing: only the cap stops GLM" available "$(pace_case 59 0 0)"
assert_eq "a window not started is open" available "$(pace_case 21 none 0)"
assert_eq "runs in flight do not count" available "$(pace_case 59 0 8)"
assert_eq "the cap is exhausted" exhausted "$(pace_case 60 17999 0)"
rm -f "$pace_file"

prompt="$(mktemp)"; schema="$(mktemp)"; echo '{"required":["children"]}' > "$schema"
cat > "$AGENT_HOME/zcode" <<'Z'
#!/usr/bin/env bash
printf '%s\n' "${GH_TOKEN:-}${GITHUB_TOKEN:-}" > "$AGENT_HOME/zcode-token-seen"
printf '%s\n' "${https_proxy-unset}" > "$AGENT_HOME/zcode-proxy-seen"
case " $* " in *" --attach "*) echo attach ;; *) echo argv ;; esac > "$AGENT_HOME/zcode-prompt-mode"
printf '%s\n' '```json' "$ZCODE_FAKE_REPLY" '```'
Z
chmod +x "$AGENT_HOME/zcode"; PATH="$AGENT_HOME:$PATH"
GLM="zcode:GLM-5.3:max"
MODEL_POLICY_REQUIRE_ROLE_IDENTITY_DEFINITION="$(declare -f model_policy_require_role_identity)"
model_policy_require_role_identity() { [[ "$1" == hand-zcode && "$2" == "$GLM" ]]; }
assert_eq "a reply with every required key passes" false "$(ZCODE_FAKE_REPLY='{"children":[]}' run_zcode_json . "$GLM" 1 "$schema" "$prompt" hand-zcode | jq -r .is_error)"
GH_TOKEN=planted GITHUB_TOKEN=planted ZCODE_FAKE_REPLY='{"children":[]}' run_zcode_json . "$GLM" 1 "$schema" "$prompt" hand-zcode >/dev/null
assert_eq "zcode never inherits the pipeline GitHub token" "" "$(cat "$AGENT_HOME/zcode-token-seen")"
https_proxy='' ZCODE_FAKE_REPLY='{"children":[]}' run_zcode_json . "$GLM" 1 "$schema" "$prompt" hand-zcode >/dev/null
assert_eq "an empty proxy from systemd-run -E never reaches zcode" unset "$(cat "$AGENT_HOME/zcode-proxy-seen")"
https_proxy=http://proxy.test:1 ZCODE_FAKE_REPLY='{"children":[]}' run_zcode_json . "$GLM" 1 "$schema" "$prompt" hand-zcode >/dev/null
assert_eq "a real proxy still reaches zcode" http://proxy.test:1 "$(cat "$AGENT_HOME/zcode-proxy-seen")"
# 11-22 recut-6273: a 175 KB prompt as one argv died with E2BIG (exit 126) before zcode started.
printf "%0200000d\n" 0 > "$prompt"
assert_eq "a prompt over 128 KB still reaches zcode" false "$(ZCODE_FAKE_REPLY='{"children":[]}' run_zcode_json . "$GLM" 1 "$schema" "$prompt" hand-zcode | jq -r .is_error)"
assert_eq "a prompt over 128 KB goes as an attached file" attach "$(cat "$AGENT_HOME/zcode-prompt-mode")"
: > "$prompt"
assert_eq "a reply missing a required key fails closed" true "$(ZCODE_FAKE_REPLY='{"other":1}' run_zcode_json . "$GLM" 1 "$schema" "$prompt" hand-zcode | jq -r .is_error || true)"
eval "$MODEL_POLICY_REQUIRE_ROLE_IDENTITY_DEFINITION"
rm -f "$prompt" "$schema"

now_iso() { date -u -d "@$(( $(date +%s) - ${1:-0} ))" +%Y-%m-%dT%H:%M:%SZ; }
unset -f state_read state_merge
source "$SCRIPT_DIR/lib.d/issue-state.sh"
lane_case() { # issue failures-json -> remaining backoff is 0 or not
  state_merge "$1" ".model_policy.failures = $2" >/dev/null
  model_policy_lane_backoff "$1" recut "reason" 2>/dev/null
  state_read "$1" | jq -e --argjson now "$(date +%s)" '(.model_failure_backoff.until_epoch // 0) > $now' >/dev/null && echo held || echo open
}
assert_eq "one failed run keeps the ticket at the head" open "$(lane_case 910710 "[{\"unit\":\"recut\",\"recorded_at\":\"$(now_iso 60)\"}]")"
assert_eq "two failed runs move the lane on" held "$(lane_case 910711 "[{\"unit\":\"recut\",\"recorded_at\":\"$(now_iso 400)\"},{\"unit\":\"recut\",\"recorded_at\":\"$(now_iso 60)\"}]")"
assert_eq "old failures do not count" open "$(lane_case 910712 "[{\"unit\":\"recut\",\"recorded_at\":\"$(now_iso 90000)\"},{\"unit\":\"recut\",\"recorded_at\":\"$(now_iso 60)\"}]")"
assert_eq "another unit's failure does not count" open "$(lane_case 910713 "[{\"unit\":\"implement\",\"recorded_at\":\"$(now_iso 400)\"},{\"unit\":\"recut\",\"recorded_at\":\"$(now_iso 60)\"}]")"
assert_true "every recorded failure reaches the lane check" grep -q 'model_policy_lane_backoff "\$n" "\$unit" "\$reason"' "$SCRIPT_DIR/lib.d/model-units.sh"

# Every ZCode launch: new paths must strip too. stage-call.sh and bin/zc unset at the top of the script.
for launch in engine/lib.d/model-calls.sh engine/mac-autopilot/scheduler.d/worker-command.sh engine/night/dispatch.sh; do
  assert_true "$launch strips the token at launch" grep -Eq 'env -u GH_TOKEN -u GITHUB_TOKEN .*zcode_cmd.*(-p |"\$\{prompt_args)|env -u GH_TOKEN -u GITHUB_TOKEN .*zcode -p ' "$SCRIPT_DIR/../$launch"
done
for launch in engine/bin/zc engine/eval/stage-call.sh; do
  assert_true "$launch unsets the token" grep -Eq '^unset GH_TOKEN GITHUB_TOKEN$' "$SCRIPT_DIR/../$launch"
done

# A unit passing a lower-case proxy by name must fill it first: an unset name arrives empty and turns the proxy off.
assert_eq "config fills a lower-case proxy from the upper-case one" http://proxy.test:1 \
  "$(unset https_proxy; HTTPS_PROXY=http://proxy.test:1; source "$SCRIPT_DIR/config.sh" >/dev/null; printf '%s' "$https_proxy")"
for launch in $(cd "$SCRIPT_DIR/.." && git grep -lE -- '-E (https?_proxy|no_proxy)( |$)' -- engine ':!*.test.*'); do
  assert_true "$launch fills lower-case proxies before systemd-run -E" \
    grep -Eq '(^|[ ])https_proxy="\$\{https_proxy:-|(lib|config)\.sh"' "$SCRIPT_DIR/../$launch"
done

lib_case_exit
