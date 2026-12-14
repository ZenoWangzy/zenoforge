#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/dashboard-views"
export PYTHONPATH="$script_dir${PYTHONPATH:+:$PYTHONPATH}"
mkdir -p "$fixture/live" "$fixture/state"
cp "$script_dir/dashboard_views.py" "$script_dir/dashboard_budget.py" "$fixture/live/"
cat > "$fixture/live/scheduler.sh" <<'SH'
#!/usr/bin/env bash
case "$DV_CASE" in
  normal)
    printf 'scheduler %s\n' "$*"
    if [[ "$*" == *dashboard* ]]; then
      printf 'window.DASH={};\n' > "$MAC_AUTOPILOT_DASHBOARD_OUTPUT"
      printf 'views-step step=dashboard status=complete rc=0 wall_s=0.001 cpu_s=0.001\n'
    elif [[ "$*" == *health* ]]; then
      printf 'views-step step=health status=complete rc=0 wall_s=0.001 cpu_s=0.001\n'
    fi
    ;;
  failed) echo 'scheduler failed'; exit 2 ;;
  stalled) trap 'echo Terminated; exit 143' TERM; sleep 30 & wait ;;
  stubborn)
    trap '' TERM
    bash -c 'trap "" TERM; exec sleep 30' &
    printf '%s\n' "$!" > "$MAC_AUTOPILOT_RUNTIME_DIR/stubborn.pid"
    wait
    ;;
  delayed) sleep 5; exec python3 "$(dirname "$0")/generator.py" ;;
  full-delayed)
    if [[ "$*" == *dashboard* ]]; then
      printf 'views-step step=dashboard event=start\n'
      sleep 1.2
      printf 'window.DASH={};\n' > "$MAC_AUTOPILOT_DASHBOARD_OUTPUT"
      printf 'views-step step=dashboard status=complete rc=0 wall_s=1.200 cpu_s=0.001\n'
    elif [[ "$*" == *health* ]]; then
      printf 'views-step step=health event=start\n'
      sleep 1.2
      printf 'views-step step=health status=complete rc=0 wall_s=1.200 cpu_s=0.001\n'
    fi
    ;;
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
printf 'scheduler log input changed\n' > "$A/scheduler.log"
DASH_NEXT=0
launch_dashboard_views
wait "$!"
[[ "$(grep -c 'scheduler --views dashboard' "$A/views.log")" == "$((dashboard_runs + 1))" ]] \
  || { echo 'a changed scheduler log did not start a render' >&2; exit 1; }
printf '{"units":[{"id":"changed"}]}\n' > "$A/units.json"
DASH_NEXT=0
launch_dashboard_views
wait "$!"
[[ "$(grep -c 'scheduler --views dashboard' "$A/views.log")" == "$((dashboard_runs + 2))" ]] \
  || { echo 'a changed dashboard input did not start a render' >&2; exit 1; }
: > "$A/views.log"
python3 "$LIVE/dashboard_views.py" full >> "$A/views.log" 2>&1
grep -q 'scheduler --views health' "$A/views.log" \
  || { echo 'a full run recomputed a dashboard with unchanged inputs' >&2; exit 1; }
if grep -q 'scheduler --views full' "$A/views.log"; then
  echo 'an unchanged full run launched the dashboard generator' >&2; exit 1
fi
grep -q 'step=dashboard status=skipped reason=inputs-unchanged' "$A/views.log" \
  || { echo 'a cached dashboard step was not recorded' >&2; exit 1; }
if grep -Ev '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\] views-run id=[0-9]+ elapsed=[0-9]+\.[0-9]+s ' "$A/views.log"; then
  echo 'a views-run line lacks its timestamp or elapsed time' >&2; exit 1
fi

: > "$A/views.log"
source "$script_dir/scheduler.d/locks-views.sh"
HERE="$fixture/live"
printf '{"units":[{"id":"full"}]}\n' > "$A/units.json"
launch_views full
wait "$!"
grep -q 'scheduler --views dashboard' "$A/views.log" \
  || { echo 'a full run did not launch an independently bounded dashboard step' >&2; exit 1; }
grep -q 'scheduler --views health' "$A/views.log" \
  || { echo 'a full run did not launch an independently bounded health step' >&2; exit 1; }
if grep -q 'scheduler --views full' "$A/views.log"; then
  echo 'a full run used one shared scheduler deadline' >&2; exit 1
fi

printf 'window.DASH={"units":[{"id":"previous"}]};\n' > "$MAC_AUTOPILOT_DASHBOARD_OUTPUT"
: > "$A/views.log"
export DV_CASE=failed
printf '{"units":[{"id":"failed"}]}\n' > "$A/units.json"
DASH_NEXT=0
launch_dashboard_views
rc=0; wait "$!" || rc=$?
[[ "$rc" == 2 ]] || { echo "failed views returned $rc" >&2; exit 1; }
sed 's/^window.DASH=//; s/;$//' "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" | jq -e \
  '.partial == true and .units[0].id == "previous"' >/dev/null \
  || { echo 'a failed scheduler did not publish a partial snapshot' >&2; exit 1; }

printf 'window.DASH={"units":[{"id":"previous"}],"partial":false};\n' > "$MAC_AUTOPILOT_DASHBOARD_OUTPUT"
: > "$A/views.log"
export DV_CASE=stalled AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS=4
printf '{"units":[{"id":"stalled"}]}\n' > "$A/units.json"
DASH_NEXT=0
launch_dashboard_views
rc=0; wait "$!" || rc=$?
[[ "$rc" == 124 ]] || { echo "stalled views returned $rc" >&2; exit 1; }
sed 's/^window.DASH=//; s/;$//' "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" | jq -e \
  '.partial == true and .units[0].id == "previous"' >/dev/null \
  || { echo 'a stalled scheduler did not publish the previous snapshot as partial' >&2; exit 1; }
partial_line="$(grep -n 'event=partial' "$A/views.log" | head -1 | cut -d: -f1)"
term_line="$(grep -n 'Terminated' "$A/views.log" | head -1 | cut -d: -f1)"
[[ -n "$partial_line" && -n "$term_line" && "$term_line" -lt "$partial_line" ]] \
  || { echo 'the partial write raced the scheduler shutdown' >&2; exit 1; }
grep -q 'event=killed' "$A/views.log" || { echo 'a killed run was not logged' >&2; exit 1; }
if grep -Ev '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\] views-run id=[0-9]+ elapsed=[0-9]+\.[0-9]+s ' "$A/views.log"; then
  echo 'a terminated views-run line lacks its timestamp or elapsed time' >&2; exit 1
fi

: > "$A/views.log"
export DV_CASE=stubborn AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS=4
printf '{"units":[{"id":"stubborn"}]}\n' > "$A/units.json"
DASH_NEXT=0
launch_dashboard_views
rc=0; wait "$!" || rc=$?
[[ "$rc" == 124 ]] || { echo "stubborn views returned $rc" >&2; exit 1; }
stubborn_wall="$(grep -m1 'event=end rc=124 .*mode=dashboard' "$A/views.log" | sed -E 's/.*wall_s=([0-9]+\.[0-9]+).*/\1/')"
python3 - "$stubborn_wall" <<'PYTHON'
import sys
assert float(sys.argv[1]) <= 4, sys.argv[1]
PYTHON
stubborn_pid="$(cat "$A/stubborn.pid")"
! kill -0 "$stubborn_pid" 2>/dev/null || { echo 'a stubborn scheduler child survived the run budget' >&2; exit 1; }

cp "$fixture/live/dashboard_budget.py" "$fixture/live/dashboard_budget_real.py"
cat > "$fixture/live/dashboard_budget.py" <<'PYTHON'
import json
import os
import time

import dashboard_budget_real

def write_partial(state):
    output = os.environ["MAC_AUTOPILOT_DASHBOARD_OUTPUT"]
    with open(output, encoding="utf-8") as source:
        text = source.read().strip()
    data = json.loads(text[len("window.DASH="):-1])
    time.sleep(2)
    dashboard_budget_real.write_partial({"A": state["A"], "data": data})
PYTHON
: > "$A/views.log"
export AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS=1
printf 'window.DASH={"units":[{"id":"slow-partial"}]};\n' > "$MAC_AUTOPILOT_DASHBOARD_OUTPUT"
DASH_NEXT=0
launch_dashboard_views
rc=0; wait "$!" || rc=$?
[[ "$rc" == 124 ]] || { echo "slow partial returned $rc" >&2; exit 1; }
slow_partial_wall="$(grep -m1 'event=end rc=124 .*mode=dashboard' "$A/views.log" | sed -E 's/.*wall_s=([0-9]+\.[0-9]+).*/\1/')"
python3 - "$slow_partial_wall" <<'PYTHON'
import sys
assert float(sys.argv[1]) <= 1.3, sys.argv[1]
PYTHON
stubborn_pid="$(cat "$A/stubborn.pid")"
! kill -0 "$stubborn_pid" 2>/dev/null || { echo 'a slow partial kept a scheduler child alive' >&2; exit 1; }
cp "$script_dir/dashboard_budget.py" "$fixture/live/dashboard_budget.py"
rm -f "$fixture/live/dashboard_budget_real.py"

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

printf 'window.DASH={"units":[{"id":"previous"}]};\n' > "$MAC_AUTOPILOT_DASHBOARD_OUTPUT"
: > "$A/views.log"
export DV_CASE=delayed AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS=8
printf '{"units":[{"id":"delayed"}]}\n' > "$A/units.json"
DASH_NEXT=0
launch_dashboard_views
rc=0; wait "$!" || rc=$?
[[ "$rc" == 124 ]] || { echo "delayed generator returned $rc" >&2; exit 1; }
sed 's/^window.DASH=//; s/;$//' "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" | jq -e \
  '.partial == true and .units[0].id == "collected"' >/dev/null \
  || { echo 'scheduler startup was excluded from the generator budget' >&2; exit 1; }
if grep -q 'event=killed' "$A/views.log"; then
  echo 'the generator did not publish its collected sections before the outer deadline' >&2; exit 1
fi

: > "$A/views.log"
export DV_CASE=full-delayed AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS=2 AUTOPI_HEALTH_RUN_LIMIT_SECONDS=2
printf '{"units":[{"id":"full-delayed"}]}\n' > "$A/units.json"
if ! python3 "$LIVE/dashboard_views.py" full >> "$A/views.log" 2>&1; then
  echo 'a full run did not receive separate dashboard and health budgets' >&2; exit 1
fi
grep -q 'output views-step step=dashboard status=complete rc=0' "$A/views.log" \
  || { echo 'the dashboard step did not finish within its budget' >&2; exit 1; }
grep -q 'output views-step step=health status=complete rc=0' "$A/views.log" \
  || { echo 'the health step did not finish within its budget' >&2; exit 1; }
grep -Eq 'views-run .* step=dashboard status=complete rc=0 wall_s=[0-9]+\.[0-9]{3} cpu_s=[0-9]+\.[0-9]{3}$' "$A/views.log" \
  || { echo 'the dashboard step views.log row lacks wall and CPU time' >&2; exit 1; }
grep -Eq 'views-run .* step=health status=complete rc=0 wall_s=[0-9]+\.[0-9]{3} cpu_s=[0-9]+\.[0-9]{3}$' "$A/views.log" \
  || { echo 'the health step views.log row lacks wall and CPU time' >&2; exit 1; }
grep -Eq 'event=end rc=0 wall_s=2\.[0-9]{3} cpu_s=[0-9]+\.[0-9]{3}' "$A/views.log" \
  || { echo 'the full run did not report total wall and CPU usage' >&2; exit 1; }
