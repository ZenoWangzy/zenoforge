#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

assertion_failed() {
  local line=$1
  printf '%s:%s: assertion failed: %s\n' "${BASH_SOURCE[1]##*/}" "$line" \
    "$(sed -n "${line}p" "${BASH_SOURCE[1]}")" >&2
  exit 1
}

test_root="$(mktemp -d)"
trap 'rm -rf -- "$test_root" "$test_env_root"' EXIT
mkdir -p "$test_root/bin" "$test_root/config"
export ZF_CONFIG_ROOT="$test_root/config"
export ZF_REPO_DIR="$(git rev-parse --show-toplevel)"
export MODEL_POLICY_FILE="$test_root/model-policy.json"
export ZF_ROADMAP_TREE_CACHE_FILE="$test_root/roadmap.json"
export INTAKE_BACKLOG_ISSUES="$test_root/issues.json"
export INTAKE_BACKLOG_GH_LOG="$test_root/gh.log"
export INTAKE_BACKLOG_JUDGE_LOG="$test_root/judge.log"
export INTAKE_BACKLOG_EVENTS="$test_root/events.log"
unset TYPESAFE_API_KEY TYPESAFE_ENV_FILE

jq -n '{intake_priority:{enabled:false,fallback_model:null}}' > "$ZF_CONFIG_ROOT/night.json"
jq '.switches["roadmap-order"] = true' "$SCRIPT_DIR/model-policy.default.json" > "$MODEL_POLICY_FILE"
jq -n '{roots:[{number:90,title:"Roadmap",state:"open",labels:["roadmap"],children:[{number:91,title:"Theme",state:"open",labels:["roadmap-theme"],children:[{number:101,title:"Release work",state:"open",labels:["roadmap-epic"],children:[]},{number:102,title:"Reliability",state:"open",labels:["roadmap-epic"],children:[]}]}]}]}' > "$ZF_ROADMAP_TREE_CACHE_FILE"
jq -n '[
  {number:11,title:"Alpha release",body:"Release hardening.",labels:[{name:"priority:normal"}],comments:[{body:"Release context."}],state:"OPEN"},
  {number:12,title:"Beta duplicate",body:"A repeated request.",labels:[],comments:[{body:"Duplicate context."}],state:"OPEN"},
  {number:13,title:"Gamma obsolete",body:"An old behavior.",labels:[],comments:[],state:"OPEN"}
]' > "$INTAKE_BACKLOG_ISSUES"

cat > "$test_root/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$INTAKE_BACKLOG_GH_LOG"
case "${1:-} ${2:-}" in
  "issue list")
    if [[ " $* " == *' --search '* && -n "${INTAKE_BACKLOG_RATE_LIMIT_SEARCH:-}" \
      && " $* " == *"$INTAKE_BACKLOG_RATE_LIMIT_SEARCH"* ]]; then
      printf '%s\n' 'GraphQL: API rate limit already exceeded for user ID 1.' >&2
      exit 1
    elif [[ " $* " == *' --jq '* ]]; then
      jq '[.[] | {number,title,body,labels:[.labels[]?.name],comments:[.comments[]?.body]}]' "$INTAKE_BACKLOG_ISSUES"
    else
      if [[ -n "${INTAKE_BACKLOG_DELAY_SEARCH:-}" && " $* " == *"$INTAKE_BACKLOG_DELAY_SEARCH"* ]]; then
        sleep 0.5
      fi
      cat "$INTAKE_BACKLOG_ISSUES"
    fi
    ;;
  "label list") printf '%s\n' '[]' ;;
  "api"*)
    if [[ "$*" == *"rate_limit"* ]]; then
      reset="$(($(date +%s) + 3600))"
      jq -cn --argjson core "${INTAKE_BACKLOG_RATE_CORE_REMAINING:-5000}" \
        --argjson graphql "${INTAKE_BACKLOG_RATE_GRAPHQL_REMAINING:-5000}" \
        --argjson reset "$reset" \
        '{resources:{core:{used:(5000-$core),remaining:$core,reset:$reset},graphql:{used:(5000-$graphql),remaining:$graphql,reset:$reset}}}'
    elif [[ "$*" == *"/issues/"*"/labels"* && "$*" == *"-X POST"* ]]; then
      number="$(sed -nE 's#.*issues/([0-9]+)/labels.*#\1#p' <<< "$*")"
      printf 'labels:%s\n' "$number" >> "$INTAKE_BACKLOG_EVENTS"
      if [[ -n "${INTAKE_BACKLOG_RATE_LIMIT_NUMBER:-}" && "$number" == "$INTAKE_BACKLOG_RATE_LIMIT_NUMBER" ]]; then
        printf '%s\n' 'gh: API rate limit already exceeded for user ID 1. (HTTP 403)' >&2
        exit 1
      fi
    elif [[ "$*" == *"/dependencies/blocked_by"* ]]; then
      if [[ "$*" == *"--method POST"* ]]; then exit 0; fi
      number="$(sed -nE 's#.*issues/([0-9]+)/dependencies.*#\1#p' <<< "$*")"
      if [[ "$number" == 12 ]]; then printf '%s\n' '[{"id":10011,"number":11}]'; else printf '%s\n' '[]'; fi
    elif [[ -n "${INTAKE_BACKLOG_PARENT_BACKOFF:-}" \
      && "${2:-}" == "repos/fixture/repo/issues/$INTAKE_BACKLOG_PARENT_BACKOFF" \
      && "${4:-}" == '{number,title,body,sub_issues_summary}' ]]; then
      printf 'parent-backoff:%s\n' "$INTAKE_BACKLOG_PARENT_BACKOFF" >> "$INTAKE_BACKLOG_EVENTS"
      printf '%s\n' 'gh: rest rate-limit backoff active until epoch=9999999999 (rc 75)' >&2
      exit 75
    elif [[ "${2:-}" =~ /issues/([0-9]+)$ && "${3:-}" == --jq \
      && "${4:-}" == '{number,title,body,sub_issues_summary}' ]]; then
      printf '{"number":%s,"title":"Epic","body":"","sub_issues_summary":{"total":1}}\n' "${BASH_REMATCH[1]}"
    elif [[ "$*" =~ ^api\ repos/[^[:space:]]+/issues/([0-9]+)$ ]]; then
      number="${BASH_REMATCH[1]}"
      state=open
      [[ "$number" == 99 ]] && state=closed
      printf '{"id":%s,"number":%s,"state":"%s"}\n' "$((10000 + number))" "$number" "$state"
    elif [[ -n "${INTAKE_BACKLOG_ROUTE_RATE_LIMIT_PARENT:-}" \
      && "$*" == *"/issues/${INTAKE_BACKLOG_ROUTE_RATE_LIMIT_PARENT}/sub_issues"* ]]; then
      printf 'route-rate-limit:%s\n' "$INTAKE_BACKLOG_ROUTE_RATE_LIMIT_PARENT" >> "$INTAKE_BACKLOG_EVENTS"
      printf '%s\n' 'gh: API rate limit already exceeded for user ID 1. (HTTP 403)' >&2
      exit 1
    elif [[ "$*" == *"/sub_issues"* ]]; then
      printf '{}\n'
    elif [[ "$*" =~ /issues/([0-9]+)[[:space:]] ]]; then
      printf '%s\n' "$((10000 + BASH_REMATCH[1]))"
    fi
    ;;
  "issue edit"|"label create") exit 0 ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$test_root/bin/gh"
export PATH="$test_root/bin:$PATH"

cat > "$test_root/ts-judge.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="$(cat)"
number="$(jq -r '.issue.number' <<< "$state")"
printf '%s %s\n' "$1" "$number" >> "$INTAKE_BACKLOG_JUDGE_LOG"
printf 'judge:%s\n' "$number" >> "$INTAKE_BACKLOG_EVENTS"
if [[ -n "${INTAKE_BACKLOG_JUDGE_FALLBACK:-}" ]]; then
  jq -cn --arg reason "$INTAKE_BACKLOG_JUDGE_FALLBACK" \
    '{status:"fallback",reason:$reason,adopted:false,candidate:null,confidence:null}'
  exit 0
fi
case "$number" in
  11) decision='{"priority":"priority:top","route":"101","duplicate":false,"duplicateCandidates":[],"stale":false}'; confidence=0.95 ;;
  12) decision='{"priority":"priority:high","route":"102","duplicate":true,"duplicateCandidates":[11],"stale":false}'; confidence=0.96 ;;
  13) decision='{"priority":"priority:low","unsure":"priority:unsure","route":"none-fits","duplicate":false,"duplicateCandidates":[],"stale":true}'; confidence=0.85 ;;
  *) exit 3 ;;
esac
jq -cn --arg decision "$decision" --argjson confidence "$confidence" \
  '{status:"answered",adopted:true,confidence:$confidence,decision:$decision,candidate:$decision}'
EOF
chmod +x "$test_root/ts-judge.sh"
export ZF_TS_JUDGE_SCRIPT="$test_root/ts-judge.sh"

bash "$SCRIPT_DIR/intake-backlog.sh" --repo fixture/repo --output "$test_root/report.json" --limit 3 --concurrency 2 --dry-stub
report="$(cat "$test_root/report.json")"
[[ "$(jq -r '.scanned' <<< "$report")" == 3 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.priority_counts["priority:top"] // 0' <<< "$report")" == 0 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.priority_counts["priority:high"] // 0' <<< "$report")" == 0 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.priority_counts["priority:normal"]' <<< "$report")" == 2 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.priority_counts["priority:low"]' <<< "$report")" == 1 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.issues[] | select(.number == 11) | .overlay' <<< "$report")" == default-tier ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.issues[] | select(.number == 12) | .overlay' <<< "$report")" == default-tier ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.issues[] | select(.number == 13) | .low_confidence' <<< "$report")" == true ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.route_counts["101"]' <<< "$report")" == 1 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.route_counts["102"]' <<< "$report")" == 1 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.route_counts["none-fits"]' <<< "$report")" == 1 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.duplicate_candidates[0].issue' <<< "$report")" == 12 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.duplicate_candidates[0].candidates[0].number' <<< "$report")" == 11 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.stale_candidates[0].issue' <<< "$report")" == 13 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.low_confidence_count' <<< "$report")" == 1 ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'issue list' "$INTAKE_BACKLOG_GH_LOG")" == *'--json number,title,body,labels'* ]] || assertion_failed "$LINENO"
[[ "$(grep -E '^(issue edit|label create)' "$INTAKE_BACKLOG_GH_LOG" 2>/dev/null || true)" == '' ]] || assertion_failed "$LINENO"
[[ "$(wc -l < "$INTAKE_BACKLOG_JUDGE_LOG")" == 3 ]] || assertion_failed "$LINENO"

export INTAKE_BACKLOG_JUDGE_FALLBACK=credits-exhausted
: > "$INTAKE_BACKLOG_JUDGE_LOG"
: > "$INTAKE_BACKLOG_EVENTS"
set +e
bash "$SCRIPT_DIR/intake-backlog.sh" --repo fixture/repo --output "$test_root/credits-exhausted.json" --limit 3 --concurrency 1 --dry-stub \
  > "$test_root/credits-exhausted.out" 2> "$test_root/credits-exhausted.err"
credits_rc=$?
set -e
credits_report="$(cat "$test_root/credits-exhausted.json")"
[[ "$credits_rc" == 1 ]] || {
  printf 'credits-exhausted regression: expected stop after one judge with rc=1; got rc=%s scanned=%s stop_reason=%s judge_calls=%s\n' \
    "$credits_rc" "$(jq -r '.scanned' <<< "$credits_report")" "$(jq -r '.stop_reason // "null"' <<< "$credits_report")" \
    "$(wc -l < "$INTAKE_BACKLOG_JUDGE_LOG")" >&2
  exit 1
}
[[ "$(jq -r '.partial' <<< "$credits_report")" == true ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.stop_reason' <<< "$credits_report")" == credits-exhausted ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.scanned' <<< "$credits_report")" == 1 ]] || assertion_failed "$LINENO"
[[ "$(wc -l < "$INTAKE_BACKLOG_JUDGE_LOG")" == 1 ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'intake-backlog: report=' "$test_root/credits-exhausted.out")" == *'partial=true stop_reason=credits-exhausted'* ]] || assertion_failed "$LINENO"

export INTAKE_BACKLOG_JUDGE_FALLBACK=request-failed
: > "$INTAKE_BACKLOG_JUDGE_LOG"
: > "$INTAKE_BACKLOG_EVENTS"
set +e
bash "$SCRIPT_DIR/intake-backlog.sh" --repo fixture/repo --output "$test_root/all-fallbacks.json" --limit 3 --concurrency 1 --dry-stub \
  > "$test_root/all-fallbacks.out" 2> "$test_root/all-fallbacks.err"
all_fallbacks_rc=$?
set -e
[[ "$all_fallbacks_rc" == 1 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.scanned' "$test_root/all-fallbacks.json")" == 3 ]] || assertion_failed "$LINENO"
grep -Fx 'intake-backlog: no judge answered (3 fallbacks: request-failed=3)' "$test_root/all-fallbacks.err" >/dev/null
[[ "$(wc -l < "$INTAKE_BACKLOG_JUDGE_LOG")" == 3 ]] || assertion_failed "$LINENO"
unset INTAKE_BACKLOG_JUDGE_FALLBACK

: > "$INTAKE_BACKLOG_JUDGE_LOG"
: > "$INTAKE_BACKLOG_EVENTS"
bash "$SCRIPT_DIR/intake-backlog.sh" --repo fixture/repo --output "$test_root/skip-labelled.json" --limit 3 --concurrency 2 --dry-stub --skip-labelled
skip_report="$(cat "$test_root/skip-labelled.json")"
[[ "$(jq -r '.scanned' <<< "$skip_report")" == 2 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '[.issues[].number] | sort | join(",")' <<< "$skip_report")" == '12,13' ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'intake-priority 11' "$INTAKE_BACKLOG_JUDGE_LOG" || true)" == '' ]] || assertion_failed "$LINENO"
[[ "$(wc -l < "$INTAKE_BACKLOG_JUDGE_LOG")" == 2 ]] || assertion_failed "$LINENO"

jq -n '{intake_priority:{enabled:true,fallback_model:null}}' > "$ZF_CONFIG_ROOT/night.json"
export TYPESAFE_API_KEY=fixture-key
export INTAKE_BACKLOG_PARENT_BACKOFF=102
: > "$INTAKE_BACKLOG_JUDGE_LOG"
: > "$INTAKE_BACKLOG_EVENTS"
bash "$SCRIPT_DIR/intake-backlog.sh" --repo fixture/repo --output "$test_root/parent-backoff.json" --limit 3 --concurrency 1 --apply
parent_backoff_report="$(cat "$test_root/parent-backoff.json")"
[[ "$(grep -Fc 'parent-backoff:102' "$INTAKE_BACKLOG_EVENTS" || true)" == 1 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.partial' <<< "$parent_backoff_report")" == true ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.stop_reason' <<< "$parent_backoff_report")" == rate-limit ]] || assertion_failed "$LINENO"
[[ "$(jq -r '[.issues[].number] | sort | join(",")' <<< "$parent_backoff_report")" == '11,12' ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'judge:13' "$INTAKE_BACKLOG_EVENTS" || true)" == '' ]] || assertion_failed "$LINENO"
unset INTAKE_BACKLOG_PARENT_BACKOFF

export INTAKE_BACKLOG_RATE_LIMIT_NUMBER=12
: > "$INTAKE_BACKLOG_JUDGE_LOG"
: > "$INTAKE_BACKLOG_EVENTS"
bash "$SCRIPT_DIR/intake-backlog.sh" --repo fixture/repo --output "$test_root/rate-limit.json" --limit 3 --concurrency 1 --apply
rate_report="$(cat "$test_root/rate-limit.json")"
[[ "$(jq -r '.partial' <<< "$rate_report")" == true ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.stop_reason' <<< "$rate_report")" == rate-limit ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.scanned' <<< "$rate_report")" == 2 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '[.issues[].number] | sort | join(",")' <<< "$rate_report")" == '11,12' ]] || assertion_failed "$LINENO"
[[ "$(awk '$0 == "labels:11" { applied=NR } $0 == "judge:12" { judged=NR } END { print (applied > 0 && judged > applied) ? "true" : "false" }' "$INTAKE_BACKLOG_EVENTS")" == true ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'judge:13' "$INTAKE_BACKLOG_EVENTS" || true)" == '' ]] || assertion_failed "$LINENO"

unset INTAKE_BACKLOG_RATE_LIMIT_NUMBER
export INTAKE_BACKLOG_ROUTE_RATE_LIMIT_PARENT=102
# The prior synthetic 403 leaves a shared marker; let this case reach its own route 403.
rm -f -- "$AGENT_HOME/gh-rate-limit-until.rest"
: > "$INTAKE_BACKLOG_JUDGE_LOG"
: > "$INTAKE_BACKLOG_EVENTS"
bash "$SCRIPT_DIR/intake-backlog.sh" --repo fixture/repo --output "$test_root/rate-limit-route.json" --limit 3 --concurrency 1 --apply
[[ "$(grep -Fc 'route-rate-limit:102' "$INTAKE_BACKLOG_EVENTS" || true)" == 1 ]] || assertion_failed "$LINENO"
route_rate_report="$(cat "$test_root/rate-limit-route.json")"
[[ "$(jq -r '.partial' <<< "$route_rate_report")" == true ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.stop_reason' <<< "$route_rate_report")" == rate-limit ]] || assertion_failed "$LINENO"
[[ "$(jq -r '[.issues[].number] | sort | join(",")' <<< "$route_rate_report")" == '11,12' ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'labels:12' "$INTAKE_BACKLOG_EVENTS" || true)" != '' ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'judge:13' "$INTAKE_BACKLOG_EVENTS" || true)" == '' ]] || assertion_failed "$LINENO"

unset INTAKE_BACKLOG_ROUTE_RATE_LIMIT_PARENT
export INTAKE_BACKLOG_RATE_CORE_REMAINING=1499
rm -f -- "$AGENT_HOME/state/gh-budget.latest.json" "$AGENT_HOME/state/gh-budget.last-attempt"
rm -rf -- "$AGENT_HOME/state"/gh-budget-minute-*
: > "$INTAKE_BACKLOG_JUDGE_LOG"
: > "$INTAKE_BACKLOG_EVENTS"
: > "$INTAKE_BACKLOG_GH_LOG"
bash "$SCRIPT_DIR/intake-backlog.sh" --repo fixture/repo --output "$test_root/rate-floor.json" --limit 3 --concurrency 1 --apply --rate-floor 1500
floor_report="$(cat "$test_root/rate-floor.json")"
[[ "$(jq -r '.partial' <<< "$floor_report")" == true ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.stop_reason' <<< "$floor_report")" == rate-limit ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.scanned' <<< "$floor_report")" == 1 ]] || assertion_failed "$LINENO"
[[ "$(jq -r '[.issues[].number] | join(",")' <<< "$floor_report")" == '11' ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'judge:11' "$INTAKE_BACKLOG_EVENTS" || true)" != '' ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'labels:11' "$INTAKE_BACKLOG_EVENTS" || true)" == '' ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'api rate_limit' "$INTAKE_BACKLOG_GH_LOG" || true)" != '' ]] || assertion_failed "$LINENO"
unset INTAKE_BACKLOG_RATE_CORE_REMAINING
rm -f -- "$AGENT_HOME/state/gh-budget.latest.json" "$AGENT_HOME/state/gh-budget.last-attempt"
rm -rf -- "$AGENT_HOME/state"/gh-budget-minute-*

export INTAKE_BACKLOG_RATE_LIMIT_SEARCH='beta duplicate in:title'
export INTAKE_BACKLOG_DELAY_SEARCH='alpha release in:title'
: > "$INTAKE_BACKLOG_JUDGE_LOG"
: > "$INTAKE_BACKLOG_EVENTS"
bash "$SCRIPT_DIR/intake-backlog.sh" --repo fixture/repo --output "$test_root/rate-limit-judge.json" --limit 3 --concurrency 2 --apply
judge_rate_report="$(cat "$test_root/rate-limit-judge.json")"
[[ "$(jq -r '.partial' <<< "$judge_rate_report")" == true ]] || assertion_failed "$LINENO"
[[ "$(jq -r '.stop_reason' <<< "$judge_rate_report")" == rate-limit ]] || assertion_failed "$LINENO"
[[ "$(jq -r '[.issues[].number] | sort | join(",")' <<< "$judge_rate_report")" == '11,12' ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'judge:12' "$INTAKE_BACKLOG_EVENTS" || true)" != '' ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'labels:12' "$INTAKE_BACKLOG_EVENTS" || true)" == '' ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'labels:11' "$INTAKE_BACKLOG_EVENTS" || true)" == '' ]] || assertion_failed "$LINENO"
[[ "$(grep -F 'judge:13' "$INTAKE_BACKLOG_EVENTS" || true)" == '' ]] || assertion_failed "$LINENO"
unset TYPESAFE_API_KEY INTAKE_BACKLOG_RATE_LIMIT_SEARCH INTAKE_BACKLOG_DELAY_SEARCH

# Body "Blocked by: #N" lines become native blockedBy edges on a live run: 11 is a self
# reference, 12 already has 11 (skipped), 13 is new, 99 is closed, owner/repo#5 is cross-repo.
# The rate-limit cases above leave shared backoff markers; this case needs a clean read path.
rm -f -- "$AGENT_HOME/gh-rate-limit-until.graphql" "$AGENT_HOME/gh-rate-limit-until.rest"
cp "$INTAKE_BACKLOG_ISSUES" "$test_root/issues.orig.json"
jq '(.[] | select(.number == 11) | .body) = "Blocked by: #11"
  | (.[] | select(.number == 12) | .body) = "**Blocked by:** #11 and #13"
  | (.[] | select(.number == 13) | .body) = "Blocked by: #99 and owner/repo#5"' "$test_root/issues.orig.json" > "$INTAKE_BACKLOG_ISSUES"
export TYPESAFE_API_KEY=fixture-key
: > "$INTAKE_BACKLOG_JUDGE_LOG"
: > "$INTAKE_BACKLOG_EVENTS"
: > "$INTAKE_BACKLOG_GH_LOG"
bash "$SCRIPT_DIR/intake-backlog.sh" --repo fixture/repo --output "$test_root/blocked-by.json" --limit 3 --concurrency 1 --apply \
  > "$test_root/blocked-by.out"
[[ "$(grep -c -- '--method POST repos/fixture/repo/issues/12/dependencies/blocked_by -F issue_id=10013' "$INTAKE_BACKLOG_GH_LOG")" == 1 ]] || assertion_failed "$LINENO"
[[ "$(grep -c 'dependencies/blocked_by -F' "$INTAKE_BACKLOG_GH_LOG")" == 1 ]] || assertion_failed "$LINENO"
[[ "$(grep -c 'issues/5/' "$INTAKE_BACKLOG_GH_LOG")" == 0 ]] || assertion_failed "$LINENO"
grep -Fq 'blocked_by_edges=1' "$test_root/blocked-by.out"
cp "$test_root/issues.orig.json" "$INTAKE_BACKLOG_ISSUES"
unset TYPESAFE_API_KEY

export TYPESAFE_API_KEY=fixture-key
export INTAKE_BACKLOG_JUDGE_FALLBACK=credits-exhausted
jq -cn '{number:14,title:"Credits depleted fixture",body:"",labels:[]}' \
  | bash "$SCRIPT_DIR/intake-priority.sh" triage 14 needs-triage fixture/repo \
    > "$test_root/triage-fallback.out" 2> "$test_root/triage-fallback.err"
grep -Fx 'intake-priority: answer not adopted for issue #14 reason=credits-exhausted' \
  "$test_root/triage-fallback.err" >/dev/null
unset TYPESAFE_API_KEY INTAKE_BACKLOG_JUDGE_FALLBACK
jq -n '{intake_priority:{enabled:false}}' > "$ZF_CONFIG_ROOT/night.json"

set +e
bash "$SCRIPT_DIR/intake-backlog.sh" --repo fixture/repo --output "$test_root/refused.json" --limit 3 >/dev/null 2>&1
refused_rc=$?
set -e
[[ "$refused_rc" == 78 ]] || assertion_failed "$LINENO"
printf 'intake-backlog.test.sh rc=0\n'
