#!/usr/bin/env bash
# station_health.py: a station with work waiting and nothing out for longer than its bound is STALLED and alerts;
# a station with nothing waiting is OK however long it was idle; a paused pipeline is PAUSED and alerts nothing.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fail() { echo "not ok - station-health.test.sh: $*" >&2; jq -c .stations.review "$R/station-health.json" >&2 || true; exit 1; }
NOW=2026-11-07T06:00:00Z
R="$test_env_root/runtime"; mkdir -p "$R/alerts" "$AGENT_HOME/state" "$AGENT_HOME/logs"
STATION_DEPLOYMENTS="$test_env_root/empty-deployments.json"
STATION_DEPLOYMENT_STATUSES="$test_env_root/deployment-statuses.json"
echo '[]' > "$STATION_DEPLOYMENTS"
echo '[{"state":"success","created_at":"2026-11-07T05:00:00Z"}]' > "$STATION_DEPLOYMENT_STATUSES"
export STATION_DEPLOYMENTS STATION_DEPLOYMENT_STATUSES
cat > "$test_env_bin/gh" <<'GH'
#!/usr/bin/env bash
case "$2" in
  */deployments\?environment=production\&per_page=20) cat "$STATION_DEPLOYMENTS" ;;
  */deployments/*/statuses) cat "$STATION_DEPLOYMENT_STATUSES" ;;
  *) echo "unexpected fake gh call: $*" >&2; exit 2 ;;
esac
GH
chmod +x "$test_env_bin/gh"

# Shapes follow the live ledger, state files, triage logs, advisor results and scheduler.log.
python3 - "$R" "$AGENT_HOME" <<'PY'
import json, os, sys
R, H = sys.argv[1:]
def u(id, stage, hist, **extra):
    return {"id": id, "stage": stage, "history": [{"stage": s, "at": a, "result": ""} | ({"work_type": w} if w else {}) for s, a, w in hist], **extra}
units = [
    # review: pending since 03:00, last review verdict 02:00 -> 180 min with work waiting, bound 60
    u("issue-1", "review-pending", [("write-start", "2026-11-07T02:20:00Z", "implement"), ("write-end", "2026-11-07T02:50:00Z", None), ("pr-opened", "2026-11-07T03:00:00Z", None)]),
    u("issue-2", "merged", [("review-approve", "2026-11-07T01:55:00Z", None), ("review-approve", "2026-11-07T02:00:00Z", None)]),
    # repair: idle since 2026-11-01, nothing waits
    u("issue-3", "merged", [("write-start", "2026-11-01T10:00:00Z", "repair"), ("write-end", "2026-11-01T10:30:00Z", None)]),
    # implement: idle for days, a ticket entered the buffer 5 min ago -> not a stall yet
    u("issue-4", "implement-pending", [("write-start", "2026-11-02T10:00:00Z", "implement"), ("write-end", "2026-11-02T10:30:00Z", None), ("unblocked", "2026-11-07T05:55:00Z", None)]),
    # merge/CI: ci-ready 20 min after the previous event
    u("issue-5", "ready-to-merge", [("review-approve", "2026-11-07T01:00:00Z", None), ("ci-ready", "2026-11-07T01:20:00Z", None), ("slot-sync", "2026-11-07T05:50:00Z", None)], ci_wip_wait="abc"),
]
json.dump({"units": units}, open(f"{R}/units.json", "w"))
def state(n, **kw): json.dump(kw, open(f"{H}/state/{n}.json", "w"))
state(10, state="needs-triage", state_changed_at="2026-11-07T04:00:00Z")
state(11, state="needs-advisor", state_changed_at="2026-11-07T04:00:00Z")
state(12, state="ready-for-agent", state_changed_at="2026-11-07T05:30:00Z")
state(1, state="ready-for-agent", state_changed_at="2026-11-07T05:30:00Z")  # has issue-1: not waiting at intake
state(13, state="awaiting-release", deploy_state="pending", state_changed_at="2026-11-01T01:00:00Z")
state(14, state="awaiting-release", deploy_state="deployed", state_changed_at="2026-11-07T01:00:00Z")
open(f"{H}/logs/triage-triage-batch-20261107T050000Z-1.log", "w").write("tick_id=x\napplied_count=2\n")
json.dump({"tick": "a", "recorded_at": "2026-11-07T05:30:00Z", "outcome": "completed", "applied_count": 3}, open(f"{H}/logs/advisor-batch-20261107T053000Z.result.json", "w"))
json.dump({"tick": "b", "recorded_at": "2026-11-07T05:40:00Z", "outcome": "job-failed", "applied_count": 0}, open(f"{H}/logs/advisor-batch-20261107T054000Z.result.json", "w"))
open(f"{R}/scheduler.log", "w").write(
    "[2026-11-07T05:30:00Z] dispatch claim=owned issue=1 mode=fresh reason=initial pid=7 type=review unit=issue-1\n"
    "[2026-11-07T05:31:00Z] dispatch claim=owned issue=1 mode=fresh reason=initial pid=8 type=implement unit=issue-1\n")
PY
jq -n --argjson created_at "$(date -u -d "$NOW" +%s)" \
  '{schema:1,created_at:$created_at,complete:true,issues:[{number:13,state:"OPEN"},{number:14,state:"OPEN"}]}' \
  > "$R/awaiting-release-census.json"
touch -d "$NOW - 1 hour" "$AGENT_HOME/logs/triage-triage-batch-20261107T050000Z-1.log"
run() { python3 "$here/health-live-fixture.py" station_health --runtime "$R" --agent-home "$AGENT_HOME" --pause-file "$AGENT_HOME/PAUSE" --now "$NOW" --alert; }
field() { jq -r ".stations.$1.$2" "$R/station-health.json"; }

run
jq -e '.release_queue.available == true and .release_queue.waiting == 2
  and .release_queue.merged_not_deployed.count == null
  and .release_queue.deployed_not_closed.count == null' "$R/station-health.json" >/dev/null \
  || fail 'missing live proof keeps the census count and marks ancestry splits NO-DATA'
grep -Fq 'release queue: waiting=2' "$R/station-health.txt" || fail 'release queue report omitted the census count'
grep -Fq 'merged-not-deployed=NO-DATA deployed-not-closed=NO-DATA' "$R/station-health.txt" \
  || fail 'release queue report guessed ancestry-dependent split counts'
[[ "$(field review status)" == STALLED && "$(field review waiting)" == 1 && "$(field review stall_min)" == 180.0 ]] || fail 'review should be STALLED at 180 min'
[[ "$(field review out_24h)" == 3 && "$(field review last_out)" == 2026-11-07T02:00:00Z ]] || fail 'review out counts'
grep -q 'STATION-STALLED station=review waiting=1 stall-min=180 bound-min=60 last-out=2026-11-07T02:00:00Z' "$R/alerts/node-health.md" || fail 'no review alert line'
echo 'ok - stalled station reports and alerts'

[[ "$(field repair status)" == OK && "$(field repair waiting)" == 0 && "$(field repair stall_min)" == 0.0 ]] || fail 'idle repair with nothing waiting must be OK'
[[ "$(field implement status)" == OK && "$(field implement stall_min)" == 5.0 ]] || fail 'a fresh item after a long idle is not a stall'
[[ "$(field merge waiting)" == 0 && "$(field ci waiting)" == 1 ]] || fail 'a CI-slot wait belongs to the CI buffer, not merge'
[[ "$(field intake waiting)" == 1 && "$(field triage waiting)" == 1 && "$(field advisor waiting)" == 1 && "$(field release waiting)" == 2 ]] || fail 'buffer counts'
[[ "$(field triage out_24h)" == 2 && "$(field advisor out_24h)" == 3 && "$(field advisor out_1h)" == 3 ]] || fail 'triage/advisor outs (failed advisor job is not an out)'
[[ "$(field triage status)" == OK && "$(field advisor status)" == OK && "$(field release status)" == STALLED ]] || fail 'statuses'
[[ "$(grep -c STATION-STALLED "$R/alerts/node-health.md")" == 2 ]] || fail 'only review and release alert'
echo 'ok - idle station with nothing waiting is OK'

run
[[ "$(grep -c STATION-STALLED "$R/alerts/node-health.md")" == 2 ]] || fail 'the same hour must not alert twice'
jq -e '.admission_gaps.review.n == 1 and .admission_gaps.review.p50 == 150 and .admission_gaps.ci.p50 == 20' "$R/station-health.json" >/dev/null || fail 'review gap comes from the live dispatch line; ci gap from ci-ready'
grep -q '^review ' "$R/station-health.txt" || fail 'text view missing'
echo 'ok - admission gaps and repeat alert suppression'

: > "$R/alerts/node-health.md"
echo '{"reason":"test"}' > "$AGENT_HOME/PAUSE"
run
[[ "$(field review status)" == PAUSED && "$(field release status)" == PAUSED ]] || fail 'pause should report PAUSED'
[[ ! -s "$R/alerts/node-health.md" ]] || fail 'PAUSED must raise no alert'
echo 'ok - pause reports PAUSED and raises no alert'

# Intake held: a pass that took nothing on purpose is HELD, not STALLED, until the hold is 2 x the bound (90 -> 180 min) old.
R="$test_env_root/runtime-held"; H="$test_env_root/home-held"; mkdir -p "$R/alerts" "$H/state" "$H/logs"
echo '{"units":[]}' > "$R/units.json"
echo '{"state":"ready-for-agent","state_changed_at":"2026-11-07T01:00:00Z"}' > "$H/state/20.json"
run() { python3 "$here/health-live-fixture.py" station_health --runtime "$R" --agent-home "$H" --pause-file "$H/PAUSE" --now "$NOW" --alert; }
stalls() { grep -c 'STATION-STALLED station=intake ' "$R/alerts/node-health.md" || true; }
run
[[ "$(field intake status)" == STALLED && "$(stalls)" == 1 ]] || fail 'no marker: intake with a 300 min wait must stay STALLED and alert'
: > "$R/alerts/node-health.md"
echo 2026-11-07T04:20:00Z > "$R/intake-held-since"
run
[[ "$(field intake status)" == HELD && "$(stalls)" == 0 ]] || fail 'a hold younger than 2 x bound must be HELD with no alert'
grep -q '^intake  *HELD' "$R/station-health.txt" || fail 'text view must show HELD'
echo 2026-11-07T02:00:00Z > "$R/intake-held-since"
touch "$R/intake-held-since"  # a fresh file time must not restart the clock: the hold start is the content
run
[[ "$(field intake status)" == STALLED && "$(stalls)" == 1 ]] || fail 'a hold older than 2 x bound must be STALLED and alert, measured from its start'
echo 'ok - held intake is HELD under 2 x bound and STALLED past it'

rm "$R/intake-held-since"; : > "$R/alerts/node-health.md"
# A re-entry to an existing unit (hold-handoff) is intake output, not only a unit's first history row.
jq -n '{units: [{id:"issue-30", stage:"implement-pending", history:[{stage:"pr-opened", at:"2026-11-06T01:00:00Z"}, {stage:"hold-handoff", at:"2026-11-07T05:50:00Z"}]}]}' > "$R/units.json"
run
[[ "$(field intake out_1h)" == 1 && "$(field intake last_out)" == 2026-11-07T05:50:00Z && "$(field intake status)" == OK ]] || fail 'hold-handoff must count as an intake out'
echo 'ok - hold-handoff counts as intake output'

R="$test_env_root/runtime-held-by"; H="$test_env_root/home-held-by"; mkdir -p "$R/alerts" "$H/state" "$H/logs"
cat > "$R/units.json" <<'JSON'
{"units":[
  {"id":"issue-31","stage":"ready-to-merge","history":[{"stage":"ci-ready","at":"2026-11-07T01:10:00Z"}]},
  {"id":"issue-32","stage":"ready-to-merge","history":[{"stage":"ci-ready","at":"2026-11-07T01:20:00Z"}]},
  {"id":"issue-33","stage":"ready-to-merge","history":[{"stage":"ci-ready","at":"2026-11-07T01:30:00Z"}]},
  {"id":"issue-34","stage":"review-pending","history":[{"stage":"pr-opened","at":"2026-11-07T01:40:00Z"}]},
  {"id":"issue-35","stage":"review-pending","history":[{"stage":"pr-opened","at":"2026-11-07T01:50:00Z"}]},
  {"id":"issue-36","stage":"merged","history":[{"stage":"merged","at":"2026-11-07T00:20:00Z"}]},
  {"id":"issue-37","stage":"merged","history":[{"stage":"review-approve","at":"2026-11-07T03:00:00Z"}]}
]}
JSON
echo '{"state":"ready-for-agent","state_changed_at":"2026-11-07T01:00:00Z"}' > "$H/state/40.json"
for n in 41 42 43 44; do echo '{"state":"needs-triage","state_changed_at":"2026-11-07T01:00:00Z"}' > "$H/state/$n.json"; done
echo 2026-11-07T02:00:00Z > "$R/intake-held-since"
cat > "$R/scheduler.log" <<'LOG'
[2026-11-07T05:40:00Z] intake held: startable pending 8 meets target 8 (live 0 max 8)
[2026-11-07T05:50:00Z] intake held: 23 units upstream (max_upstream 16)
[2026-11-07T05:52:00Z] intake held: backlog 18 >= 16 (blocked-prerequisite=8 main-red=10)
LOG
run
jq -e '.stations.intake | .status == "STALLED" and .held_by == "merge" and .hold_reason == "[2026-11-07T05:52:00Z] intake held: backlog 18 >= 16 (blocked-prerequisite=8 main-red=10)"' "$R/station-health.json" >/dev/null || fail 'backlog-held intake must identify the downstream station and latest hold line'
grep -Fq 'held-by=merge held-by-last-out=2026-11-07T00:20:00Z' "$R/alerts/node-health.md" || fail 'intake alert must name merge and its last output'
grep -Fq 'intake held: backlog 18 >= 16 (blocked-prerequisite=8 main-red=10)' "$R/station-health.txt" || fail 'text view must include the backlog hold reason'
printf '%s\n' '[2026-11-07T05:53:00Z] intake held: could not count factory-clearable backlog' >> "$R/scheduler.log"
run
jq -e '.stations.intake.hold_reason == "[2026-11-07T05:53:00Z] intake held: could not count factory-clearable backlog"' "$R/station-health.json" >/dev/null || fail 'a failed backlog count must remain visible as the intake hold reason'

echo 2026-11-07T05:00:00Z > "$R/intake-held-since"
: > "$R/alerts/node-health.md"
run
jq -e '.stations.intake | .status == "HELD" and .held_by == "merge"' "$R/station-health.json" >/dev/null || fail 'a recent WIP hold must still identify its downstream station'
[[ "$(stalls)" == 0 ]] || fail 'a recent WIP hold must not alert'

jq '.units += [{"id":"issue-38","stage":"review-pending","history":[{"stage":"pr-opened","at":"2026-11-07T02:00:00Z"}]}]' "$R/units.json" > "$R/units-next.json"
mv "$R/units-next.json" "$R/units.json"
run
[[ "$(field intake held_by)" == merge ]] || fail 'the oldest last output must break a waiting-count tie'
jq '.units += [{"id":"issue-45","stage":"repair-pending","history":[{"stage":"pr-opened","at":"2026-11-07T02:00:00Z"}]}, {"id":"issue-46","stage":"repair-pending","history":[{"stage":"pr-opened","at":"2026-11-07T02:00:00Z"}]}, {"id":"issue-47","stage":"repair-pending","history":[{"stage":"pr-opened","at":"2026-11-07T02:00:00Z"}]}]' "$R/units.json" > "$R/units-next.json"
mv "$R/units-next.json" "$R/units.json"
run
[[ "$(field intake held_by)" == repair && "$(field intake held_by_last_out)" == null ]] || fail 'a station with no output must be oldest in a waiting-count tie'
jq '.units += [{"id":"issue-39","stage":"review-pending","history":[{"stage":"pr-opened","at":"2026-11-07T02:00:00Z"}]}]' "$R/units.json" > "$R/units-next.json"
mv "$R/units-next.json" "$R/units.json"
run
[[ "$(field intake held_by)" == review ]] || fail 'the largest downstream buffer must win before last-output age'

echo '{"units":[]}' > "$R/units.json"
echo 2026-11-07T02:00:00Z > "$R/intake-held-since"
run
jq -e '.stations.intake | .status == "STALLED" and .held_by == null' "$R/station-health.json" >/dev/null || fail 'no downstream wait must not name an unrelated station'
grep -Fq 'held-by=unknown held-by-last-out=unknown' "$R/alerts/node-health.md" || fail 'an unknown downstream station must remain visible in the alert'
echo 2026-11-07T05:55:00Z > "$R/intake-held-since"
run
jq -e '.stations.intake.hold_reason == null' "$R/station-health.json" >/dev/null || fail 'a previous hold reason must not be reused'
printf '%s\n' '[2026-11-07T05:57:00Z] intake held: startable pending 8 meets target 8 (live 0 max 8)' >> "$R/scheduler.log"
run
jq -e '.stations.intake.hold_reason == "[2026-11-07T05:57:00Z] intake held: startable pending 8 meets target 8 (live 0 max 8)"' "$R/station-health.json" >/dev/null || fail 'the pending-target hold reason must be retained'
printf '%s\n' '[2026-11-07T05:59:00Z] intake held: 32 total units upstream (ceiling 32)' '[2026-11-07T06:01:00Z] intake held: 24 units upstream (max_upstream 16)' >> "$R/scheduler.log"
run
jq -e '.stations.intake.hold_reason == "[2026-11-07T05:59:00Z] intake held: 32 total units upstream (ceiling 32)"' "$R/station-health.json" >/dev/null || fail 'the latest nonfuture WIP reason must match the current hold'
mv "$R/intake-held-since" "$R/finished-hold"
run
jq -e '.stations.intake | has("held_by") | not' "$R/station-health.json" >/dev/null || fail 'an ended hold must not name a holding station'
echo 'ok - WIP holds identify the largest downstream buffer and its last output'

# A release batch that deployed but closed nothing (closed=[]) is one release out, same as release-retained.
R="$test_env_root/runtime-closer-empty"; H="$test_env_root/home-closer-empty"; mkdir -p "$R/alerts" "$H/state" "$H/logs"
echo '{"units":[]}' > "$R/units.json"
echo '{"state":"awaiting-release","deploy_state":"pending","state_changed_at":"2026-11-07T01:00:00Z"}' > "$H/state/21.json"
printf '[2026-11-07T05:00:00Z] release-closer: deployed=%s closed=[] awaiting-release=[]\n' "$(printf 'c%.0s' {1..40})" > "$R/alerts/events.md"
run
[[ "$(jq -r .stations.release.last_out "$R/station-health.json")" == 2026-11-07T05:00:00Z && "$(field release out_24h)" == 1 ]] || fail 'closer with closed=[] must count as one release out'
echo 'ok - empty release-closer is one release out'

# Intake waiting is what its candidate walk kept: a closed or skip-labelled issue whose state file still says
# ready-for-agent is not waiting. Without the cache, every ready-for-agent state counts (the old view).
R="$test_env_root/runtime-candidates"; H="$test_env_root/home-candidates"; mkdir -p "$R/alerts" "$H/state" "$H/logs"
echo '{"units":[]}' > "$R/units.json"
echo '{"state":"ready-for-agent","state_changed_at":"2026-11-06T01:00:00Z"}' > "$H/state/4409.json"
echo '{"state":"ready-for-agent","state_changed_at":"2026-11-06T02:00:00Z"}' > "$H/state/4799.json"
echo '{"state":"ready-for-agent","state_changed_at":"2026-11-07T01:00:00Z"}' > "$H/state/5563.json"
run() { python3 "$here/health-live-fixture.py" station_health --runtime "$R" --agent-home "$H" --pause-file "$H/PAUSE" --now "$NOW"; }
run
[[ "$(field intake waiting)" == 3 ]] || fail 'without an intake candidate cache every ready-for-agent state must count'
jq -cn --argjson at 1794030600 '{created_at: $at, schema: 4, rows: "5563\tpr\tTitle\t[\"enhancement\",\"ready-for-agent\"]\tZ2Fyb2Jh"}' > "$R/intake-candidates.json"
run
[[ "$(field intake waiting)" == 1 && "$(field intake oldest_wait_min)" == 300.0 ]] || fail 'only the open, eligible #5563 may count as intake waiting'
echo 'ok - intake waiting counts only the candidates intake walks'

# A candidates file older than the intake stall bound (90 min) means intake stopped writing it: the count falls back to
# every ready-for-agent state, so a dead intake still raises its stall.
jq -cn --argjson at 1794024000 '{created_at: $at, schema: 4, rows: "5563\tpr\tTitle\t[\"enhancement\",\"ready-for-agent\"]\tZ2Fyb2Jh"}' > "$R/intake-candidates.json"
run
[[ "$(field intake waiting)" == 3 ]] || fail 'a stale candidates file must fall back to the full ready-for-agent count'
echo 'ok - a stale intake candidates file falls back to every ready-for-agent state'

# Release outs include verified production deployments, while a closer for that SHA remains the counted source.
run_release_fixture() {
  python3 "$here/health-live-fixture.py" station_health --runtime "$R" --agent-home "$H" --pause-file "$H/PAUSE" --now "$NOW"
}
SHA="$(printf 'd%.0s' {1..40})"
SHA_PREFIX="$(printf 'd%.0s' {1..7})"
R="$test_env_root/runtime-release-deployments"; H="$test_env_root/home-release-deployments"
mkdir -p "$R/alerts" "$H/state" "$H/logs"
echo '{"units":[]}' > "$R/units.json"
echo '[]' > "$STATION_DEPLOYMENTS"
run_release_fixture
[[ "$(jq -r '.stations.release.out_24h' "$R/station-health.json")" == 0 && "$(jq -r '.stations.release.last_out' "$R/station-health.json")" == null ]] || fail 'no deployment records must leave release outputs empty'
jq -e '.stations.release | has("out_detail") | not' "$R/station-health.json" >/dev/null || fail 'empty release output must retain the old shape'
echo 'ok - no deployment records leave release output unchanged'

jq -n --arg sha "$SHA" --arg at "2026-11-07T05:00:00Z" '[{id:501,sha:$sha,created_at:$at,payload:{workflow_run:{name:"Synthetic release on runner-fixture",path:".github/workflows/synthetic-release.yml",status:"completed",conclusion:"success",inputs:{dry_run:false}}}}]' > "$R/deployments.json"
STATION_DEPLOYMENTS="$R/deployments.json"
run_release_fixture
[[ "$(jq -r '.stations.release.out_24h' "$R/station-health.json")" == 1 && "$(jq -r '.stations.release.last_out' "$R/station-health.json")" == 2026-11-07T05:00:00Z && "$(jq -r '.stations.release.out_detail[0].source' "$R/station-health.json")" == production-deployment ]] || fail 'a successful non-dry-run release deployment without a closer must count once with its source'
grep -Fq 'source=production-deployment' "$R/station-health.txt" || fail 'text detail must name the production deployment source'
echo 'ok - successful production deployment without a closer counts once'

printf '%s\n' "[2026-11-07T05:30:00Z] release-closer: deployed=$SHA_PREFIX closed=[202]" > "$R/alerts/events.md"
run_release_fixture
[[ "$(jq -r '.stations.release.out_24h' "$R/station-health.json")" == 1 && "$(jq -r '.stations.release.last_out' "$R/station-health.json")" == 2026-11-07T05:30:00Z && "$(jq -r '.stations.release.out_detail[0].source' "$R/station-health.json")" == release-closer ]] || fail 'a closer and deployment record for the same SHA must count once from the closer'
echo 'ok - closer wins over deployment record for the same SHA'

: > "$R/alerts/events.md"
jq -n --arg sha "$SHA" --arg at "2026-11-07T05:00:00Z" '[{id:502,sha:$sha,created_at:$at,payload:{workflow_run:{name:"Synthetic release on runner-fixture",path:".github/workflows/synthetic-release.yml",status:"completed",conclusion:"failure",inputs:{dry_run:false}}}}]' > "$R/deployments.json"
run_release_fixture
[[ "$(jq -r '.stations.release.out_24h' "$R/station-health.json")" == 0 ]] || fail 'a successful deployment status with a failed workflow run must not count'
jq -n --arg sha "$SHA" --arg at "2026-11-07T05:00:00Z" '[{id:503,sha:$sha,created_at:$at,payload:{workflow_run:{name:"Synthetic release on runner-fixture",path:".github/workflows/synthetic-release.yml",status:"completed",conclusion:"success",inputs:{dry_run:true}}}}]' > "$R/deployments.json"
run_release_fixture
[[ "$(jq -r '.stations.release.out_24h' "$R/station-health.json")" == 0 ]] || fail 'a dry-run release workflow must not count as a deployment out'
echo 'ok - failed and dry-run workflow deployments do not count'

jq -n --arg sha "$SHA" --arg at "2026-11-07T05:00:00Z" '[{id:504,sha:$sha,created_at:$at,payload:{reconciled:true,image_shas:{service:$sha},images:{service:"sha256:fixture"}}}]' > "$R/deployments.json"
run_release_fixture
[[ "$(jq -r '.stations.release.out_24h' "$R/station-health.json")" == 1 && "$(jq -r '.stations.release.out_detail[0].source' "$R/station-health.json")" == production-readback ]] || fail 'a production image readback must count as the stronger proof'
echo 'ok - reconciled production readback counts as the stronger proof'
