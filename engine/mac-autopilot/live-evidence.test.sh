#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$MODEL_POLICY_TEST_REPO/tools/merge-pr.sh"

fail() { printf 'live-evidence.test.sh: %s\n' "$*" >&2; exit 1; }

merge_pr_view() {
  jq -cn --arg body "$PR_BODY" --argjson files "$PR_FILES" \
    '{body:$body,files:($files|map({path:.})),commits:[]}'
}

PR_BODY=$'## prior-art\nno external prior art: fixture\n'
PR_FILES='["engine/runtime.sh"]'
warning="$(merge_pr_prior_art_ok 17 2>&1)" || fail "missing Live evidence was refused: $warning"
[[ "$warning" == *"warning: PR #17 changes engine runtime code but has no Live evidence line"* ]] \
  || fail "runtime PR warning missing: ${warning:-<empty>}"

PR_BODY+=$'\nLive evidence: intake-priority: applied\n'
warning="$(merge_pr_prior_art_ok 17 2>&1)" || fail "Live evidence line was refused: $warning"
[[ -z "$warning" ]] || fail "accepted Live evidence line still warned: $warning"

# #926 has no contract line in its historical PR body, so the checker keeps
# its expected applied line explicitly and detects the supplied skipped-only shape.
retro="$test_env_root/live-evidence-retro"
mkdir -p "$retro"
cat > "$retro/prs.json" <<'JSON'
[{"number":926,"mergedAt":"2026-11-12T11:33:59Z","body":"intake priority hook"}]
JSON
cat > "$retro/pins.json" <<'JSON'
[{"timestamp":"2026-11-12T12:00:00Z","message":"12:00:00 PINNED aaaaaaaaaaaa committed=x"}]
JSON
cat > "$retro/journal.json" <<'JSON'
[{"timestamp":"2026-11-12T12:10:00Z","message":"intake-priority: skipped (missing-typesafe-key)"}]
JSON
export ZF_LIVE_EVIDENCE_PR_FIXTURE="$retro/prs.json"
export ZF_LIVE_EVIDENCE_PIN_FIXTURE="$retro/pins.json"
export ZF_LIVE_EVIDENCE_JOURNAL_FIXTURE="$retro/journal.json"
export ZF_LIVE_EVIDENCE_ENGINE_LOGS="$retro/no-engine-log"
retro_now="$(python3 -c 'from datetime import datetime,timezone; print(int(datetime(2026,11,13,12,1,tzinfo=timezone.utc).timestamp()))')"
retro_result="$(python3 "$here/live-evidence.py" scan --state "$retro/state.json" --repo fixture/engine \
  --repo-dir "$MODEL_POLICY_TEST_REPO" --runtime-dir "$retro/runtime" --agent-home "$retro/agent" --now "$retro_now")" \
  || fail 'retroactive #926 scan failed'
jq -e '.missing | length == 1 and .[0].number == 926 and .[0].pattern == "intake-priority: applied"' \
  <<<"$retro_result" >/dev/null || fail "retroactive #926 was not flagged: $retro_result"

pin_repo="$retro/pin-repo"
mkdir -p "$pin_repo" "$retro/agent/state" "$retro/runtime"
git -C "$pin_repo" init -q
git -C "$pin_repo" config user.name fixture
git -C "$pin_repo" config user.email fixture@example.invalid
printf 'merge\n' > "$pin_repo/file"
git -C "$pin_repo" add file
git -C "$pin_repo" commit -qm merge
merge_sha="$(git -C "$pin_repo" rev-parse HEAD)"
printf 'pinned\n' >> "$pin_repo/file"
git -C "$pin_repo" commit -qam pin
pin_sha="$(git -C "$pin_repo" rev-parse HEAD)"
cat > "$retro/issue-prs.json" <<JSON
[{"number":301,"mergedAt":"2026-11-30T00:00:00Z","mergeCommit":{"oid":"$merge_sha"},"body":"Refs #302"}]
JSON
cat > "$retro/issue-pins.json" <<JSON
[{"timestamp":"2026-11-30T00:05:00Z","message":"PINNED $pin_sha committed=$pin_sha"}]
JSON
cat > "$retro/issues.json" <<'JSON'
[{"number":302,"state":"OPEN"}]
JSON
jq -n --arg sha "$merge_sha" '{release_close_refusals:{($sha):"acceptance-evidence-rejected"}}' \
  > "$retro/agent/state/302.json"
export ZF_LIVE_EVIDENCE_PR_FIXTURE="$retro/issue-prs.json"
export ZF_LIVE_EVIDENCE_PIN_FIXTURE="$retro/issue-pins.json"
export ZF_LIVE_EVIDENCE_JOURNAL_FIXTURE="$retro/no-journal"
export ZF_LIVE_EVIDENCE_ISSUE_FIXTURE="$retro/issues.json"
issue_now="$(python3 -c 'from datetime import datetime,timezone; print(int(datetime(2026,11,30,0,34,59,tzinfo=timezone.utc).timestamp()))')"
issue_before="$(python3 "$here/live-evidence.py" scan --state "$retro/issue-state.json" --repo fixture/engine \
  --repo-dir "$pin_repo" --runtime-dir "$retro/runtime" --agent-home "$retro/agent" --now "$issue_now")" \
  || fail 'pinned issue scan before 30 minutes failed'
jq -e '.open_issues | length == 0' <<<"$issue_before" >/dev/null \
  || fail "pinned issue alerted before 30 minutes: $issue_before"
issue_now="$(python3 -c 'from datetime import datetime,timezone; print(int(datetime(2026,11,30,0,35,0,tzinfo=timezone.utc).timestamp()))')"
issue_after="$(python3 "$here/live-evidence.py" scan --state "$retro/issue-state.json" --repo fixture/engine \
  --repo-dir "$pin_repo" --runtime-dir "$retro/runtime" --agent-home "$retro/agent" --now "$issue_now")" \
  || fail 'pinned issue scan after 30 minutes failed'
jq -e '.open_issues | length == 1 and .[0].number == 302 and .[0].pr == 301 and .[0].reason == "acceptance-evidence-rejected"' \
  <<<"$issue_after" >/dev/null || fail "open pinned issue or refusal reason was missing: $issue_after"

source "$here/incident-fingerprint.sh"
HERE="$here"
ROOT="$pin_repo"
ENGINE_INCIDENT_REPO=fixture/engine
A="$retro/runtime"
AGENT_HOME="$retro/agent"
now="$issue_now"
stamp='2026-11-30T00:35:00Z'
CHECK_ONLY=0
LOG="$retro/live-evidence.log"
STATE_JSON='{"incident_stats":{}}'
events=()
add_event() { events+=("$1|$2|$3|$4"); }
source "$here/live-evidence.sh"
live_evidence_scan
[[ "${#events[@]}" == 1 && "${events[0]}" == *'stayed open 30 minutes'* \
  && "${events[0]}" == *'close skip/fail reason: acceptance-evidence-rejected'* ]] \
  || fail "pinned issue alert omitted its reason: ${events[*]:-<none>}"
cat > "$retro/issues.json" <<'JSON'
[{"number":302,"state":"CLOSED"}]
JSON
issue_closed="$(python3 "$here/live-evidence.py" scan --state "$retro/issue-state.json" --repo fixture/engine \
  --repo-dir "$pin_repo" --runtime-dir "$retro/runtime" --agent-home "$retro/agent" --now "$issue_now")" \
  || fail 'closed pinned issue scan failed'
jq -e '.open_issues | length == 0' <<<"$issue_closed" >/dev/null \
  || fail "closed issue still alerted: $issue_closed"

echo 'live-evidence.test.sh: PASS'
