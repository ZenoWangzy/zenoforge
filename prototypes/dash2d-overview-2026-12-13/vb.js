// 变体 B「Stephen Few 单屏仪表」：顶部状态词 + 至多 3 条需关注；下面 6 个信号，每个 = 当前值 + bullet graph（灰阶区间、健康线）+ Tufte 词宽趋势图 + 时间窗与标准。
(function () {
const Z = window.ZF || globalThis.ZF, V = (globalThis.VARIANTS = globalThis.VARIANTS || {});
const {esc, fnum, fval, isNum, WORD, SWORD, ND} = Z;
// bullet graph（Few）：区间用灰阶（深 = 差，浅 = 好），黑条 = 当前值，竖线 = 健康线；超出刻度时右端画箭头并标实际值
function bullet(v, bands, mark, top, W) {
  W = W || 300; const H = 26, x = t => Math.max(0, Math.min(W, W * t / top)), fill = {good:"var(--g1)", fair:"var(--g2)", poor:"var(--g3)"};
  let s = '<svg class="bl" width="' + W + '" height="' + H + '" viewBox="0 0 ' + W + ' ' + H + '" role="img">';
  for (const [a, b, k] of bands) if (x(b) > x(a)) s += '<rect x="' + x(a) + '" y="3" width="' + (x(b) - x(a)) + '" height="20" fill="' + fill[k] + '"/>';
  if (isNum(v)) { const over = v > top; s += '<rect x="0" y="10" width="' + (over ? W - 8 : Math.max(2, x(v))) + '" height="6" fill="var(--ink)"/>';
    if (over) s += '<path d="M' + (W - 9) + ' 6 L' + W + ' 13 L' + (W - 9) + ' 20 Z" fill="var(--ink)"/>'; }
  if (isNum(mark)) s += '<rect x="' + Math.min(W - 2, x(mark)) + '" y="0" width="2.5" height="26" fill="var(--ink)"/>';
  return s + '</svg>';
}
// Tufte sparkline：每日一根细柱，空值留空不连线；0 是真实的 0，画一条底线刻度
function spark(ser) {
  if (!ser) return '<span class="b-na">趋势暂无<small>数据里没有这个指标的历史序列</small></span>';
  const vals = ser.values || [], n = vals.filter(isNum).length;
  if (n < 3) return '<span class="b-na">趋势暂无<small>' + vals.length + ' 天里只有 ' + n + ' 个样本</small></span>';
  const W = 150, H = 30, bw = W / vals.length, max = Math.max(...vals.filter(isNum), 1);
  let s = '<svg width="' + W + '" height="' + (H + 2) + '" viewBox="0 0 ' + W + ' ' + (H + 2) + '"><line x1="0" x2="' + W + '" y1="' + (H + 0.5) + '" y2="' + (H + 0.5) + '" stroke="var(--line2)"/>';
  vals.forEach((v, i) => { if (!isNum(v)) return; const h = Math.max(1.5, H * v / max); const last = i === vals.length - 1;
    s += '<rect x="' + (i * bw + 1.5).toFixed(1) + '" y="' + (H - h).toFixed(1) + '" width="' + (bw - 3).toFixed(1) + '" height="' + h.toFixed(1) + '" rx="1" fill="' + (last ? 'var(--ink)' : 'var(--g3)') + '"><title>' + esc(ser.days[i]) + '：' + v + '</title></rect>'; });
  const lastI = vals.length - 1, lastV = vals[lastI];
  return '<span class="b-spk">' + s + '</svg><small>' + esc(ser.label) + ' · 14 天 · 峰值 ' + fnum(max) + ' · 今日 ' + (isNum(lastV) ? fnum(lastV) : ND) + '</small></span>';
}
function metricRow(M, id, sig, win, extra, ser, nm) {
  const m = M.byId[id];
  if (!m) return {sig, name: id, win, st:"none", val: ND, unit:"", chart:'<span class="b-na">' + ND + '</span>', std: ND, extra:"", spark: spark(ser)};
  const [name, unit] = Z.LBL(m), h = m.healthy, u = m.unhealthy, hib = m.higher_is_better, top = Math.max(Math.abs(h), Math.abs(u)) * 1.6 || 1;
  const bands = hib ? [[0, u, "poor"], [u, h, "fair"], [h, top, "good"]] : [[0, h, "good"], [h, u, "fair"], [u, top, "poor"]];
  const v = m.value, fv = fval(v, unit), sp = fv.lastIndexOf(" ");
  return {sig, name: nm || name, win, st: m.status === "LOW-N" ? "warn" : Z.sk(m.status), val: sp > 0 ? fv.slice(0, sp) : fv, unit: sp > 0 ? fv.slice(sp + 1) : "", chart: bullet(v, bands, h, top) + (isNum(v) && v > top ? '<em class="b-ov">超出刻度（刻度到 ' + esc(fval(top, unit)) + '）</em>' : ''),
    std: Z.stdText(m) + (m.status === "LOW-N" ? ' · 样本少' : ''), extra: extra || "", spark: spark(ser)};
}
V.B = {name: "Stephen Few 单屏仪表", render(M) {
  const D = M.D, v = M.verdict, L = D.live_workers || {};
  const rows = [
    metricRow(M, "flow.merge_rate_per_hour", "吞吐", "24 小时", "今日合入主线 " + (Array.isArray((D.totals || {}).merged_today) ? D.totals.merged_today.length + " 个 PR" : ND), M.series("merged")),
    metricRow(M, "release.hours_since_release", "时效", "当前", "", null, "距上次上线"),
    metricRow(M, "review.first_pass_pct", "质量", "滚动 24 小时", "", M.series("first_pass")),
    metricRow(M, "flow.main_red_hours", "稳定", "窗口未注明", "最近一次主线 CI：" + M.ciWord, null),
  ];
  // CPU 压力：只有一条不健康线（与现网同为 PSI_BAD），没有健康线
  const psi = L.cpu_psi_avg60, mem = L.mem_avail_mb;
  rows.push({sig:"压力", name:"CPU 压力（PSI）", win:"60 秒均值", st: !isNum(psi) ? "none" : psi > Z.PSI_BAD ? "bad" : "ok", val: isNum(psi) ? fnum(psi) : ND, unit:"",
    chart: bullet(psi, [[0, Z.PSI_BAD, "good"], [Z.PSI_BAD, 100, "poor"]], Z.PSI_BAD, 100), std:"不健康 > " + Z.PSI_BAD,
    extra:"负载 " + (isNum(L.load5) ? fnum(L.load5) : ND) + " · 可用内存 " + (isNum(mem) ? (mem / 1024).toFixed(1) + " GB" : ND), spark: '<span class="b-na">趋势暂无<small>只有当前采样</small></span>'});
  // 今日 token：计费 token ÷ 日预算（估），80% 需留意、100% 不健康（与现网同口径）
  const bud = Number((D.config || {}).daily_token_budget) || 0, bil = (D.summary || {}).billable_daily_tokens, pct = bud && isNum(bil) ? 100 * bil / bud : null;
  rows.push({sig:"成本", name:"今日 token 用量", win:"今日 · 估算", st: pct == null ? "none" : pct >= 100 ? "bad" : pct >= 80 ? "warn" : "ok", val: pct == null ? ND : fnum(pct), unit: pct == null ? "" : "%",
    chart: bullet(pct, [[0, 80, "good"], [80, 100, "fair"], [100, 160, "poor"]], 100, 160), std:"预算 " + Z.ftok(bud) + " · 留意 ≥ 80% · 不健康 ≥ 100%",
    extra: Z.ftok(bil) + " / " + Z.ftok(bud), spark: spark(M.series("spend"))});
  const att = M.attention.slice(0, 3), more = M.attention.length - att.length;
  const red = M.stations.filter(s => s.st === "bad").length, amb = M.stations.filter(s => s.st === "warn").length;
  const nOk = M.nMetrics - M.nBad - M.nWarn - M.nLowN - M.nNoData, parts = [["bad", M.nBad, "不健康"], ["warn", M.nWarn, "需留意"], ["ok", nOk, "健康"], ["low", M.nLowN, "样本少"], ["none", M.nNoData, "无数据"]];
  const stack = M.nMetrics ? '<div class="b-stk">' + parts.filter(p => p[1] > 0).map(p => '<i class="k-' + p[0] + '" style="flex:' + p[1] + '" title="' + p[2] + ' ' + p[1] + '"></i>').join('') + '</div><div class="b-lg">'
    + parts.map(p => '<span class="k-' + p[0] + '"><i></i>' + p[2] + ' <b>' + p[1] + '</b></span>').join('') + '</div>' : '<div class="b-lg">健康指标' + ND + '</div>';
  const status = '<div class="b-status s-' + v + '"><div class="b-word"><i></i>' + WORD[v] + '</div><div class="b-sum"><h2>健康指标 ' + M.nMetrics + ' 项</h2>' + stack
    + '<p>产线 ' + M.stations.length + ' 个工位：<b>' + red + '</b> 个不健康，' + amb + ' 个需留意</p></div></div>';
  const attHtml = '<div class="b-att"><h2>需要关注' + (more > 0 ? '<small>另有 ' + more + ' 项，按严重度与离上线远近排序</small>' : '') + '</h2><ol>'
    + (att.length ? att.map((a, i) => '<li class="s-' + a.s + '"><span class="b-n">' + (i + 1) + '</span><div><div class="b-t"><em>' + SWORD[a.s] + '</em>' + esc(a.where) + ' · ' + esc(a.what) + '</div><div class="b-d"><b>' + esc(a.val) + '</b>　' + esc(a.rule) + (a.who ? '　负责 ' + esc(a.who) : '') + '</div></div></li>').join('')
      : '<li class="s-ok"><span class="b-n">·</span><div class="b-t">没有需要关注的事项</div></li>') + '</ol></div>';
  const table = '<section class="b-sig"><h2>工厂信号<small>灰带：深 = 差、浅 = 好；黑条 = 当前值；竖线 = 健康线（目标）</small></h2><table class="b-tab"><thead><tr><th>信号</th><th>当前</th><th>对照标准</th><th>趋势</th><th>状态</th></tr></thead><tbody>'
    + rows.map(r => '<tr><td class="b-nm"><b>' + esc(r.name) + '</b><small>' + esc(r.sig) + ' · ' + esc(r.win) + '</small></td><td class="b-v">' + esc(r.val) + (r.unit ? '<small>' + esc(r.unit) + '</small>' : '') + (r.extra ? '<span>' + esc(r.extra) + '</span>' : '') + '</td>'
      + '<td class="b-ch">' + r.chart + '<div class="b-std">' + esc(r.std) + '</div></td><td class="b-sp">' + r.spark + '</td><td><span class="b-st s-' + r.st + '"><i></i>' + SWORD[r.st] + '</span></td></tr>').join('')
    + '</tbody></table></section>';
  const you = '<footer class="b-foot"><div><b>需要你</b>　' + (M.you.length ? M.you.map(x => fnum(x.n) + ' ' + esc(x.what)).join('；') : '没有需要你处理的事') + '</div><div>' + esc(M.youNote) + '</div></footer>';
  return '<div class="vb"><header class="z-head"><div class="z-brand"><b>Zenoforge</b>工厂总览 · 单屏仪表</div><div class="z-meta">' + Z.metaLine(M) + '</div></header>'
    + '<section class="b-top">' + status + attHtml + '</section>' + table + you + '</div>';
}};
})();
