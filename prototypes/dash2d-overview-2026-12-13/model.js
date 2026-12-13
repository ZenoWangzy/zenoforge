// 一次性原型（prototype skill · UI）：Zenoforge 创始人 2D 总览的三个结构不同的变体，?variant=A|B|C 切换。
// 本文件只做取数与格式化，三个变体各自排版。所有数字来自 /dash/dashboard.data.js；缺值一律写「无数据」。
(function (G) {
"use strict";
const SK = {OK:"ok", WARN:"warn", UNHEALTHY:"bad", "STANDARD-INVALID":"bad", "LOW-N":"warn", "NO-DATA":"none", "N/A":"none"};
const RANK = {none:0, paused:0, ok:1, warn:2, bad:3};
const sk = s => SK[s] || "none";
const worst = a => a.reduce((w, s) => (RANK[s] || 0) > (RANK[w] || 0) ? s : w, "none");
const WORD = {ok:"正常", warn:"需留意", bad:"异常", none:"无数据", paused:"已暂停"};
const SWORD = {ok:"正常", warn:"留意", bad:"不健康", none:"无数据", paused:"暂停"};
const ND = "无数据";
const esc = s => String(s ?? "").replace(/[&<>"']/g, c => ({"&":"&amp;", "<":"&lt;", ">":"&gt;", '"':"&quot;", "'":"&#39;"}[c]));
const isNum = v => typeof v === "number" && Number.isFinite(v);
function fnum(v) { if (!isNum(v)) return ND; const a = Math.abs(v);
  return a >= 100 ? Math.round(v).toLocaleString("en-US") : a >= 1 ? String(Math.round(v * 10) / 10) : a === 0 ? "0" : String(Math.round(v * 100) / 100); }
function ftok(v) { if (!isNum(v)) return ND; return v >= 1e8 ? (v / 1e8).toFixed(1) + " 亿" : v >= 1e4 ? Math.round(v / 1e4) + " 万" : String(Math.round(v)); }
function fdur(min) { if (!isNum(min)) return ND; if (min === 0) return "0 分"; if (min < 1) return "不到 1 分"; if (min < 60) return Math.round(min) + " 分";
  const h = min / 60; if (h < 96) return (h < 10 ? Math.round(h * 10) / 10 : Math.round(h)) + " 小时"; return Math.round(h / 24) + " 天"; }
function fval(v, unit) { if (!isNum(v)) return ND; if (unit === "时") return v === 0 ? "0 小时" : fdur(v * 60); if (unit === "分") return fdur(v);
  if (unit === "%") return fnum(v) + "%"; if (unit === "tok") return ftok(v); return fnum(v) + (unit ? " " + unit : ""); }
// 窄格子用的紧凑时长
function fdurS(min) { if (!isNum(min)) return ND; if (min === 0) return "0"; if (min < 1) return "<1分"; if (min < 60) return Math.round(min) + "分";
  const h = min / 60; return h < 96 ? Math.round(h) + "时" : Math.round(h / 24) + "天"; }
const utc = t => { const d = new Date(t); return isNaN(d) ? ND : d.toISOString().slice(5, 16).replace("T", " ") + " UTC"; };

// 指标白话名与单位：有的取自现网 dashboard.html 的 PLAIN / LABELS，其余按指标自带 desc 直译。
const ML = {
  "release.hours_since_release":["生产太久没有新版本","时"], "release.hours_acceptance_failed":["上线后验收没过的票压着没关","时"],
  "delivery.merged_not_live":["已合入、未上线的提交","个"], "delivery.oldest_merged_not_live_hours":["最老的已合入未上线提交","时"],
  "delivery.cycles_to_pass_30d":["评审轮数（30 天）","轮"], "delivery.approvals_per_merge_30d":["每次合入的批准次数（30 天）","次"],
  "ci.red_after_approve_pct":["评审批准后 CI 又变红","%"], "ci.out_per_day":["CI 每日放行","个/天"], "ci.waste_runner_pct":["CI 浪费","%"],
  "ci.gated_pr_pct":["带 CI 门禁标签的 PR","%"], "ci.cancel_deferred_per_day":["CI 延后取消","次/天"], "ci.pr_failed_cancelled_runner_pct":["失败与取消占 CI 时长","%"],
  "merge.green_to_merge_max_min":["检查全绿到合并，最长","分"], "merge.wait_p50_min":["合并等待 p50","分"],
  "approve.out_per_day":["评审每日批准","个/天"], "review.out_per_day":["评审每日结论","个/天"], "rereview.runs_per_day":["复审每日运行","次/天"],
  "review.first_pass_pct":["一次评审通过率","%"], "review.rounds_per_merged":["每单评审轮数","轮"],
  "loop.rework_token_pct":["返工 token 占比","%"], "repair.unchanged_head_token_pct":["返工没推出新提交的 token 占比","%"], "repair.wall_p50":["返工耗时 p50","分"],
  "intake.out_per_day":["入口每日放出","个/天"], "triage.out_per_day":["分诊每日产出","个/天"], "advisor.out_per_day":["顾问每日裁决","个/天"], "implement.out_per_day":["实施每日交付","个/天"],
  "flow.merge_rate_per_hour":["合入速度","次/时"], "flow.wip_age_stage_p90_hours":["单元在某环节停留 p90","时"], "flow.wait_stage_p90_hours":["等前置或停放 p90","时"],
  "flow.slot_idle_hours":["有活排队、员工空闲","时"], "flow.main_red_hours":["主线红灯时长","时"],
  "workorders.over_standard":["超标工作单","单"], "mechanism.silent":["后台机制沉默","个"], "holds.line_violations":["停线无负责人或已过期","条"],
  "tokens.worker_per_day":["员工每日 token","tok"], "efficiency.unmerged_waste_pct_7d":["未合入单元的 token 占比（7 天）","%"], "efficiency.fresh_tokens_per_merged_7d":["每合入单元新鲜 token（7 天）","tok"],
  "host.fork_rate_root_max":["进程派生速率峰值","次/秒"], "supervisor.token_parks_24h":["24 小时内因 token 停放","次"], "supervisor.arbiter_dispatches_24h":["24 小时内仲裁派发","次"],
  "scheduler.existing_walk_gap_p50":["已知单元遍历间隔 p50","秒"], "scheduler.tick_gap_p50":["调度间隔 p50","秒"],
  "implement.wall_p50":["开发时长 p50","分"], "review.wall_p50":["首次评审时长 p50","分"], "rereview.wall_p50":["复审时长 p50","分"], "ci.pr_wall_p50_min":["PR CI 时长 p50","分"],
};
const LBL = m => ML[m.id] || [m.desc || m.id, ""];
const bounded = m => isNum(m.healthy) && isNum(m.unhealthy) && Math.abs(m.healthy) < 1e5;
function stdText(m) { const u = LBL(m)[1]; if (!bounded(m)) return "无标准";
  return m.higher_is_better ? "健康 ≥ " + fval(m.healthy, u) + " · 不健康 ≤ " + fval(m.unhealthy, u) : "健康 ≤ " + fval(m.healthy, u) + " · 不健康 ≥ " + fval(m.unhealthy, u); }
// 超标倍数：越大越该先看
function over(m) { const v = m.value, u = m.unhealthy; if (!isNum(v) || !isNum(u)) return 0;
  return m.higher_is_better ? (v > 0 ? u / v : 99) : (u > 0 ? v / u : v > 0 ? 99 : 0); }
const mItem = m => { const [name, unit] = LBL(m); return {m, s: sk(m.status), name, unit, val: fval(m.value, unit), rule: stdText(m), r: over(m)}; };

// 产线工位：键与 stations.stations 一致；nodes 是 standards.metrics 的 node；mech 是 standards.mechanisms 的 id（取其 supervisor 作负责）。
const STN = [
  {k:"intake", nm:"入口", nodes:["intake"], mech:["intake", "intake-wip-hold"], kinds:null},
  {k:"triage", nm:"分诊", nodes:["triage"], kinds:["triage"]},
  {k:"advisor", nm:"顾问", nodes:["advisor"], kinds:["advisor"]},
  {k:"implement", nm:"实施", nodes:["implement"], mech:["dispatch-implement"], kinds:["implement"], work:"implement.wall_p50"},
  {k:"review", nm:"评审", nodes:["review", "approve", "rereview"], kinds:["review", "rereview"], work:"review.wall_p50"},
  {k:"repair", nm:"返工", nodes:["repair", "review-loop"], kinds:["repair"], work:"repair.wall_p50"},
  {k:"ci", nm:"CI", nodes:["ci", "ci+merge"], mech:["ci-admission", "factory-f2-cihost-admission"], kinds:["ci"], work:"ci.pr_wall_p50_min"},
  {k:"merge", nm:"合并", nodes:["merge"], mech:["merge-gate", "fast-land-lane"], kinds:["land", "merge"]},
  {k:"release", nm:"发布", nodes:["release", "delivery"], mech:["factory-f3-release-train", "release-hotpatch-gate"], kinds:["release"]},
];
// 全厂（不属于单个工位）的指标组
const FW = [
  {k:"flow", nm:"整体流转", nodes:["flow"]}, {k:"wo", nm:"工作单", nodes:["work-orders"]}, {k:"mech", nm:"后台机制", nodes:["mechanisms", "holds"]},
  {k:"sched", nm:"调度", nodes:["scheduler"]}, {k:"sup", nm:"督导", nodes:["supervisor"]}, {k:"cost", nm:"成本", nodes:["tokens", "efficiency"]},
  {k:"host", nm:"主机", nodes:["host", "workers"]}, {k:"gh", nm:"GitHub 额度", nodes:["github"]},
];
const OWN = {pipeline:"流水线", opt:"优化", hotfix:"热修", advisor:"顾问", release:"发布"};
const PSI_BAD = 60, MEM_WARN_MB = 4096, MEM_BAD_MB = 2048; // 与现网 dashboard.html 同一口径

function series(D, id) { const T = (D.factory || {}).trend || {}; const r = [...(T.series || []), ...(T.daily || [])].find(x => x.id === id);
  return r && Array.isArray(T.days) ? {days: T.days, values: r.values, label: r.label} : null; }

function build(D) {
  const M = {D}, STD = D.standards || {};
  M.gen = Date.parse(D.generated); if (!isNum(M.gen)) M.gen = null;
  M.partial = !!D.partial;
  const trendIds = new Set((STD.trend_metrics || []).map(m => m.id));
  const ALL = Array.isArray(STD.metrics) ? STD.metrics : [];
  M.byId = Object.fromEntries(ALL.map(m => [m.id, m]));
  const MS = ALL.filter(m => !trendIds.has(m.id) && (bounded(m) || m.status === "NO-DATA"));
  const PP = D.pipeline_pauses || {}, pz = [STD.paused, (PP.zenoforge_factory || {}).paused && PP.zenoforge_factory, (PP.target_line || {}).paused && PP.target_line].find(Boolean);
  M.paused = pz ? {since: pz.since || null, reason: pz.reason || null} : null;
  const LW = D.live_workers && Array.isArray(D.live_workers.items) ? D.live_workers.items : null;
  M.LW = LW;
  const STS = (D.stations || {}).stations || null, GAPS = (D.stations || {}).admission_gaps || {}, mechs = STD.mechanisms || [];
  M.stationsAt = (D.stations || {}).at || null;
  const group = (c, i) => {
    const ms = MS.filter(m => c.nodes.includes(m.node));
    const al = ms.filter(m => m.status === "UNHEALTHY" || m.status === "WARN").map(mItem).sort((a, b) => RANK[b.s] - RANK[a.s] || b.r - a.r);
    return {...c, i, ms, al, top: al[0] || null, lown: ms.filter(m => m.status === "LOW-N").length, okAny: ms.some(m => m.status === "OK")};
  };
  M.stations = STN.map((c, i) => {
    const g = group(c, i), s = STS && STS[c.k] ? STS[c.k] : null;
    const stall = !s ? "none" : s.status === "STALLED" ? "bad" : s.status === "OK" ? "ok" : "paused";
    // 灯色 = 停滞判定与该工位健康指标中最差的一项；样本少（LOW-N）不点灯
    let st = worst([stall, ...g.al.map(a => a.s), g.okAny ? "ok" : "none"]);
    if (stall === "paused" && st !== "bad") st = "paused";
    const owners = [...new Set(mechs.filter(x => (c.mech || []).includes(x.id)).map(x => x.supervisor).filter(Boolean))];
    // 在做：有员工步骤的工位数员工；CI 用正在跑的 run 数；入口没有员工步骤，不显示（避免结构性的假 0）
    const CL = D.ci_live || {}, live = c.k === "ci" ? (isNum(CL.running_runs) ? CL.running_runs : null) : c.kinds && LW ? LW.filter(w => c.kinds.includes(w.kind)).length : null;
    const liveLbl = c.k === "ci" ? "在跑" : c.kinds ? "在做" : null, liveVal = live == null ? ND : c.k === "ci" ? live + " 个 run" : live + " 人";
    const drain = s && isNum(s.waiting) && isNum(s.out_24h) ? (s.waiting === 0 ? 0 : s.out_24h > 0 ? s.waiting / s.out_24h : Infinity) : null;
    return {...g, s, st, owners, live, liveLbl, liveVal, adm: GAPS[c.k] || null, work: c.work ? M.byId[c.work] || null : null, drain};
  });
  M.groups = FW.map((c, i) => { const g = group(c, i); return {...g, st: worst([...g.al.map(a => a.s), g.okAny ? "ok" : "none"])}; });
  const L = D.live_workers || {}, host = M.groups.find(g => g.k === "host");
  if (isNum(L.cpu_psi_avg60) && L.cpu_psi_avg60 > PSI_BAD) { host.st = "bad"; host.al.unshift({s:"bad", name:"CPU 压力", val:fnum(L.cpu_psi_avg60), rule:"PSI some avg60 ≤ " + PSI_BAD}); host.top = host.al[0]; }

  // 需关注事项。排序：暂停 → 用户能感到的现象（上线、合入、主线 CI）→ 工位原因（越靠近上线越先）→ 全厂其余 → 需留意
  const att = [], add = (tier, s, where, a, who) => att.push({tier, s, where, what: a.name, val: a.val, rule: a.rule, who: who || ""});
  if (M.paused) att.push({tier:0, s:"paused", where:"调度", what:"流水线已暂停", val: M.paused.since ? utc(M.paused.since) : ND, rule: M.paused.reason || "原因未知", who:""});
  const rel = M.stations.find(s => s.k === "release");
  if (rel.st === "bad" && rel.top) add(1, "bad", rel.nm, rel.top, rel.owners.join("、"));
  const mr = M.byId["flow.merge_rate_per_hour"]; if (mr && sk(mr.status) === "bad") add(1, "bad", "整体流转", mItem(mr));
  const ci = String((D.totals || {}).ci || "unknown").split("（")[0];
  M.ciWord = ci === "success" ? "通过" : ci === "unknown" ? ND : ci === "failure" ? "失败" : ci;
  if (/^(failure|timed_out|startup_failure)$/.test(ci)) att.push({tier:1, s:"bad", where:"主线", what:"主线 CI 失败", val:M.ciWord, rule:"最近一次完成的 run", who:""});
  M.stations.filter(s => s.k !== "release" && s.st === "bad" && s.top).sort((a, b) => b.i - a.i).forEach(s => add(2, "bad", s.nm, s.top, s.owners.join("、")));
  for (const g of M.groups) for (const a of g.al) if (a.s === "bad" && !(a.m && a.m.id === "flow.merge_rate_per_hour")) add(3, "bad", g.nm, a);
  const silent = mechs.filter(m => m.silent);
  if (silent.length) { const m0 = silent[0]; att.push({tier:3, s:"bad", where:"后台机制", what: m0.id + " 沉默", val: fdur(m0.silent_hours * 60), rule: "上限 " + fdur(m0.bound_hours * 60), who: m0.supervisor || ""}); }
  if (LW) { const lng = LW.filter(w => isNum(w.age_s) && isNum(w.typical_s) && w.age_s > 2 * w.typical_s);
    if (lng.length) att.push({tier:3, s:"bad", where:"员工", what: lng.length + " 位员工用时超过典型 2 倍", val: fdur(Math.max(...lng.map(w => w.age_s)) / 60), rule:"典型用时为固定估值", who: [...new Set(lng.map(w => OWN[w.owner] || w.owner))].join("、")}); }
  M.stations.filter(s => s.st === "warn" && s.top).sort((a, b) => b.i - a.i).forEach(s => add(4, "warn", s.nm, s.top, s.owners.join("、")));
  att.sort((a, b) => a.tier - b.tier || RANK[b.s] - RANK[a.s]);
  M.attention = att;

  M.nMetrics = MS.length; M.nBad = MS.filter(m => sk(m.status) === "bad").length; M.nWarn = MS.filter(m => m.status === "WARN").length;
  M.nLowN = MS.filter(m => m.status === "LOW-N").length; M.nNoData = MS.filter(m => m.status === "NO-DATA").length;
  const any = MS.length || STS || LW;
  M.verdict = M.paused ? "paused" : !any ? "none" : worst([...MS.map(m => m.status === "LOW-N" ? "ok" : sk(m.status)), ...att.map(a => a.s)]);

  // 瓶颈 = 在等数 ÷ 24 小时出件数（排空天数）最大的工位
  M.bottleneck = M.stations.filter(s => isNum(s.drain) || s.drain === Infinity).filter(s => s.drain > 0)
    .sort((a, b) => b.drain - a.drain || b.s.waiting - a.s.waiting)[0] || null;

  // 需要你：数据里写明没有自动出口、或等创始人的事项
  const FQ = D.founder_reqs, you = [];
  if (FQ && Array.isArray(FQ.items)) { const it = FQ.items, iLive = (FQ.stages || []).indexOf("上线");
    // 已到「上线」且没有阻塞的，下一步是「真人验收」（与现网需求页同一分组：blocker 优先算阻塞）
    const n1 = iLive >= 0 ? it.filter(i => i.stage === iLive && !i.blocker).length : 0, n2 = it.filter(i => i.owner === "未接单").length, n3 = it.filter(i => i.blocker === "parked").length;
    if (n1) you.push({n:n1, what:"条需求已上线、等真人验收", src:"需求台账"}); if (n2) you.push({n:n2, what:"条需求没人接单", src:"需求台账"}); if (n3) you.push({n:n3, what:"条需求被停放", src:"需求台账"}); }
  const hp = ((((D.front || {}).ready_queue || {}).classes) || []).find(c => c.key === "token-hard-park");
  if (hp && hp.count) you.push({n:hp.count, what:"个单元达硬 token 上限，永久停放", src:"待实施队列"});
  const hv = M.byId["holds.line_violations"]; if (hv && isNum(hv.value) && hv.value > 0) you.push({n:hv.value, what:"条停线无负责人或已过期", src:"健康评分"});
  M.you = you;
  M.youNote = FQ ? "需求台账读取于 " + utc(FQ.fetched_at) + (FQ.stale ? "（较旧）" : "") : "需求台账无数据";
  M.series = id => series(D, id);
  return M;
}
function metaLine(M) {
  const age = M.gen ? Math.max(0, Math.round((Date.now() - M.gen) / 60000)) : null;
  return '<span>数据生成于 ' + (M.gen ? utc(M.gen) : ND) + (age != null ? " · " + fdur(age).replace("不到 1 分", "刚刚") + (age >= 1 ? "前" : "") : "") + "</span>"
    + (M.partial ? '<span class="z-chip warn" title="生成超时，部分来源沿用上一份">部分数据</span>' : "")
    + (M.paused ? '<span class="z-chip">流水线已暂停</span>' : "");
}
G.ZF = {build, metaLine, esc, fnum, ftok, fdur, fdurS, fval, utc, isNum, sk, worst, RANK, WORD, SWORD, ND, LBL, stdText, mItem, bounded, PSI_BAD, MEM_WARN_MB, MEM_BAD_MB, OWN};
})(typeof window !== "undefined" ? window : globalThis);
