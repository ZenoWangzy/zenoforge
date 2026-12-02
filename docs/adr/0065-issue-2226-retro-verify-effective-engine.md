# Retro verification follows effective engine exposure
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Judge a merged retro change in ten-session windows selected by the engine version that ran each session; when a session has no engine version, use the first pin-live time for the version carrying the merge commit. Report the candidate target and the first-pass review, repair-phase token and unmerged-terminal token guard metrics. A short window or a guard in its warning band produces `INCONCLUSIVE`; otherwise the target produces `IMPROVED` or `REGRESSED`.
> **Do not:** count sessions between merge and the first live pin as after evidence, or open a retraction from an inconclusive result.
> **Rejected:** split every session by merge time, because the old engine can run after merge and before the change is live.
> **Consequences:** Engine build metadata and pin-swap history are part of retro verification provenance. The verifier records the window sessions, target metric, guard metrics and verdict; only a regressed target with complete evidence opens retraction work.
> **Terms:** retro verification, effective engine exposure, pin-live time, guard metric, INCONCLUSIVE

See [issue #2226](https://github.com/ZenoWangzy/zenoforge/issues/2226) and [roadmap #1515](https://github.com/ZenoWangzy/zenoforge/issues/1515).
