#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
dashboard_data() { python3 "$script_dir/dashboard-test-data.py" "$1"; }
dashboard_manifest() { sed 's/^window.DASH=//; s/;$//' "$1"; }
fixture="$test_env_root/dashboard-views"
mkdir -p "$fixture/live" "$fixture/state"
cp "$script_dir/dashboard_views.py" "$script_dir/dashboard_budget.py" "$script_dir/dashboard_payload.py" "$script_dir/dashboard_overview.py" "$fixture/live/"
cat > "$fixture/live/publish.py" <<'PY'
import os
import sys
import time

import dashboard_overview
import dashboard_payload

now = time.time()
generated = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
data = {"generated": generated, "repo": "owner/repo", "partial": False,
        "units": [{"id": os.environ.get("DV_UNIT_ID", "normal")}], "workers": [],
        "overview": {"generated": generated, "status": "ok", "status_label": "正常", "signals": [], "attention": []}}
data["overview"] = dashboard_overview.build_overview(data, {}, now)
dashboard_payload.publish_dashboard(data, sys.argv[1])
PY
cat > "$fixture/live/scheduler.sh" <<'SH'
#!/usr/bin/env bash
case "$DV_CASE" in
  normal) printf 'scheduler %s\n' "$*"; python3 "$(dirname "$0")/publish.py" "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" ;;
  failed) echo 'scheduler failed'; exit 2 ;;
  stalled) trap 'echo Terminated; exit 143' TERM; sleep 30 & wait ;;
  delayed) sleep 5; exec python3 "$(dirname "$0")/generator.py" ;;
esac
SH
cat > "$fixture/live/generator.py" <<'PY'
import os
import time
import dashboard_budget

state = {"A": os.environ["MAC_AUTOPILOT_RUNTIME_DIR"], "units": [{"id": "collected"}]}
dashboard_budget.install(state)
time.sleep(30)
PY
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/state"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture"
export MAC_AUTOPILOT_DASHBOARD_OUTPUT="$fixture/state/dashboard.data.js"
printf '{"units":[]}\n' > "$fixture/state/units.json"
unset AUTOPI_DASHBOARD_BUDGET_SECONDS AUTOPI_VIEWS_INLINE
export DV_CASE=normal AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS=8
export AUTOPI_LOOP_LIBRARY_ONLY=true
source "$script_dir/loop.sh"
A="$fixture/state"; LIVE="$fixture/live"; DASH_NEXT=0
( unset AUTOPI_DASHBOARD_SECONDS DASH_NEXT; SECONDS=0; launch_dashboard_views
  [[ "$DASH_NEXT" == 180 ]] ) || { echo 'dashboard cadence does not leave time for a fresh or partial view' >&2; exit 1; }
launch_dashboard_views
wait "$!"
grep -Eq 'views-run .*event=start .*mode=dashboard .*scheduler_sha256=[a-f0-9]{64}' "$A/views.log" \
  || { echo 'dashboard views did not record the pinned scheduler fingerprint' >&2; exit 1; }
fingerprint="$(sha256sum "$fixture/live/scheduler.sh" | cut -d' ' -f1)"
grep -Fq "scheduler_sha256=$fingerprint" "$A/views.log" \
  || { echo 'the reported scheduler fingerprint does not match the pin' >&2; exit 1; }
grep -q 'scheduler --views dashboard' "$A/views.log" \
  || { echo 'the loop did not launch the pinned scheduler' >&2; exit 1; }
grep -q 'event=end rc=0' "$A/views.log" \
  || { echo 'a completed run was not logged' >&2; exit 1; }
dashboard_runs="$(grep -c 'scheduler --views dashboard' "$A/views.log")"
DASH_NEXT=0
launch_dashboard_views
wait "$!"
[[ "$(grep -c 'scheduler --views dashboard' "$A/views.log")" == "$dashboard_runs" ]] \
  || { echo 'unchanged dashboard inputs started another render' >&2; exit 1; }
grep -q 'event=skip reason=inputs-unchanged' "$A/views.log" \
  || { echo 'an unchanged dashboard input set was not logged as skipped' >&2; exit 1; }
printf '{"units":[{"id":"changed"}]}\n' > "$A/units.json"
DASH_NEXT=0
launch_dashboard_views
wait "$!"
[[ "$(grep -c 'scheduler --views dashboard' "$A/views.log")" == "$((dashboard_runs + 1))" ]] \
  || { echo 'a changed dashboard input did not start a render' >&2; exit 1; }
if grep -Ev '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\] views-run id=[0-9]+ elapsed=[0-9]+\.[0-9]+s ' "$A/views.log"; then
  echo 'a views-run line lacks its timestamp or elapsed time' >&2; exit 1
fi

: > "$A/views.log"
source "$script_dir/scheduler.d/locks-views.sh"
HERE="$fixture/live"
printf '{"units":[{"id":"full-view"}]}\n' > "$A/units.json"
launch_views full
wait "$!"
grep -q 'scheduler --views dashboard' "$A/views.log" \
  || { echo 'the full views launch did not run a separately bounded dashboard step' >&2; exit 1; }
grep -q 'scheduler --views health' "$A/views.log" \
  || { echo 'the full views launch did not run a separately bounded health step' >&2; exit 1; }

DV_UNIT_ID=previous python3 "$LIVE/publish.py" "$MAC_AUTOPILOT_DASHBOARD_OUTPUT"
previous_details_at="$(dashboard_manifest "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" | jq -r '.details_generated_at')"
: > "$A/views.log"
export DV_CASE=failed
printf '{"units":[{"id":"failed"}]}\n' > "$A/units.json"
DASH_NEXT=0
launch_dashboard_views
rc=0; wait "$!" || rc=$?
[[ "$rc" == 2 ]] || { echo "failed views returned $rc" >&2; exit 1; }
dashboard_manifest "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" | jq -e '.partial == true and .overview.status == "partial"' >/dev/null \
  && dashboard_data "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" | jq -e '.units[0].id == "previous"' >/dev/null \
  || { echo 'a failed scheduler did not preserve the previous detail snapshot as partial' >&2; exit 1; }
dashboard_manifest "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" | jq -e --arg details "$previous_details_at" '.details_generated_at == $details' >/dev/null \
  || { echo 'a failed scheduler marked the previous detail snapshot as current' >&2; exit 1; }

DV_UNIT_ID=previous python3 "$LIVE/publish.py" "$MAC_AUTOPILOT_DASHBOARD_OUTPUT"
: > "$A/views.log"
export DV_CASE=stalled AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS=4
printf '{"units":[{"id":"stalled"}]}\n' > "$A/units.json"
DASH_NEXT=0
launch_dashboard_views
rc=0; wait "$!" || rc=$?
[[ "$rc" == 124 ]] || { echo "stalled views returned $rc" >&2; exit 1; }
dashboard_manifest "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" | jq -e '.partial == true and .overview.status == "partial"' >/dev/null \
  && dashboard_data "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" | jq -e '.units[0].id == "previous"' >/dev/null \
  || { echo 'a stalled scheduler did not preserve the previous detail snapshot as partial' >&2; exit 1; }
partial_line="$(grep -n 'event=partial' "$A/views.log" | head -1 | cut -d: -f1)"
term_line="$(grep -n 'Terminated' "$A/views.log" | head -1 | cut -d: -f1)"
[[ -n "$partial_line" && -n "$term_line" && "$partial_line" -lt "$term_line" ]] \
  || { echo 'termination preceded the partial write' >&2; exit 1; }
grep -q 'event=killed' "$A/views.log" || { echo 'a killed run was not logged' >&2; exit 1; }
if grep -Ev '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\] views-run id=[0-9]+ elapsed=[0-9]+\.[0-9]+s ' "$A/views.log"; then
  echo 'a terminated views-run line lacks its timestamp or elapsed time' >&2; exit 1
fi

node - "$script_dir/dashboard.html" <<'JS' || { echo 'deferred-busy release label lost its neutral warning chip' >&2; exit 1; }
const fs = require("fs"), vm = require("vm"), html = fs.readFileSync(process.argv[2], "utf8");
const inline = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(m => m[1]);
const el = () => ({innerHTML:"",textContent:"",classList:{add(){},remove(){},contains(){return false}},style:{},addEventListener(){},setAttribute(){},removeAttribute(){},appendChild(){},remove(){},dataset:{}});
const els = {}, storage = {getItem(){return null},setItem(){}}, document = {getElementById:id => els[id] ||= el(),addEventListener(){},createElement:el,head:el(),documentElement:el(),title:""};
const ctx = {document,localStorage:storage,sessionStorage:storage,setInterval(){},setTimeout(){},innerWidth:1440,innerHeight:900,location:{reload(){}},console,Date,Math,JSON,Number,String,Object,Array,Set,encodeURIComponent};
ctx.window = ctx; ctx.scrollTo = () => {}; ctx.DASH = {front:{release:{},errors:{}},release_train:{status:"deferred-busy"}};
vm.createContext(ctx); vm.runInContext(inline[0], ctx, {filename:"dashboard.html"});
const release = ctx.__dash.MODULES.find(m => m.id === "release").render(ctx.DASH);
const warningChips = [...release.matchAll(/<span class="chip s-warn">([\s\S]*?)<\/span>/g)].map(([, chip]) => chip.replace(/<[^>]*>/g, ""));
if (!warningChips.includes("目标繁忙，下一班"))
  throw new Error(`deferred-busy chip is not target-neutral and warning styled: ${warningChips.join(", ")}`);
JS

DV_UNIT_ID=previous python3 "$LIVE/publish.py" "$MAC_AUTOPILOT_DASHBOARD_OUTPUT"
: > "$A/views.log"
export DV_CASE=delayed AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS=8
printf '{"units":[{"id":"delayed"}]}\n' > "$A/units.json"
DASH_NEXT=0
launch_dashboard_views
rc=0; wait "$!" || rc=$?
[[ "$rc" == 124 ]] || { echo "delayed generator returned $rc" >&2; exit 1; }
dashboard_manifest "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" | jq -e '.partial == true and .overview.status == "partial"' >/dev/null \
  && dashboard_data "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" | jq -e '.units[0].id == "previous"' >/dev/null \
  || { echo 'a delayed generator replaced the last complete detail snapshot' >&2; exit 1; }
if grep -q 'event=killed' "$A/views.log"; then
  echo 'the generator did not publish its collected sections before the outer deadline' >&2; exit 1
fi
