#!/usr/bin/env bash
# dashboard.html 的模块视图：左侧每个模块都能对真实数据（运行目录的 dashboard.data.js）、空数据、
# 以及"每块数据都不可用"的数据渲染出来，不抛 JS 错误、不漏出 undefined / NaN；总览每个模块一张状态卡；
# 有标准的数字画成带健康线 / 不健康线的子弹条；host.github_net_failures_per_hour 出现在主机模块。
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fail() { echo "dashboard-modules.test.sh: $*" >&2; exit 1; }
command -v node >/dev/null || fail "node is required"

# 运行目录的真实数据：显式指定，或主 checkout（worktree 时取 git common dir 的上一级）的 .scratch-supervisor/autopi
live="${DASHBOARD_LIVE_DATA:-}"
if [[ -z "$live" ]]; then
  common="$(git -C "$script_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
  for root in "$(git -C "$script_dir" rev-parse --show-toplevel 2>/dev/null || true)" "${common%/.git}"; do
    [[ -n "$root" && -s "$root/.scratch-supervisor/autopi/dashboard.data.js" ]] && { live="$root/.scratch-supervisor/autopi/dashboard.data.js"; break; }
  done
fi
# 复制一份再读：生成器每拍原地重写，读到半截会误报
snap="$test_env_root/live.data.js"
if [[ -n "$live" && -s "$live" ]]; then cp "$live" "$snap"; else : > "$snap"; echo "dashboard-modules.test.sh: no live dashboard.data.js here; empty and synthetic data only" >&2; fi

node - "$script_dir/dashboard.html" "$snap" "$script_dir/fixtures/dashboard-truth.data.js" "$script_dir/fixtures/dashboard-peers.data.js" <<'JS'
const fs = require("fs"), vm = require("vm");
const [html, dataPath, truthFixturePath, peerFixturePath] = process.argv.slice(2);
const src = fs.readFileSync(html, "utf8");
const inline = [...src.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(m => m[1]);
if (inline.length !== 1) throw new Error("expected one inline script, got " + inline.length);
if (!/<script src="dashboard\.data\.js"><\/script>/.test(src)) throw new Error("page no longer loads dashboard.data.js");
if (/https?:\/\/[^"'\s]*\.(?:js|css)\b|fonts\.googleapis|<link[^>]+stylesheet/i.test(src)) throw new Error("page pulls an external script, stylesheet or font");

function load(D) {
  const el = () => ({innerHTML: "", textContent: "", classList: {add() {}, remove() {}, contains() { return false; }}, style: {},
    addEventListener() {}, setAttribute() {}, removeAttribute() {}, appendChild() {}, remove() {}, dataset: {}});
  const els = {}, store = {};
  const storage = {getItem: k => (k in store ? store[k] : null), setItem: (k, v) => { store[k] = String(v); }};
  const document = {getElementById: id => (els[id] = els[id] || el()), addEventListener() {}, createElement: el,
    head: el(), documentElement: el(), title: ""};
  const ctx = {document, localStorage: storage, sessionStorage: storage, setInterval() {}, setTimeout() {}, innerWidth: 1440, innerHeight: 900,
    location: {reload() {}}, console, Date, Math, JSON, Number, String, Object, Array, Set, encodeURIComponent};
  ctx.window = ctx; ctx.scrollTo = () => {}; ctx.DASH = D;
  vm.createContext(ctx);
  vm.runInContext(inline[0], ctx, {filename: "dashboard.html"});
  return {ctx, els};
}
const BAD_TEXT = /undefined|NaN|\[object Object\]|此模块渲染出错/;
function renderAll(name, D) {
  const {ctx, els} = load(D);
  const {MODULES, renderModule} = ctx.__dash;
  const out = {};
  for (const m of MODULES) {
    let html, sum;
    try { html = m.render(D); sum = m.sum(D); }
    catch (e) { throw new Error(`${name}: module ${m.id} threw: ${e.stack}`); }
    if (typeof html !== "string" || html.length < 40) throw new Error(`${name}: module ${m.id} rendered nothing`);
    const hit = html.replace(/data-tip="[^"]*"/g, "").match(BAD_TEXT);
    if (hit) throw new Error(`${name}: module ${m.id} shows "${hit[0]}": …${html.slice(Math.max(0, hit.index - 160), hit.index + 80)}…`);
    if (!["ok","warn","bad","none","OK","WARN","UNHEALTHY","NO-DATA","N/A"].includes(sum.s)) throw new Error(`${name}: module ${m.id} summary status ${sum.s}`);
    renderModule(m.id);
    if (BAD_TEXT.test(els.view.innerHTML)) throw new Error(`${name}: renderModule(${m.id}) failed in the shell`);
    if (!els.nav.innerHTML.includes(`data-m="${m.id}"`)) throw new Error(`${name}: nav lacks ${m.id}`);
    out[m.id] = html;
  }
  return {out, MODULES};
}

// 1. 空数据：每个模块都给空态而不是抛错
renderAll("empty", {});

const unknownReleaseData = {units: [{id:"pr-unknown", journey:{status:"release-unknown", age_min:0, since_min:0, split_min:{}, rounds:0}}],
  front:{release:{prod_sha:null}, errors:{}}, release_train:{}};
const unknownReleaseView = load(unknownReleaseData);
const ordersHtml = unknownReleaseView.ctx.__dash.MODULES.find(m=>m.id==="orders").render(unknownReleaseData);
const releaseHtml = unknownReleaseView.ctx.__dash.MODULES.find(m=>m.id==="release").render(unknownReleaseData);
if (!ordersHtml.includes("未测")) throw new Error("unknown unit release state is not shown as 未测");
if (!releaseHtml.includes("未测")) throw new Error("unknown production SHA is not shown as 未测");

// A paused pipeline must remain visible while its last scorecard sample ages past the stale bound.
const sampledAt = new Date(Date.now() - 901000).toISOString();
const pausedStale = {generated: new Date().toISOString(), config: {tick_seconds: 120}, standards: {
  generated_at: sampledAt, source_commit: "a1b2c3d4e5f67890", paused: {since: "2026-10-26T08:15:00Z", reason: "refactor"}, metrics: []
}};
const pausedView = load(pausedStale);
pausedView.ctx.__dash.renderModule("overview");
const header = pausedView.els.fresh.innerHTML;
for (const detail of ["评分已过期", "运行版本", "未知", "Zenoforge 工厂暂停", "10-26 08:15 UTC", "refactor"])
  if (!header.includes(detail)) throw new Error(`paused stale scorecard header lacks ${detail}: ${header}`);
if (header.includes("a1b2c3d4e5f6")) throw new Error(`runtime version fell back to the old scorecard pin: ${header}`);

const truthContext = {window: {}};
vm.runInNewContext(fs.readFileSync(truthFixturePath, "utf8"), truthContext, {filename: truthFixturePath});
const truth = truthContext.window.DASH;
if (!truth || !Array.isArray(truth.repo_sections) || !truth.repo_sections[0]?.counts || !truth.repo_sections[0]?.workers || !truth.repo_sections[0]?.waiters || !Object.prototype.hasOwnProperty.call(truth.repo_sections[0], "error") || !Object.prototype.hasOwnProperty.call(truth.repo_sections[0], "stale") || !truth.repo_sections[0]?.factory_live)
  throw new Error("truth fixture does not match the generated dashboard.data.js repo_sections shape");
const syntheticRepo = "example-owner/engine-fixture";
if (truth.repo !== syntheticRepo || truth.repo_sections[0].repo !== syntheticRepo)
  throw new Error("truth fixture does not use the synthetic repository identity in both repo fields");
const truthView = load(truth);
truthView.ctx.Date = class extends Date { static now() { return Date.parse("2026-11-27T19:22:01Z"); } };
truthView.ctx.__dash.renderModule("overview");
const truthHeader = truthView.els.fresh.innerHTML, truthPanel = truthView.els.view.innerHTML;
for (const detail of ["6da8c7285e8b", "Target line暂停", "Zenoforge 工厂运行中"])
  if (!truthHeader.includes(detail)) throw new Error(`dashboard header lacks ${detail}: ${truthHeader}`);
if (truthHeader.includes("b31045988e8c")) throw new Error(`dashboard header shows the old scorecard pin: ${truthHeader}`);
for (const detail of ["GitHub counts 读取于 11-27 19:17 UTC", "issue-2718-luna", "11-27T19:15:00Z", "dispatched", "#1649"])
  if (!truthPanel.includes(detail)) throw new Error(`repo panel lacks ${detail}: ${truthPanel}`);
if (!truthPanel.includes("数据较旧")) throw new Error(`repo panel did not judge freshness from fetched_at: ${truthPanel}`);

const peerContext = {window: {}};
vm.runInNewContext(fs.readFileSync(peerFixturePath, "utf8"), peerContext, {filename: peerFixturePath});
const peerView = load(peerContext.window.DASH);
const peerHtml = peerView.ctx.__dash.MODULES.find(m => m.id === "host").render(peerContext.window.DASH);
for (const detail of ["peer-live", "peer-stale", "peer-unreadable", "live", "stale", "unreadable", "issue #2718"])
  if (!peerHtml.includes(detail)) throw new Error(`host module does not show remote peer detail ${detail}: ${peerHtml}`);

const factoryPanelData = JSON.parse(JSON.stringify(truth));
factoryPanelData.repo_sections[0].workers = [];
factoryPanelData.repo_sections[0].factory_live.merge_lane_today = [1650, 1651, 1652];
const factoryPanelView = load(factoryPanelData);
factoryPanelView.ctx.__dash.renderModule("overview");
const factoryPanel = factoryPanelView.els.view.innerHTML;
if (factoryPanel.includes("在岗 workers") || factoryPanel.includes("没有在岗 workers"))
  throw new Error(`factory repo panel duplicated the Luna worker list: ${factoryPanel}`);
for (const detail of ["Luna workers", "issue-2718-luna", "合并车道今日合并 3 · 来源 merge-lane.log"])
  if (!factoryPanel.includes(detail)) throw new Error(`factory repo panel lacks ${detail}: ${factoryPanel}`);

// The health sample cadence follows observed scheduler gaps: 727s p50 supports two gaps before stale.
const scorecardAtAge = ageSeconds => {
  const D = {generated: new Date().toISOString(), config: {tick_seconds: 120}, standards: {
    generated_at: new Date(Date.now() - ageSeconds * 1000).toISOString(),
    metrics: [{id: "scheduler.tick_gap_p50", value: 727}]
  }};
  const view = load(D);
  view.ctx.__dash.renderModule("overview");
  return view.els.fresh.innerHTML;
};
const withinCadence = scorecardAtAge(1200);
if (!withinCadence.includes("健康评分 20 分前") || withinCadence.includes("评分已过期"))
  throw new Error(`scorecard went stale before two observed 727s scheduler gaps: ${withinCadence}`);
const beyondCadence = scorecardAtAge(1500);
if (!beyondCadence.includes("评分已过期"))
  throw new Error(`scorecard did not go stale after two observed scheduler gaps: ${beyondCadence}`);

// Nav badges must keep bad and warn totals separate, with labels matching the overview chips.
const badgeMetrics = ["UNHEALTHY", "UNHEALTHY", "WARN", "WARN", "WARN"].map((status, i) => ({
  id: `fixture.nav.${i}`, node: "host", desc: "fixture metric", meaning: "fixture metric",
  value: i + 1, healthy: 1, unhealthy: 4, higher_is_better: false, status
}));
const badgeView = load({generated: new Date().toISOString(), standards: {metrics: badgeMetrics}});
badgeView.ctx.__dash.renderModule("overview");
const overviewButton = badgeView.els.nav.innerHTML.match(/<button[^>]*data-m="overview"[^>]*>[\s\S]*?<\/button>/);
if (!overviewButton || !overviewButton[0].includes('title="总览，2 项异常，3 项需留意"') ||
    !overviewButton[0].includes('class="nv-n s-bad">2</span>') || !overviewButton[0].includes('class="nv-n s-warn">3</span>'))
  throw new Error(`overview nav badge must split bad and warn counts: ${overviewButton && overviewButton[0]}`);
for (const label of ["2 项异常", "3 项需留意"])
  if (!badgeView.els.view.innerHTML.includes(label)) throw new Error(`overview chip lacks nav count label ${label}`);

// Long-window delivery quality stays visible in its trend panel; the overview count uses the
// recovering one-hour value and excludes the 30-day metric even while its long value is red.
const recovering = {id:"merge.wait_p50_min", node:"merge", desc:"merge wait p50, 24 h", meaning:"merge wait",
  value:60, healthy:31, unhealthy:41, higher_is_better:false, status:"UNHEALTHY",
  value_1h:10, trend_1h:{delta:-50,direction:"down"}, short_window:"1h"};
const longTrend = {id:"delivery.revert_rate_30d_pct", node:"delivery", desc:"reverts in 30 d", meaning:"revert rate",
  value:12, healthy:5, unhealthy:10, higher_is_better:false, status:"UNHEALTHY",
  value_1h:4, trend_1h:{delta:-2,direction:"down"}, short_window:"1h"};
const fastData = {generated:new Date().toISOString(), standards:{metrics:[recovering,longTrend],trend_metrics:[longTrend]}};
const fastView = load(fastData); fastView.ctx.__dash.renderModule("overview");
const fastBadge = fastView.els.nav.innerHTML.match(/<button[^>]*data-m="overview"[^>]*>[\s\S]*?<\/button>/);
if (!fastBadge || fastBadge[0].includes('class="nv-n s-bad"') || fastBadge[0].includes('class="nv-n s-warn"'))
  throw new Error(`overview counted recovered or 30-day metrics: ${fastBadge && fastBadge[0]}`);
const fastHealth = fastView.ctx.__dash.MODULES.find(m=>m.id==="health").render(fastData);
if (!fastHealth.includes("30 天趋势") || !fastHealth.includes("delivery.revert_rate_30d_pct") ||
    !fastHealth.includes("长窗 UNHEALTHY") || !fastHealth.includes("1h 10"))
  throw new Error("health view must show the red long value beside the green one-hour reading and isolate 30-day data");
const sampledBreach = {generated:new Date().toISOString(), standards:{metrics:[{
  id:"flow.wip_age_stage_p90_hours", node:"flow", desc:"stage age p90", meaning:"stage age",
  value:13, healthy:4, unhealthy:12, higher_is_better:false, status:"UNHEALTHY", sample_n:1
}]}};
const sampledOverview = load(sampledBreach);
sampledOverview.ctx.__dash.renderModule("overview");
if (!sampledOverview.els.view.innerHTML.includes("(n=1)") || !sampledOverview.els.view.innerHTML.includes("长窗 UNHEALTHY"))
  throw new Error("overview hides a low-sample count beside an unhealthy breach");
// A row computed from stored GitHub rows says so: the data time shows in the row's text and its tooltip.
const storedRows = {generated:new Date().toISOString(), standards:{metrics:[{
  id:"delivery.unlinked_units_30d", node:"delivery", desc:"unlinked units", meaning:"unlinked",
  value:0, healthy:0, unhealthy:1, higher_is_better:false, status:"OK", data_at:"2026-11-13T22:24Z"
}]}};
const storedHealth = load(storedRows).ctx.__dash.MODULES.find(m=>m.id==="health").render(storedRows);
if (!storedHealth.includes("数据截至 2026-11-13T22:24Z") || !storedHealth.includes("沿用 2026-11-13T22:24Z 的数据"))
  throw new Error("health row hides the data time of rows read from the stored census");

// 2. 每一块都"数据不可用"：分支都能画，且带原因
const broken = {front: {errors: {stages: "HTTP 502", advisor: "lib.sh missing", advisor_loop: "units.json unreadable", triage: "ledger gone", release: "git failed"}}};
const b = renderAll("unavailable", broken).out;
for (const [mod, why] of [["intake","HTTP 502"],["advisor","lib.sh missing"],["advisor","units.json unreadable"],["release","git failed"],["intake","ledger gone"]])
  if (!b[mod].includes("数据不可用") || !b[mod].includes(why)) throw new Error(`unavailable branch missing in ${mod}: ${why}`);

// 3. 真实数据（以及注入新指标后的同一份数据）
const raw = fs.readFileSync(dataPath, "utf8");
if (raw.length) {
  const D = JSON.parse(raw.replace(/^window\.DASH=/, "").replace(/;\s*$/, ""));
  const {out, MODULES} = renderAll("live", D);
  if (MODULES.length < 7 || MODULES[0].id !== "overview") throw new Error("overview must be the first of at least 7 modules");
  for (const m of MODULES.slice(1)) if (m.id !== "roi" && m.id !== "orders" && m.id !== "reqs" && !out.overview.includes(`data-m="${m.id}"`)) throw new Error(`overview has no tile for ${m.id}`);
  // 每个有标准的 node_health 指标都以子弹条（含健康线与不健康线）出现在健康模块
  for (const m of ((D.standards||{}).metrics||[]))
    if (!out.health.includes(`${m.id}`)) throw new Error(`health module lacks metric ${m.id}`);
  const bullets = (out.health.match(/class="bul s-/g)||[]).length, ticks = (out.health.match(/class="th u"/g)||[]).length;
  if (bullets < ((D.standards||{}).metrics||[]).length || ticks !== bullets) throw new Error(`health bullets ${bullets}, unhealthy ticks ${ticks}`);
  // 前段每条标准都画出来（入口 / 顾问 / 发布三个模块合起来）
  const front = out.intake + out.advisor + out.release;
  for (const id of Object.keys(((D.front||{}).standards)||{}))
    if (!front.includes(id)) throw new Error(`front standard ${id} is not drawn`);
  for (const k of Object.keys(((D.standards||{}).ci_standards)||{}))
    if (!out.ci.includes("ci_live." + k)) throw new Error(`CI standard ${k} is not drawn`);
  const withNet = JSON.parse(JSON.stringify(D));
  withNet.standards = withNet.standards || {}; withNet.standards.metrics = (withNet.standards.metrics || []).filter(m => m.id !== "host.github_net_failures_per_hour");
  withNet.standards.metrics.push({id: "host.github_net_failures_per_hour", node: "host", desc: "GitHub fetch/API network failures per hour (user journal)",
    meaning: "每小时连不上 GitHub 的次数", value: 14, healthy: 2, unhealthy: 10, higher_is_better: false, status: "UNHEALTHY", source: "journalctl --user"});
  const host = renderAll("live+net", withNet).out.host;
  if (!/GitHub 连接失败[\s\S]*?<b>14<\/b>[\s\S]*?≤ 2[\s\S]*?≥ 10/.test(host)) throw new Error("host module does not draw host.github_net_failures_per_hour with its bounds");
}
const delivery = {front:{release:{},errors:{}}, release_train:{status:"released"}, units:[], standards:{metrics:[{
  id:"delivery.issue_to_accept_p50_7d_hours", node:"delivery", desc:"issue created -> release accepted p50, 7 d hours",
  meaning:"issue 到发布验收时长", value:36, healthy:24, unhealthy:72, higher_is_better:false, status:"WARN", source:"release-closer output"
}]}};
const deliveryOut = renderAll("delivery-metrics", delivery).out;
if (!deliveryOut.health.includes("delivery.issue_to_accept_p50_7d_hours") ||
    !deliveryOut.release.includes("issue → 验收 p50（7 天）")) throw new Error("delivery metrics are missing from the health or release dashboard sections");
const mechanisms = renderAll("mechanism-heartbeat", {standards:{window_hours:5, metrics:[{
  id:"mechanism.silent", node:"mechanisms", desc:"registered mechanisms past their silence bound",
  meaning:"机制沉默", value:1, healthy:0, unhealthy:1, higher_is_better:false, status:"UNHEALTHY", source:"registry"
}], mechanisms:[
  {id:"factory-f1-main-red-bisect", desc:"f1 main-red bisect", supervisor:"head-supervisor", last_event_at:"2026-10-29T09:00:00Z", silent_hours:3, bound_hours:24, expected_idle:true, silent:false},
  {id:"factory-f3-release-train", desc:"f3 release train", supervisor:"head-supervisor", last_event_at:"2026-10-29T10:00:00Z", silent_hours:2, bound_hours:6, expected_idle:false, silent:false},
  {id:"factory-f10-held", desc:"f10 held", supervisor:"head-supervisor", last_event_at:"2026-10-27T10:00:00Z", silent_hours:38, bound_hours:6, expected_idle:true, held:true, silent:false},
  {id:"factory-f9-footprint-wait", desc:"f9 footprint wait", supervisor:"head-supervisor", last_event_at:"2026-10-29T11:00:00Z", silent_hours:1, bound_hours:12, expected_idle:false, silent:false}
]}}).out.health;
for (const id of ["mechanism.silent", "factory-f1-main-red-bisect", "factory-f3-release-train", "factory-f9-footprint-wait"])
  if (!mechanisms.includes(id)) throw new Error(`health dashboard lacks mechanism ${id}`);
if (!mechanisms.includes("已暂停")) throw new Error("health dashboard shows a held mechanism as silent, not 已暂停");
for (const at of ["10-29 09:00 UTC", "10-29 10:00 UTC", "10-29 11:00 UTC"])
  if (!mechanisms.includes(at)) throw new Error(`health dashboard hides mechanism event time ${at}`);
const longWorker = load({config:{waste:{slow_worker_minutes:60}}, summary:{live_workers:1,max_workers:1}, workers:[{
  alive:true, unit:"pr-4371", type:"implement", model:"fixture", started:new Date(Date.now()-120*60*1000).toISOString()
}]});
longWorker.ctx.__dash.renderModule("workers");
const workerView = longWorker.els.view.innerHTML;
if (!workerView.includes("停工按进展确认") || !workerView.includes("慢工阈值 60 分") || workerView.includes("回收 90 分") || workerView.includes("会被回收"))
  throw new Error("worker dashboard still shows a fixed wall-clock kill deadline");
// worker 成本账：24h 合计、每单元 / 每 ticket、eval 单独一栏；未知（null）不画成 0，也不抛错
const ledger = {cost_ledger: {last_24h: {in: 2100000, uncached: null, out: 300000, raw: 2400000, wall_min: 512.5,
    runs: 40, failovers: 2, unknown_runs: 3, tokens: 2400000},
  by_unit: [{unit: "pr-4365", ticket: 4365, phases: ["implement"], in: 2000000, cached: 1500000, uncached: 500000,
    out: 250000, raw: 2250000, fresh: 750000, wall_min: 400.2, runs: 9, failovers: 1, unknown_runs: 0, tokens: 2250000},
    {unit: "triage", ticket: null, phases: ["triage"], in: 100000, cached: null, uncached: null, out: 50000,
     raw: 150000, fresh: null, wall_min: 112.3, runs: 31, failovers: 0, unknown_runs: 3, tokens: 150000}],
  by_ticket: [{ticket: 4365, in: 2000000, cached: 1500000, uncached: 500000, out: 250000, raw: 2250000,
    fresh: 750000, wall_min: 400.2, runs: 9, failovers: 1, unknown_runs: 0, tokens: 2250000}],
  by_phase: {implement: {raw: 2250000, in: 2000000, out: 250000, uncached: 500000, wall_min: 400.2, runs: 9, failovers: 1, unknown_runs: 0, tokens: 2250000}},
  by_backend: {codex: {raw: 2250000, in: 2000000, out: 250000, uncached: 500000, wall_min: 400.2, runs: 9, failovers: 1, unknown_runs: 0, tokens: 2250000},
    zcode: {raw: 150000, in: 100000, out: 50000, uncached: null, wall_min: 112.3, runs: 31, failovers: 0, unknown_runs: 3, tokens: 150000}},
  eval: {labels: [{label: "gold-check", runs: 4, tokens: null, unknown_tokens: 1, wall_seconds: 5000, model_wall_seconds: 4000, finished_at: "2026-10-28T01:00:00Z"}],
    last_24h: {labels: 1, runs: 4, tokens: null, unknown_tokens: 1, wall_seconds: 5000, model_wall_seconds: 4000}}}};
const ledgerOut = renderAll("cost-ledger", ledger).out;
for (const text of ["近 24 小时用量", "pr-4365", "#4365", "评测用量", "按环节", "按模型来源"])
  if (!ledgerOut.cost.includes(text)) throw new Error(`cost module lacks "${text}"`);
if (ledgerOut.cost.includes("NaN")) throw new Error("cost module shows NaN");
// 总览顶部：现在在干活的员工 = 一张卡一个员工（任务名 + 归属色 + 心跳 + 步骤 + 用时条），没有"N 个"句子；清单不可用时给空态
const lw = renderAll("live-workers", {live_workers: {load5: 27.2, cpu_psi_avg60: 27, mem_avail_mb: 4096, items: [
  {owner: "pipeline", task: "fixture title", issue: 4402, pr: 7, backend: "cx", model: "gpt-6-luna", steps: ["a","b"], step: 1, kind: "repair", started_epoch: Math.floor(Date.now()/1000) - 120, typical_s: 1500, health: "ok", tip: "u1"},
  {owner: "hotfix", task: "ADR-109 cleanup", backend: "zc", model: "GLM-5.3", steps: ["run","land"], step: 0, started_epoch: null, typical_s: 1800, health: "bad", tip: "k"}]}}).out.overview;
if ((lw.match(/class="lwc /g)||[]).length !== 2 || !lw.includes("fixture title") || !lw.includes("ADR-109 cleanup") || !lw.includes("lwc s-bad") || !lw.includes("PR 7") || /现在在干活/.test(lw))
  throw new Error("overview lacks one worker card per live worker");
if (!lw.includes("gpt-6-luna") || !lw.includes("GLM-5.3")) throw new Error("worker cards must show each model");
if (!lw.includes('class="lwg s-ok" title="CPU"') || !lw.includes("load 27.2 · PSI 27.0"))
  throw new Error("CPU gauge must show load beside healthy PSI, without colouring high load red");
const cpuOverview = psi => {
  const live_workers = {load5: 27.2, mem_avail_mb: 9000, items: []};
  if (psi !== undefined) live_workers.cpu_psi_avg60 = psi;
  return renderAll("cpu-psi-" + (psi === undefined ? "missing" : psi), {live_workers}).out.overview;
};
const cpuStatus = html => (html.match(/class="lwg s-(none|ok|bad)" title="CPU"/) || [])[1];
const psi75 = cpuOverview(75), psi27 = cpuOverview(27), psiMissing = cpuOverview(undefined);
if (cpuStatus(psi75) !== "bad" || !psi75.includes("load 27.2 · PSI 75.0")) throw new Error("PSI 75 must colour CPU red and remain next to load");
if (cpuStatus(psi27) !== "ok" || !psi27.includes("load 27.2 · PSI 27.0")) throw new Error("PSI 27 must leave CPU healthy at high load");
if (cpuStatus(psiMissing) !== "none" || !psiMissing.includes("load 27.2 · PSI none")) throw new Error("missing PSI must display none without colouring CPU red");
if (!renderAll("live-workers-bad", {live_workers: {error: "x"}}).out.overview.includes("员工清单不可用")) throw new Error("live workers error state missing");
// 每张自进化员工卡显示 live_workers 生产者给出的本行 task；相同 tip 不能覆盖不同任务，也不能补空 task
const optTasks = renderAll("live-workers-opt-tasks", {live_workers: {items: [
  {owner: "opt", task: "worker one task", tip: "Prefer Pro and fall back on exhausted advisor tiers · worker-one", steps: ["run","land"], step: 0, kind: "opt", started_epoch: 1, typical_s: 1800, health: "none"},
  {owner: "opt", task: "worker two task", tip: "Prefer Pro and fall back on exhausted advisor tiers · worker-two", steps: ["run","land"], step: 0, kind: "opt", started_epoch: 1, typical_s: 1800, health: "none"},
  {owner: "opt", tip: "Prefer Pro and fall back on exhausted advisor tiers · worker-three", steps: ["run","land"], step: 0, kind: "opt", started_epoch: 1, typical_s: 1800, health: "none"}
]}}).out.overview.match(/<span class="lw-t">([^<]*)<\/span>/g).map(x => x.replace(/^<span class="lw-t">|<\/span>$/g, ""));
if (JSON.stringify(optTasks) !== JSON.stringify(["worker one task", "worker two task", ""]))
  throw new Error(`opt worker cards do not preserve each row's task: ${JSON.stringify(optTasks)}`);
const fx = renderAll("factory", {factory: {archive: [
  {task: "done ticket", issue: 9, pr: 10, kind: "repair", backend: "codex", wall_s: 600, tokens: 2500000, end_epoch: 1, outcome: "ok", stage: "merged", tip: "k"},
  {task: "parked ticket", backend: "zc", wall_s: null, tokens: null, outcome: "bad", stage: "parked", tip: "k"}],
  trend: {days: ["2026-10-28","2026-10-29","2026-10-30"], milestones: [{epoch: 1793361600, label: "flip"}], series: [
  {id: "merged", label: "合入 / 天", better: "up", fmt: "n", values: [1, null, 4]}, {id: "waste", label: "浪费", better: "down", fmt: "pct", values: [null, null, null]}]}}}).out.roi;
if ((fx.match(/lwc lwa/g)||[]).length !== 2 || !fx.includes("done ticket") || !fx.includes("2.5M") || !fx.includes("sp-m") || !fx.includes("tcard s-ok") || fx.includes("NaN"))
  throw new Error("overview lacks archive cards or trend small multiples");
const lt = renderAll("traffic", {live_workers: {load5: 1, mem_avail_mb: 9000, items: [
  {owner: "pipeline", task: "traffic ticket", backend: "cx", steps: ["a"], step: 0, kind: "repair", started_epoch: 1, typical_s: 1500, health: "ok", tokens: 4800000, rx: 100e6, tx: 20e6},
  {owner: "opt", task: "no data", backend: "cx", steps: ["a"], step: 0, kind: "opt", started_epoch: 1, typical_s: 1800, health: "none", tokens: null, rx: null, tx: null}]}}).out.overview;
if (!lt.includes("4.8M") || !lt.includes("lw-st") || !lt.includes("120MB") || (lt.match(/lw-bar2/g)||[]).length !== 1 || lt.includes("NaN"))
  throw new Error("live cards lack token or traffic numbers, or show a number where no data exists");
const ch = renderAll("chips", {units: [{id: "u1", title: "unit in repair", stage: "repair", journey: {status: "check", since_min: 200, age_min: 300}}],
  front: {stages: [{label: "needs-triage", name: "x", count: 7, idle_hours: 1, items: [1,2,3,4,5,6].map(n => ({number: n, title: "triage item " + n, updated_at: new Date(Date.now() - n*36e5).toISOString()}))}],
  standards: {"stage.needs-triage.idle_hours": {healthy: 3, unhealthy: 5}}, status: {}, errors: {}}}).out.overview;
if ((ch.match(/class="uc s-/g)||[]).length < 5 || !ch.includes("+3") || !ch.includes("pcol") || ch.includes("done ticket") || !ch.includes("uc s-bad") || !ch.includes("unit in repair") || ch.includes("NaN"))
  throw new Error("overview tiles lack unit chips, the +N overflow, or age colouring");
// 总览最上面：创始人需求台账（原话 / 阶段 / 负责人 / 卡点 / 确认时间）+ 每日 ROI 一行（含复盘规则）；两块都能在数据缺失时给空态
const frAll = renderAll("founder-roi", {founder_reqs: {stages: ["提出","热修生效","进 main","上线","真人验收"], partial: false, items: [
  {issue: 4519, title: "t", text: "founder words here", from_ruling: true, labels: ["hotfix"], stage: 2, owner: "热修值班", blocker: "", verified_epoch: Math.floor(Date.now()/1000) - 600},
  {issue: 7, title: "unit only", text: "unit only", from_ruling: false, labels: ["focus"], stage: 0, owner: "pipeline", blocker: "等 #9", verified_epoch: null}]},
  factory: {trend: {days: ["2026-10-28","2026-10-29","2026-10-30"], milestones: [], series: [], retro: ["2026-10-30"], daily: [
    {id: "spend", label: "花费（美元）", better: "down", fmt: "usd", values: [0.0001, 0.0002, 0.0003]},
    {id: "estimated_usd", label: "估算花费（美元）", better: "down", fmt: "usd", values: [0.00001, 0.00002, 0.00003]},
    {id: "unpriced", label: "未定价模型记录", better: "down", fmt: "n", values: [1, 0, 0]},
    {id: "accepted", label: "已验收需求", better: "up", fmt: "n", values: [1, 1, 1]},
    {id: "per_accepted", label: "每条已验收需求花费", better: "down", fmt: "usd", values: [0.0001, 0.0002, 0.0003]},
    {id: "idle", label: "worker 空闲 %", better: "down", fmt: "pct", values: [null, null, null]}]}}}).out;
const fr = frAll.roi, rq = frAll.reqs;
if ((rq.match(/class="frq"/g)||[]).length !== 2 || !rq.includes("founder words here") || !rq.includes("等 #9") || !rq.includes("未确认") || !rq.includes("10 分前") || !rq.includes("进 main") || frAll.overview.includes("class=\"frq\"")
    || !fr.includes("每条已验收需求花费") || !fr.includes("未定价模型记录") || !fr.includes("$0.000100")
    || !fr.includes("触发复盘") || (fr.match(/class="tcard /g)||[]).length !== 6)
  throw new Error("requirements module lacks the founder rows, overview still has them, or the ROI module lacks the daily ROI line");
const frBadAll = renderAll("founder-roi-bad", {founder_reqs: {error: "x"}, factory: {error: "y"}}).out;
if (!frBadAll.reqs.includes("需求台账不可用") || !frBadAll.roi.includes("ROI 数据不可用")) throw new Error("founder ledger / ROI line error state missing");
const readyQueue = renderAll("ready-queue", {front: {stages: [{label: "ready-for-agent", name: "待实现总量", count: 9}], ready_queue: {
  total: 9, dispatchable: 0, active: 1, held: 8, factory_clearable_backlog: 12, classes: [
    {key: "tracker", name: "前置跟踪票", count: 1, reason: "等待跟踪票或相关 PR 合入后继续。"},
    {key: "no-blocker-recorded", name: "未记录前置", count: 1, reason: "没有可等待的前置事项；下次调度会恢复派发。"},
    {key: "chain-on-ready-issue", name: "链式依赖", count: 1, reason: "另一张待实现票交付后自动继续。"},
    {key: "blocker-state-unavailable", name: "前置状态文件缺失", count: 1, reason: "缺少本地状态文件；前置票在 GitHub 交付或关闭后自动继续。"},
    {key: "recut-refused-unpushed", name: "未推送改动挡住重拆", count: 1, reason: "工作区恢复或清理后再试。"},
    {key: "ticket-stop-loss", name: "达到单票止损", count: 1, reason: "票据更新或预算提高后自动恢复一次派发。"},
    {key: "supervisor-arbitration-cap", name: "等待终局自动裁决", count: 1, reason: "调度器继续终局裁决并按结果恢复、重拆或停放。"},
    {key: "token-hard-park", name: "达到硬令牌上限", count: 1, reason: "永久停放；没有自动释放事件。"}]}}}).out.intake;
for (const detail of ["可派发", "0", "1 张已有单元", "8 张阻塞或停放；工厂可自行推进的阻塞或停放单元 12", "前置跟踪票", "等待跟踪票或相关 PR 合入后继续。", "未记录前置", "链式依赖", "前置状态文件缺失", "未推送改动挡住重拆", "票据更新或预算提高后自动恢复一次派发。", "等待终局自动裁决", "永久停放；没有自动释放事件。"])
  if (!readyQueue.includes(detail)) throw new Error(`ready queue headline/breakdown lacks ${detail}: ${readyQueue}`);
// 需求分页 + 排序：每页 8 条；卡点在最前，其次待验收（上线），再按阶段从近完成到刚提出，已验收垫底
const pg = renderAll("reqs-paged", {founder_reqs: {stages: ["提出","热修生效","进 main","上线","真人验收"], partial: false, items: [
  ...[1,2,3,4,5,6,7,8].map(n => ({issue: 100 + n, title: "t", text: "plain-" + n, from_ruling: false, labels: [], stage: 0, owner: "pipeline", blocker: "", verified_epoch: null})),
  {issue: 200, title: "t", text: "done-one", from_ruling: false, labels: [], stage: 4, owner: "pipeline", blocker: "", verified_epoch: 5},
  {issue: 201, title: "t", text: "accept-one", from_ruling: false, labels: [], stage: 3, owner: "pipeline", blocker: "", verified_epoch: 5},
  {issue: 202, title: "t", text: "blocked-one", from_ruling: false, labels: [], stage: 1, owner: "pipeline", blocker: "等 #9", verified_epoch: 5},
  {issue: 203, title: "t", text: "main-one", from_ruling: false, labels: [], stage: 2, owner: "pipeline", blocker: "", verified_epoch: 5}]}}).out.reqs;
const ord = [...pg.matchAll(/class="fq-w"[^>]*>([^<]+)</g)].map(m => m[1]);
if (ord.length !== 8 || ord.slice(0, 3).join() !== "blocked-one,accept-one,main-one" || pg.includes("done-one") || !pg.includes("1 / 2") || !pg.includes('data-rp="1"'))
  throw new Error("requirements list is not paged to 8 or not sorted blocked > accept > near-done > done: " + ord.join());
// 自动事故单标题白话化；原文留在 raw_task；自进化卡片显示本行 task，且和产线分组显示
const pt = renderAll("plain-titles", {live_workers: {items: [
  {owner: "pipeline", task: "Incident: scheduler.log: refill done live=5 secs=43 gh_calls", backend: "cx", steps: ["a"], step: 0, kind: "implement", started_epoch: 1, typical_s: 1800, health: "ok"},
  {owner: "opt", task: "unrelated title", tip: "zf-ci-waste · luna-zf-ci-waste-1.scope", backend: "cx", steps: ["a"], step: 0, kind: "opt", started_epoch: 1, typical_s: 1800, health: "none"}]}}).out.overview;
if (!pt.includes("调度器补位耗时 43 秒") || pt.includes("refill done") || !pt.includes("unrelated title") || pt.includes("减少 CI 浪费") || !pt.includes("自进化") || !pt.includes("产线"))
  throw new Error("worker titles are not plain Chinese, or opt cards still replace their task with the tip name");
console.log("modules ok");
JS

# 页面自身：模块记忆用 localStorage 且包在 try 里；数据每 30 秒自动重载；不用 emoji
grep -Fq 'localStorage.setItem' "$script_dir/dashboard.html" || fail "selected module is not remembered"
grep -Eq 'try \{ (localStorage|return localStorage)' "$script_dir/dashboard.html" || fail "localStorage access is not wrapped in try"
grep -Fq 'setInterval(reloadData, 30000)' "$script_dir/dashboard.html" || fail "data no longer reloads every 30 seconds"
echo "dashboard-modules.test.sh: PASS"
