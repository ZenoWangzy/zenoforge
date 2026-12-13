# PROTOTYPE (throwaway): 2D dashboard overview, 3 variants

Designed 2026-12-13 for zenoforge#3684 at the founder's request (an opus subagent, from research/dashboard-design-2026-12-13.md).
Not wired into production. It reads `window.DASH` from `/dash/dashboard.data.js` and switches with `?variant=A|B|C` (bottom switcher, or the left/right arrow keys).

- A: Andon board (Toyota TPS): one big status, a light per station, red stations enlarged with where, how long, who.
- B: Stephen Few single screen: status word, top 3 attention rows, 6 signals as bullet graphs with Tufte sparklines.
- C: Value stream map: stations left to right with WIP and waits, the bottleneck highlighted, throughput, lead time and rework at the bottom.

The founder picks a variant; the pick becomes the spec for the next ticket. Delete this directory once that lands.
