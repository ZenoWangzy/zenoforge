# 3460-zf-3210-fixfwd

- Removed the required-field exemptions for `candidate_problems` and `selected_problem`; fork schemas that omit either field now fail preflight.
- Runtime plan validation now requires every plan-object field. Explicit `plan: null` is accepted and leaves the worker brief unchanged; missing or malformed plans still receive one corrective re-ask.
- Focused tests passed on WSL: `node --test engine/advisor-plan.test.mjs` (9/9) and `bash engine/publish-preflight/prompt-contract-check.test.sh`.
- Detailed findings and before/after proof: `REPORT.md`.
- PR: https://github.com/ZenoWangzy/zenoforge/pull/3244.
