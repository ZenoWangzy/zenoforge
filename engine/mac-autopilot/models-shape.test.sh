#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
dashboard_data() { python3 "$script_dir/dashboard-test-data.py" "$1"; }
fixture="$test_env_root/models-shape"
repo="$fixture/repo"
sup="$fixture/supervisor"
runtime="$sup/autopi"
mkdir -p "$repo" "$runtime/alerts" "$fixture/bin" "$fixture/sessions" "$fixture/worker-scratch/luna"
git init -q -b main "$repo"

cat > "$fixture/bin/gh" <<'SH'
#!/usr/bin/env bash
if [[ "$1 $2" == "api search/issues" ]]; then exit 0; fi
echo '[]'
SH
cat > "$fixture/bin/ssh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$fixture/bin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$fixture/bin/gh" "$fixture/bin/ssh" "$fixture/bin/systemctl"

export MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup"
export MAC_AUTOPILOT_RUNTIME_DIR="$runtime" MAC_AUTOPILOT_DASHBOARD_OUTPUT="$fixture/dashboard.data.js"
export MAC_AUTOPILOT_COST_CACHE="$fixture/cost-cache.json" CODEX_SESSIONS_DIR="$fixture/sessions" WORKER_SCRATCH_ROOT="$fixture/worker-scratch"
export PATH="$fixture/bin:$PATH"
printf '{"units":[]}\n' > "$runtime/units.json"
# Keep the synthetic worker alive so the rendered worker module exercises its review role.
printf '{"workers":[{"pid":%s,"unit":"synthetic","type":"review","log":"missing.log"}]}\n' "$$" > "$runtime/workers.json"
printf '{"date":"2026-11-03","total":0}\n' > "$runtime/budget.json"
cp "$script_dir/config.template.json" "$runtime/config.json"
touch "$runtime/scheduler.log"

export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

fail() { echo "models-shape.test.sh: $*" >&2; exit 1; }
template="$script_dir/config.template.json"
MODEL_POLICY_FORBIDDEN_FILE=""
MODEL_POLICY_FORBIDDEN_WORDS=()

# The object is valid model-sharing configuration; the forbidden tuple must still be scanned.
CFG="$(jq '.models.implement_share={zcode:50,codex:50}
  | .models.review=["claude-opus-4-5","high"]' "$template")"
rm -f "$A/.models-policy-warned"
: > "$LOG"
set +e
warn_forbidden_model_config
warn_status=$?
set -e
(( warn_status == 0 )) || fail "model warning scan returned $warn_status"
if grep -Fq 'jqf error' "$LOG"; then fail "model warning scan logged a jq error: $(grep -F 'jqf error' "$LOG" | head -1)"; fi
grep -Fq 'models.review=claude-opus-4-5' "$LOG" \
  || fail 'model warning scan skipped the forbidden tuple'

# A malformed named tuple is skipped and the configured fallback remains selectable.
CFG="$(jq '.models.implement_share={zcode:50,codex:50}
  | .models.review={note:"not a tuple"}
  | .models.review_fallback=["gpt-6-luna","max","fast"]' "$template")"
: > "$LOG"
pick_configured_model review || fail 'review fallback was not selected after skipping a non-array tuple'
[[ "$PICK_MODEL" == gpt-6-luna ]] || fail "unexpected fallback model: $PICK_MODEL"
if grep -Fq 'jqf error' "$LOG"; then fail "named tuple lookup logged a jq error: $(grep -F 'jqf error' "$LOG" | head -1)"; fi

# Hard repairs keep the configured terra identity until its shared model-not-found cache says to use luna max.
saved_policy="$SCHED_MODEL_POLICY_JSON"
saved_model_policy_file="${MODEL_POLICY_FILE:-}"
saved_model_policy_default="$MODEL_POLICY_DEFAULT"
saved_model_policy_default_json="${MODEL_POLICY_DEFAULT_JSON:-}"
MODEL_POLICY_DEFAULT="$fixture/allowed-model-policy.json"
MODEL_POLICY_DEFAULT_JSON=""
jq '.forbidden |= map(select(. != "terra")) | del(.allow_roles.terra) | .allow_roles.sonnet += ["review_fallback"]' "$saved_model_policy_default" > "$MODEL_POLICY_DEFAULT"
SCHED_MODEL_POLICY_JSON="$(jq '.roles.production.model="gpt-6.1-terra" | .roles.production.effort="high"' "$MODEL_POLICY_DEFAULT")"
MODEL_POLICY_FILE="$fixture/review-model-policy.json"
printf '%s\n' '{"allow_roles":{"sonnet":["review_fallback"]}}' > "$MODEL_POLICY_FILE"
printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture/bin/claude"
chmod +x "$fixture/bin/claude"
CFG="$(jq '.models.hard=null | .models.implement_hotfix=["gpt-6.1-terra","high"]
  | .models.review_fallback=["claude-sonnet-5-5","high"]' "$template")"
cache="$WORKER_SCRATCH_ROOT/luna/model-not-found.cache"; rm -f "$cache"
pick_implementer '{"id":"terra-hard-repair","history":[{"stage":"hard-escalation"}]}' || fail 'hard repair has no configured model without a cache'
[[ "$PICK_MODEL" == gpt-6.1-terra && "$PICK_EFFORT" == high ]] || fail "hard repair changed its configured model without a cache ($PICK_MODEL/$PICK_EFFORT)"
printf 'gpt-6.1-terra\t%s\n' "$(( $(date +%s) + 86400 ))" > "$cache"
pick_implementer '{"id":"terra-hard-repair","history":[{"stage":"hard-escalation"}]}' || fail 'cached hard repair model was not selectable'
[[ "$PICK_MODEL" == gpt-6-luna && "$PICK_EFFORT" == max ]] || fail "cached terra hard repair must use luna max ($PICK_MODEL/$PICK_EFFORT)"
grep -Fq 'model-not-found cache swap hard-tier from=gpt-6.1-terra to=gpt-6-luna effort=max' "$LOG" || fail 'hard repair cache swap was not logged'
printf 'gpt-6.1-terra\t%s\n' "$(( $(date +%s) - 1 ))" > "$cache"
pick_implementer '{"id":"terra-hard-repair","history":[{"stage":"hard-escalation"}]}' || fail 'expired hard repair cache blocked the configured model'
[[ "$PICK_MODEL" == gpt-6.1-terra && "$PICK_EFFORT" == high ]] || fail "expired cache must restore the configured terra tuple ($PICK_MODEL/$PICK_EFFORT)"
rm -f "$cache"
printf '%s\n' '{"error":{"code":"model_not_found"}}' > "$sup/terra.worker.log"
printf '%s\n' '{"units":[{"id":"terra-hard-repair","stage":"repair-pending","history":[]}]}' > "$runtime/units.json" # a worker death writes its unit's row
jq -cn --argjson pid "$$" '{workers:[{pid:$pid,unit:"terra-hard-repair",type:"repair",log:"terra.worker.log",report:"terra-worker.md",started:"2026-11-09T00:00:00Z",provider:"codex",model:"gpt-6.1-terra"}]}' > "$WORKERS"
harvest_workers
awk -F '\t' -v now="$(date +%s)" '$1 == "gpt-6.1-terra" && $2 ~ /^[0-9]+$/ && $2 > now && $2 <= now + 86400 {found=1} END {exit !found}' "$cache" \
  || fail 'hard repair model_not_found must append the shared model/epoch TSV cache entry'
SCHED_MODEL_POLICY_JSON="$saved_policy"
MODEL_POLICY_DEFAULT="$saved_model_policy_default"
MODEL_POLICY_DEFAULT_JSON="$saved_model_policy_default_json"
if [[ -n "$saved_model_policy_file" ]]; then MODEL_POLICY_FILE="$saved_model_policy_file"; else unset MODEL_POLICY_FILE; fi
printf '{"workers":[{"pid":%s,"unit":"synthetic","type":"review","model":"gpt-6-luna","log":"missing.log"}]}\n' "$$" > "$WORKERS"

# The Python generator must carry object-shaped implement_share through its normal config output.
jq '.models.implement_share={zcode:50,codex:50} | .models.review=["gpt-6.1-terra","high"]' "$template" > "$runtime/config.json"
mkdir -p "$AGENT_HOME/mac-autopilot"
printf '%s\n' '{"max_workers":3,"daily_token_budget":42}' > "$AGENT_HOME/mac-autopilot/config.template.json"
PYTHONPATH="$script_dir" python3 "$script_dir/gen_dashboard.py"
dashboard_json="$(dashboard_data "$MAC_AUTOPILOT_DASHBOARD_OUTPUT")"
jq -e '.config.max_workers == 3 and .config.daily_token_budget == 42' <<<"$dashboard_json" >/dev/null \
  || fail 'dashboard does not report the host worker cap and budget'
printf '{}\n' > "$AGENT_HOME/mac-autopilot/config.template.json"
jq -e '.config.models.implement_share == {zcode:50,codex:50}' <<<"$dashboard_json" >/dev/null \
  || fail 'dashboard generator did not load and preserve the object-shaped model setting'
jq -e '.config.models.review[0] == "gpt-6.1-terra" and .workers[0].model == "gpt-6-luna" and any(.live_workers.items[]; .owner == "pipeline" and .model == "gpt-6-luna")' <<<"$dashboard_json" >/dev/null \
  || fail 'dashboard generator replaced the worker model with its configured role default'
printf '{"workers":[{"pid":%s,"unit":"synthetic","type":"review","log":"missing.log"}]}\n' "$$" > "$WORKERS"

# Named dashboard role values also skip malformed tuples instead of indexing an object.
jq '.models.implement_share={zcode:50,codex:50} | .models.review={note:"not a tuple"}' \
  "$template" > "$runtime/config.json"
PYTHONPATH="$script_dir" python3 "$script_dir/gen_dashboard.py"
dashboard_json="$(dashboard_data "$MAC_AUTOPILOT_DASHBOARD_OUTPUT")"
jq -e '.config.models.implement_share == {zcode:50,codex:50}
  and .workers[0].model == "-"' <<<"$dashboard_json" >/dev/null \
  || fail 'dashboard did not skip the malformed role tuple'

# Render the actual dashboard worker module with generated data to exercise its JS .models reader.
dashboard_data "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" > "$fixture/dashboard-detail.json"
node - "$script_dir/dashboard.html" "$fixture/dashboard-detail.json" <<'JS'
const fs = require("fs"), vm = require("vm");
const [html, dataPath] = process.argv.slice(2);
const src = fs.readFileSync(html, "utf8");
const inline = [...src.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(m => m[1]);
if (inline.length !== 1) throw new Error("expected one inline dashboard script");
const D = JSON.parse(fs.readFileSync(dataPath, "utf8").replace(/^window\.DASH=/, "").replace(/;\s*$/, ""));
const el = () => ({innerHTML: "", textContent: "", classList: {add() {}, remove() {}, contains() { return false; }},
  style: {}, addEventListener() {}, setAttribute() {}, removeAttribute() {}, appendChild() {}, remove() {}, dataset: {}});
const els = {}, store = {};
const storage = {getItem: k => (k in store ? store[k] : null), setItem: (k, v) => { store[k] = String(v); }};
const document = {getElementById: id => (els[id] = els[id] || el()), addEventListener() {}, createElement: el,
  head: el(), documentElement: el(), title: ""};
const ctx = {document, localStorage: storage, sessionStorage: storage, setInterval() {}, setTimeout() {}, innerWidth: 1440,
  innerHeight: 900, location: {reload() {}}, console, Date, Math, JSON, Number, String, Object, Array, Set, encodeURIComponent};
ctx.window = ctx; ctx.scrollTo = () => {}; ctx.DASH = D;
vm.createContext(ctx);
vm.runInContext(inline[0], ctx, {filename: "dashboard.html"});
const workers = ctx.__dash.MODULES.find(module => module.id === "workers");
if (!workers) throw new Error("workers dashboard module is missing");
const rendered = workers.render(D);
if (!rendered.includes("质检员") || rendered.includes("implement_share") || rendered.includes("[object Object]"))
  throw new Error("dashboard model tags did not skip the object-shaped model setting");
console.log("models-shape.test.sh: dashboard JS model rendering PASS");
JS

node --input-type=module - "$script_dir/../focused-test-paths.mjs" <<'JS'
import { pathToFileURL } from "node:url";
const mapFile = process.argv[2];
const { RELATED_TESTS } = await import(pathToFileURL(mapFile));
const regression = "engine/mac-autopilot/models-shape.test.sh";
for (const source of [
  "engine/mac-autopilot/scheduler.d/models.sh",
  "engine/mac-autopilot/gen_dashboard.py",
  "engine/mac-autopilot/dashboard.html",
]) {
  if (!RELATED_TESTS.get(source)?.includes(regression))
    throw new Error(`${source} does not select ${regression}`);
}
console.log("models-shape.test.sh: focused-test map PASS");
JS

echo "models-shape.test.sh: PASS"
