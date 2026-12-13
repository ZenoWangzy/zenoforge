// 变体 C「价值流图 VSM」：从需求到生产，从左到右画各工位；三角 = 在等的单（在制品），框下是出件与人手，阶梯是等待 / 加工时间；瓶颈工位高亮，底部一行吞吐、交付时效、返工率。
(function () {
const Z = window.ZF || globalThis.ZF, V = (globalThis.VARIANTS = globalThis.VARIANTS || {});
const {esc, fnum, fdur, fdurS, fval, isNum, WORD, SWORD, ND} = Z;
const tri = bn => '<svg width="34" height="29" viewBox="0 0 30 26" aria-hidden="true"><path d="M15 2 L28 24 L2 24 Z" fill="' + (bn ? 'var(--bad)' : '#fff') + '" stroke="' + (bn ? 'var(--bad)' : 'var(--ink)') + '" stroke-width="1.6" stroke-linejoin="round"/><text x="15" y="21" text-anchor="middle" font-size="10" font-weight="700" fill="' + (bn ? '#fff' : 'var(--ink)') + '">I</text></svg>';
const drainTxt = s => s.drain === Infinity ? '24 小时没有出件' : isNum(s.drain) && s.drain > 0 ? '按 24 小时出件速度排空约 ' + fdur(s.drain * 1440) : '';
function workTxt(s) { const m = s.work; if (!m || !isNum(m.value)) return ND; return fval(m.value, "分") + (m.status === "LOW-N" ? '<i>样本少</i>' : ''); }
V.C = {name: "价值流图 VSM", render(M) {
  const D = M.D, S = M.stations, bn = M.bottleneck, v = M.verdict;
  const col = (s, part) => 'grid-column:' + (s.i * 2 + part);
  const held = S.find(s => s.k === "intake"), hb = held && held.s && held.s.held_by ? S.find(s => s.k === held.s.held_by) : null;
  const top = '<section class="c-top"><div class="c-status s-' + v + '"><i></i>' + WORD[v] + '</div><div class="c-bn">'
    + (bn ? '<b>瓶颈：' + esc(bn.nm) + '</b>　' + fnum(bn.s.waiting) + ' 单在等，24 小时出 ' + fnum(bn.s.out_24h) + ' 单，' + drainTxt(bn)
      + (bn.top ? '<span>' + esc(bn.top.name) + ' ' + esc(bn.top.val) + '（' + esc(bn.top.rule) + '）</span>' : '') : '<b>没有可判断的瓶颈</b>')
    + '</div><div class="c-rule">瓶颈 = 在等数 ÷ 24 小时出件数最大的工位</div></section>';
  // 返工回路：返工 → 评审
  const rv = S.find(s => s.k === "review"), rp = S.find(s => s.k === "repair"), fp = M.byId["review.first_pass_pct"];
  let g = '<div class="c-loop" style="grid-column:' + (rv.i * 2 + 2) + ' / ' + (rp.i * 2 + 3) + '"><span>返工回到评审 · 一次评审通过率 ' + (fp ? fval(fp.value, "%") : ND) + '</span></div>';
  for (const s of S) {
    const isBn = bn && bn.k === s.k, x = s.s;
    g += '<div class="c-inv' + (isBn ? ' bn' : '') + '" style="' + col(s, 1) + '">' + tri(isBn) + '<b>' + (x ? fnum(x.waiting) : ND) + '</b><small>' + (x ? (x.waiting ? '最久 ' + fdurS(x.oldest_wait_min) : '无积压') : '') + '</small></div>';
    g += '<div class="c-box s-' + s.st + (isBn ? ' bn' : '') + '" style="' + col(s, 2) + '">' + (isBn ? '<em>瓶颈</em>' : '') + '<h3>' + esc(s.nm) + '</h3><div class="c-lamp"><i></i>' + SWORD[s.st] + '</div></div>';
    g += '<div class="c-dat" style="' + col(s, 2) + '"><div><span>24时出</span><b>' + (x ? fnum(x.out_24h) : ND) + '</b></div><div><span>1时出</span><b>' + (x ? fnum(x.out_1h) : ND) + '</b></div>' + (s.liveLbl ? '<div><span>' + s.liveLbl + '</span><b>' + esc(s.liveVal.replace(' 个 run', ' run')) + '</b></div>' : '') + '<div><span>停滞</span><b>' + (x ? fdurS(x.stall_min) : ND) + '</b></div>'
      + (s.k === "intake" && hb ? '<div class="c-held" title="' + esc(x.hold_reason || '') + '">被「' + esc(hb.nm) + '」牵制暂缓</div>' : '') + '</div>';
    g += '<div class="c-lw" style="' + col(s, 1) + '"><span>' + (s.adm && isNum(s.adm.p50) ? fdur(s.adm.p50) : ND) + '</span></div><div class="c-lp" style="' + col(s, 2) + '"><span>' + workTxt(s) + '</span></div>';
  }
  const map = '<section class="c-map"><div class="c-ends"><span>需求进入 · GitHub issue</span><span>到达用户 · 生产环境</span></div><div class="c-grid">' + g + '</div>'
    + '<div class="c-legend"><span>▲ 三角 = 在等的单（最久等待）</span><span>方框下 = 出件、在做人数、距上次出件</span><span>阶梯上格 = 进站等待 p50，下格 = 加工时长 p50</span><span>工位数据读取于 ' + (M.stationsAt ? Z.utc(M.stationsAt) : ND) + '</span></div></section>';
  // 手机：竖排工位
  const list = '<section class="c-list">' + S.map(s => { const x = s.s, isBn = bn && bn.k === s.k;
    return '<div class="c-li s-' + s.st + (isBn ? ' bn' : '') + '"><div class="c-lq">' + tri(isBn) + '<b>' + (x ? fnum(x.waiting) : ND) + '</b></div><div class="c-ln"><b>' + esc(s.nm) + '</b>' + (isBn ? '<em>瓶颈</em>' : '') + '<small>' + (x ? '24 时出 ' + fnum(x.out_24h) + (x.waiting ? ' · 最久 ' + fdur(x.oldest_wait_min) : '') : ND) + '</small></div><div class="c-lamp"><i></i>' + SWORD[s.st] + '</div></div>'; }).join('') + '</section>';
  const mr = M.byId["flow.merge_rate_per_hour"], lead = M.series("lead_p50"), rw = M.byId["loop.rework_token_pct"], rel = M.byId["release.hours_since_release"];
  let leadV = null, leadDay = null, leadN = 0; if (lead) lead.values.forEach((x, i) => { if (isNum(x)) { leadV = x; leadDay = lead.days[i]; leadN++; } });
  const merged = Array.isArray((D.totals || {}).merged_today) ? D.totals.merged_today.length : null;
  const k = (title, big, unit, lines, st) => '<div class="c-k s-' + st + '"><h4>' + title + '</h4><div class="big">' + big + (unit ? '<small>' + unit + '</small>' : '') + '</div>' + lines.map(l => '<p>' + l + '</p>').join('') + '</div>';
  const kpi = '<section class="c-kpi">'
    + k('吞吐 · 今日合入主线', merged == null ? ND : merged, merged == null ? '' : '个 PR', ['合入速度 ' + (mr ? fval(mr.value, "次/时") + '（' + Z.stdText(mr) + '）' : ND)], mr ? Z.sk(mr.status) : "none")
    + k('交付时效 · 交付时长 p50', leadV == null ? ND : fdur(leadV * 60).split(' ')[0], leadV == null ? '' : fdur(leadV * 60).split(' ')[1], [(leadDay ? leadDay.slice(5) + ' 的日值；14 天里 ' + leadN + ' 个样本，无标准' : '14 天无样本'), '距上次上线 ' + (rel ? fval(rel.value, "时") + '（' + Z.stdText(rel) + '）' : ND)], rel ? Z.sk(rel.status) : "none")
    + k('返工率 · 返工 token 占比', rw ? fval(rw.value, "%") : ND, '', [rw ? Z.stdText(rw) : ND, '一次评审通过率 ' + (fp ? fval(fp.value, "%") + '（' + Z.stdText(fp) + '）' : ND)], rw ? Z.sk(rw.status) : "none")
    + '</section>';
  const you = '<section class="c-you"><b>需要你</b>' + (M.you.length ? M.you.map(x => '<span><em>' + fnum(x.n) + '</em>' + esc(x.what) + '</span>').join('') : '<span>没有需要你处理的事</span>') + '<small>' + esc(M.youNote) + '</small></section>';
  return '<div class="vc"><header class="z-head"><div class="z-brand"><b>Zenoforge</b>工厂总览 · 价值流图</div><div class="z-meta">' + Z.metaLine(M) + '</div></header>' + top + map + list + kpi + you + '</div>';
}};
})();
