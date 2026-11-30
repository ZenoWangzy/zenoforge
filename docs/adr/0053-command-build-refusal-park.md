# Park repeated command-build refusals
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Pair a normalized command-build refusal with the current unit head. After three consecutive identical refusals, park the unit; each later dispatch pass rechecks command construction without launching a worker and requeues only when the refusal reason or unit head changes, or command construction succeeds.
> **Do not:** count a main-only advance as a changed unit head or dispatch a fourth time for the same refusal and head.
> **Rejected:** Requeue on every tick, which repeats the same environment failure; park permanently, which cannot recover automatically after command construction becomes available.
> **Consequences:** The scheduler records the normalized reason, head SHA, and stop reason in unit history. A parked unit receives a local builder probe per tick, and normal pending-stage selection keeps it out of worker dispatch.
> **Terms:** command-build refusal, normalized failure reason, unit head, parked unit, dispatch pass

See [issue #2086](https://github.com/ZenoWangzy/zenoforge/issues/2086).
