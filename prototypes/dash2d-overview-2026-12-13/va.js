// 变体 A「Andon 现场看板」：丰田 Andon——整屏一个大状态，产线工位一排灯，亮红灯的工位放大写清卡在哪、等了多久、谁负责。
(function () {
const Z = window.ZF || globalThis.ZF, V = (globalThis.VARIANTS = globalThis.VARIANTS || {});
const {esc, fnum, fdur, WORD, SWORD, ND} = Z;
function lamp(s) {
  const q = s.s ? '<b>' + fnum(s.s.waiting) + '</b><small>在等</small>' : '<b class="nd">' + ND + '</b>';
  const sub = '<span>24 小时出 <b>' + (s.s ? fnum(s.s.out_24h) : ND) + '</b></span>' + (s.liveLbl ? '<span>' + s.liveLbl + ' <b>' + esc(s.liveVal) + '</b></span>' : '');
  return '<div class="a-st s-' + s.st + '"><div class="a-l"><i></i><span>' + SWORD[s.st] + '</span></div><div class="a-nm">' + esc(s.nm) + '</div><div class="a-q">' + q + '</div><div class="a-sub">' + sub + '</div></div>';
}
function card(s) {
  const t = s.top, x = s.s;
  const where = t ? esc(t.name) + ' <b>' + esc(t.val) + '</b><small>' + esc(t.rule) + (s.al.length > 1 ? ' · 另有 ' + (s.al.length - 1) + ' 项指标超标' : '') + '</small>'
    : x && x.status === "STALLED" ? '停滞超过上限' : ND;
  const wait = !x ? ND : x.waiting === 0 ? '没有在等的单<small>距上次出件 ' + fdur(x.stall_min) + '</small>'
    : '最久一单 <b>' + fdur(x.oldest_wait_min) + '</b><small>距上次出件 ' + fdur(x.stall_min) + '，停滞上限 ' + fdur(x.stall_bound_min) + '</small>';
  const who = (s.owners.length ? esc(s.owners.join('、')) : ND) + '<small>取自后台机制的督导人</small>';
  const site = x ? '在等 <b>' + fnum(x.waiting) + '</b> · 24 小时出 ' + fnum(x.out_24h) + (s.liveLbl ? ' · ' + s.liveLbl + ' ' + esc(s.liveVal) : '') : ND;
  return '<article class="a-card s-' + s.st + '"><header><i></i><b>' + esc(s.nm) + '</b><span>' + SWORD[s.st] + '</span></header><dl>'
    + '<dt>卡在哪</dt><dd>' + where + '</dd><dt>等了多久</dt><dd>' + wait + '</dd><dt>谁负责</dt><dd>' + who + '</dd><dt>现场</dt><dd>' + site + '</dd></dl></article>';
}
V.A = {name: "Andon 现场看板", render(M) {
  const v = M.verdict, red = M.stations.filter(s => s.st === "bad"), amb = M.stations.filter(s => s.st === "warn"), fwBad = M.groups.filter(g => g.st === "bad");
  const head = red.length ? red.length + ' 个工位亮红灯：' + red.map(s => esc(s.nm)).join(' · ') : amb.length ? amb.length + ' 个工位亮黄灯' : M.stations.some(s => s.st === "ok") ? '所有工位正常' : '工位无数据';
  const top = M.attention[0];
  const band = '<section class="a-band s-' + v + '"><div class="a-word">' + WORD[v] + '</div><div class="a-why"><div class="a-h">' + head + '</div><div class="a-s">'
    + (top ? '最先处理 · <b>' + esc(top.where) + '</b>：' + esc(top.what) + ' <b>' + esc(top.val) + '</b>（' + esc(top.rule) + '）' : '没有需要处理的问题') + '</div></div>'
    + '<div class="a-tally"><div><b>' + red.length + '</b><span>红灯工位</span></div><div><b>' + amb.length + '</b><span>黄灯工位</span></div><div><b>' + fwBad.length + '</b><span>全厂红灯</span></div></div></section>';
  const lamps = '<section class="a-line"><div class="a-cap">产线工位<small>灯色 = 工位停滞判定与该工位健康指标中最差的一项；样本少不点灯。工位数据读取于 ' + (M.stationsAt ? Z.utc(M.stationsAt) : ND) + '</small></div><div class="a-row">'
    + M.stations.map(lamp).join('<span class="a-arr" aria-hidden="true">›</span>') + '</div></section>';
  const fw = '<section class="a-fwrow"><div class="a-cap">全厂<small>不属于单个工位的指标组，显示每组最超标的一项</small></div><div class="a-fwg">' + M.groups.map(g => '<div class="a-fw s-' + g.st + '" title="' + esc(g.top ? g.top.name + ' ' + g.top.val + '（' + g.top.rule + '）' : '') + '"><i></i><b>' + esc(g.nm) + '</b><span>'
    + (g.top ? esc(g.top.name) + ' <em>' + esc(g.top.val) + '</em>' : g.st === "none" ? ND : '正常') + '</span></div>').join('') + '</div></section>';
  const reds = red.slice().sort((a, b) => b.i - a.i).slice(0, 4);
  const cards = reds.length ? '<section class="a-cards">' + reds.map(card).join('') + '</section>' : '';
  const you = '<section class="a-you"><div class="a-cap">需要你</div>' + (M.you.length ? M.you.map(x => '<div class="a-y"><b>' + fnum(x.n) + '</b><span>' + esc(x.what) + '</span></div>').join('') : '<span>没有需要你处理的事</span>')
    + '<small>' + esc(M.youNote) + '</small></section>';
  return '<div class="va"><header class="z-head"><div class="z-brand"><b>Zenoforge</b>工厂总览 · 现场看板</div><div class="z-meta">' + Z.metaLine(M) + '</div></header>'
    + band + '<div class="a-body">' + lamps + fw + cards + you + '</div></div>';
}};
})();
