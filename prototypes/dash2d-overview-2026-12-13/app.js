// 变体切换条与数据加载：先画外壳，再异步加载约 25 MB 的 /dash/dashboard.data.js；加载完成后 body[data-ready=1]。
(function () {
const KEYS = ["A", "B", "C"], app = document.getElementById("app"), sw = document.getElementById("sw");
let cur = (new URLSearchParams(location.search).get("variant") || "A").toUpperCase(); if (!KEYS.includes(cur)) cur = "A";
let model = null, failed = null;
function paint() {
  const V = window.VARIANTS[cur];
  document.body.className = "v-" + cur; document.title = "总览原型 " + cur + " · " + V.name;
  sw.innerHTML = '<button type="button" data-d="-1" aria-label="上一个变体">‹</button><span><b>' + cur + '</b>' + V.name + '</span><button type="button" data-d="1" aria-label="下一个变体">›</button>';
  if (failed) app.innerHTML = '<div class="loading">无数据：' + ZF.esc(failed) + '</div>';
  else if (model) { try { app.innerHTML = V.render(model); } catch (e) { console.error(e); app.innerHTML = '<div class="loading">渲染失败：' + ZF.esc(e.message) + '</div>'; } }
}
function go(d) { cur = KEYS[(KEYS.indexOf(cur) + d + KEYS.length) % KEYS.length]; const u = new URL(location.href); u.searchParams.set("variant", cur); history.replaceState(null, "", u); paint(); }
sw.addEventListener("click", e => { const b = e.target.closest("button[data-d]"); if (b) go(+b.dataset.d); });
addEventListener("keydown", e => { const t = e.target; if (t && t.closest && t.closest("input,textarea,select,[contenteditable]")) return;
  if (e.key === "ArrowLeft") go(-1); else if (e.key === "ArrowRight") go(1); });
paint();
const s = document.createElement("script"); s.src = "/dash/dashboard.data.js";
s.onload = () => { try { if (!window.DASH) throw new Error("window.DASH 未定义"); model = ZF.build(window.DASH); } catch (e) { failed = e.message; } paint(); document.body.dataset.ready = "1"; };
s.onerror = () => { failed = "/dash/dashboard.data.js 读取失败"; paint(); document.body.dataset.ready = "1"; };
document.body.appendChild(s);
})();
