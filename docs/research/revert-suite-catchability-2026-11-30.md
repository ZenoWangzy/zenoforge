# Revert suite catchability, 2026-11-30

Invoke the command through the worker's remote test entry: `mypc-exec <worktree> -- bash tools/measure-revert-catchability.sh <revert-commit>`. It replays the revert on `origin/main`, selects current tests with `engine/focused-test-paths.mjs`, and runs those tests through `tools/run-engine-tests.sh`.

The table covers the 23 commits titled `Revert ...` from `git log origin/main --since='14 days ago'` on 2026-11-30, using `origin/main` at `fa62465b`. The 23 commands ran through `mypc-exec`; each printed one result word and returned 0. Reapplication conflicts and empty reapplications were reported as `does not apply`; no test ran for those rows.

| Commit | Revert | Result | Replay detail / red test |
|---|---|---|---|
| `cb972d16` | Reject model settings in credentials env (#2056) | does not apply | Reapplication produced no change |
| `aaa8a9ee` | Cache PR file lists during landing admission (#1989) (#2009) | does not apply | Conflict: `engine/land-admit.sh` |
| `90e67569` | Fix merge admission for target repositories (#2002) | does not apply | Conflict: `engine/mac-autopilot/scheduler-gates-merge-entry.test.sh` |
| `d4183450` | land-admit: cache PR file lists by head SHA (#1910) (#1934) | does not apply | Conflict: `engine/land-admit.sh` |
| `5822cdc4` | fix: make sub-issue refresh conditional (#1890) (#1907) | does not apply | Conflict: `engine/gh-key-cache.test.sh` |
| `ba3dbf23` | Remove dead sandbox runner and push broker path (#1800) | does not apply | Conflict: `engine/bin/agent-sandbox-dispatch.test.sh` |
| `a62e7b74` | Re-land #1695 with a guard for the missing scheduler bridge helper (#1708) | does not apply | Conflict: `docs/agents/practices.md` |
| `d325c25d` | fix: reconcile remaining main-red engine suites (#1695) | does not apply | Conflict: `docs/agents/practices.md` |
| `cb074a90` | PT-4d: run hostinfo and admission tests on macOS (#1681) (#1683) | does not apply | Conflict: `.github/workflows/engine-tests.yml` |
| `8c14b533` | PT-4b: route admission reads through the platform seam (#1675) (#1677) | does not apply | Conflict: `engine/execution-admission.py` |
| `dcef8a01` | Measure proof browser lease wait health (#1661) | does not apply | Conflict: `engine/focused-test-paths.mjs` |
| `c32ddb5a` | Re-land remaining gh callers through the transport wrapper (Refs #1432) (#1646) (#1647) | does not apply | Conflict: `engine/factory/feeder.sh` |
| `5f33deb9` | Route the remaining gh callers through the transport wrapper (Refs #1432) (#1633) | does not apply | Conflict: `engine/factory/feeder.sh` |
| `b774ca68` | feat: ask-zeno routes over Matt skills, pstack, ub-mode and solve (#1507) | does not apply | Add/add conflict: `.agents/skills/ask-zeno/SKILL.md` |
| `bf432d9b` | Triage runs up to N batches in parallel (default 2) (#1492) (#1493) | does not apply | Conflict: `engine/issue-pipeline.sh` |
| `865754d5` | fix(gh): cache conditional REST GETs (#1444) (#1484) (#1486) | does not apply | Add/add conflict: `engine/gh-conditional-get.test.sh` |
| `06e6b87f` | fix: route implement marker checks through quota scope (#1453) (#1481) | does not apply | Conflict: `engine/mac-autopilot/codex-week-fallback.test.sh` |
| `72c0c121` | fix(supervisor): fall back to checkout config when main config is unreadable (#1464) | does not apply | Conflict: `engine/supervisor/lib/config.cjs` |
| `e59b11d3` | comments: comment ratchet, /delete-comment skill, no-comment implement rule (comment rollout step 1) (#1436) | does not apply | Conflict: `.github/workflows/engine-tests.yml` |
| `59c44b09` | feat(worker): place zc workers on a remote host (queue row 887) (#1346) (#1355) | does not apply | Conflict: `engine/bin/luna` |
| `afc17861` | fix(auto-pin): file one re-anchor issue for a broken pack patch anchor (#1325) | does not apply | Conflict: `engine/auto-pin.test.sh` |
| `85693414` | Batch per-item forks in scheduler and bell (#1304) | does not apply | Conflict: `engine/mac-autopilot/scheduler.d/harvest-workers.sh` |
| `eee5302a` | dispatch: park an implement unit while a native GitHub blocked-by issue is open and undelivered (row 300) | does not apply | Conflict: `engine/intake-priority-overlay.test.sh` |

Results: 0 caught, 0 not caught, 23 does not apply. The only empty replay was `cb972d16`; the other 22 stopped on the listed Git conflict. No focused tests went red because none of the 23 reapplications produced a testable patch.
