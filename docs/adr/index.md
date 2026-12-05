# Architecture decision records

ADRs record surprising, hard-to-reverse decisions that result from a real trade-off; read the Do not lines before changing the area.

The table records numbered ADRs. New decisions use `issue-<issue>-<slug>.md`; when a decision is numbered under ADR 0015, prefix that stem as `NNNN-issue-<issue>-<slug>.md`. Workers adding a numbered ADR run `node tools/next-adr-number.mjs` and use its output. Run `node tools/render-indexes.mjs adr` for the complete table, including entries derived from their headers.

| ADR | Decision | Status | Terms |
|---|---|---|---|
| [0001](0001-orchestrator-is-deterministic-code.md) | The orchestrator is deterministic code, not an agent. | accepted | issue loop, unit loop, tick, detached worker, stage chain |
| [0002](0002-issue-loop-never-merges.md) | The issue loop never merges; only the unit loop's merge queue merges. | accepted | issue loop, unit loop, merge queue, merge lane, `--match-head-commit` |
| [0003](0003-matt-skills-vendored-byte-identical.md) | Matt skills are vendored byte-identical at a pinned commit and never hand-edited. | accepted | Matt skills, vendored, pinned commit, `.agents/skills/`, `tools/sync-matt-skills.sh` |
| [0004](0004-human-exits-are-gaps.md) | Human exits (ready-for-human, needs-info) are gaps to remove, not features. | accepted | ready-for-human, needs-info, needs-owner, needs-advisor, transient model verdict |
| [0005](0005-repair-is-capped.md) | Repair is capped and escalates; a failed fix run does not chain more fix runs. | accepted | repair cap, escalation steps, `work_retry`, `conclude`, rounds |
| [0006](0006-review-uses-different-provider.md) | Review runs on a different provider from the implementer when one is available. | accepted | cross-provider review, review role, implementer, `review_provider_fallback`, availability |
| [0007](0007-file-size-only-shrinks-above-cap.md) | File size only shrinks above the cap. | accepted | enforced rules, size ratchet, cap, shrink, `tools/size-ratchet.sh` |
| [0008](0008-suppression-directives-need-adr-backed-exceptions.md) | Suppression directives need ADR-backed exceptions. | accepted | suppression directive, suppression ratchet, ADR-backed exception |
| [0009](0009-skip-ci-must-not-hide-tested-files.md) | Skip-CI commits must not hide tested files. | accepted | skip-CI commit, test reference, direct-main admission |
| [0010](0010-clean-host-ci-uses-init-dry-run.md) | Clean-host CI uses init dry-run. | accepted | clean-host install, `init --dry-run`, doctor, GitHub Actions |
| [0011](0011-retro-lessons-without-measured-gain-are-withdrawn.md) | Retro lessons without measured gain are withdrawn. | accepted | admitted lesson, engine-version window, withdrawal event |
| [0012](0012-retro-admission-requires-paired-eval.md) | Retro lesson admission requires paired eval evidence. | accepted | automated-check candidate, paired evaluation, frozen case, lesson fragment |
| [0013](0013-auto-pin-attempt-logs.md) | Auto-pin retries archive the previous attempt. | accepted | auto-pin, pin attempt, retry, `tools/auto-pin.sh` |
| [0014](0014-release-lane-acquire-waits-through-lease.md) | Release lane acquisition waits through lease takeover. | accepted | release lane, lease takeover, `COORD_LEASE_SECONDS`, `ZF_COORD_RELEASE_LANE_WAIT_SECONDS` |
| [0015](0015-prs-use-unique-adr-numbers.md) | PRs reserve unique ADR numbers. | accepted | ADR number, open PR, `origin/main` |
| [0016](0016-engine-pr-ci-test-receipts.md) | PR CI supplies test receipts for engine work. | accepted | test receipt, same-head PR CI, engine worker, `tools/test-receipt.sh` |
| [0017](0017-fresh-snapshot-before-writer-admission.md) | Coordinated code-writing dispatches force a fresh footprint snapshot after claim acquisition. | accepted | unit loop, writer claim, footprint, snapshot refresh |
| [0018](0018-pr-ci-wall-percentiles-require-five-samples.md) | PR CI wall p50 and p90 enter the scorecard only after five completed PR runs. | accepted | PR CI wall time, p50, p90, sample threshold |
| [0019](0019-pipeline-timer-reconciliation.md) | Pipeline timers reconcile at convergence and outside the issue loop. | accepted | pipeline timer, pin convergence, issue loop, supervisor, unitgen, outage marker |
| [0020](0020-git-credential-helper-attribution.md) | Credential helper rows carry the Git subcommand that started them. | accepted | credential helper, Git subcommand, gh measurement row |
| [0021](0021-pr-failed-cancelled-runner-share.md) | PR failed and cancelled runner time is a share of all PR runner time. | accepted | PR CI, runner minutes, failed job, cancelled job, node health |
| [0022](0022-deployment-status-cache-ttl.md) | Dashboard and queue-reconcile deployment status reads use a bounded shared cache. | accepted | production deployment, deployment ID, status, TTL |
| [0023](0023-main-push-concurrency.md) | Main push concurrency preserves per-commit verdicts. | accepted | main push, pending run, per-commit verdict, main-red-revert |
| [0028](0028-add-only-index-fragments.md) | Independent entries avoid shared index conflicts. | accepted | ADR, practice, health row, size baseline, merge lane |
| [0030](0030-aged-pr-reservation-and-recovery.md) | Aged PR actions reserve work before unlocked GitHub writes and recover on the next tick. | accepted | aged PR, scheduler lock, refill, reservation, recovery |
| [0033](0033-dispatch-pass-snapshots.md) | A dispatch pass shares a worker census and validated footprint wait snapshot, retaining fresh writer admission. | accepted | unit loop, dispatch pass, worker census, footprint wait, writer admission |
| [0035](0035-release-station-follows-green-main.md) | Release stations select the newest green main commit after the deployed commit. | accepted | release station, Postsubmit, deployment, first-parent history |
| [0038](0038-share-scheduler-model-with-triage.md) | The live unit loop shares its model override with triage through per-target runtime state. | accepted | unit loop, issue loop, model override, detached worker |
| [0039](0039-focused-pr-ci-jobs.md) | Focused PR CI reserves full platform coverage for main. | accepted | focused selection, suite job, job queue wait, main verdict |
| [0041](0041-retry-pr-opens-outside-ledger-lock.md) | PR-open retries reserve the unit before unlocked GitHub calls and revalidate ledger writes. | accepted | PR open, orphan recovery, scheduler ledger lock, reservation, compare-and-set |
| [0045](0045-dashboard-view-deadline.md) | Dashboard views are bounded from launch and publish partial data before termination. | accepted | dashboard view, partial snapshot, views lock, scheduler startup |
| [0043](0043-evidence-for-held-issue-rechecks.md) | Re-check free-text holds from observable condition changes and forward holds without a recent result to the supervisor after 24 hours. | accepted | issue loop, hold, condition, re-check, head-watch |
| [0044](0044-graphql-rest-fallback-continuity.md) | REST fallback checks the completed GraphQL prefix before continuing a paginated read. | accepted | GraphQL gateway, REST fallback, pagination continuity, gh call-site measurement |
| [0046](0046-check-the-prepared-pin-before-merge.md) | Prepare an immutable engine artifact from its selected full SHA and run its engine-owned build, check and preflight before merge. | accepted | engine pin, engine release artifact, engine-owned gate, full SHA |
| [0048](0048-read-only-worker-briefs.md) | Enforce read-only worker briefs at the operating-system boundary for both backends, using a private runtime directory and a separately authorized report file. | accepted | worker, brief, read-only, report |
| [0049](0049-declare-host-timer-config.md) | Explicitly declared host timer configuration takes precedence without bypassing the engine code guard. | accepted | host-ops, timer configuration, engine code, stale-copy guard |
| [0050](0050-target-attributes-for-size-admission.md) | Size admission excludes target-marked generated paths and records their changed lines separately. | accepted | size admission, generated path, target branch, `linguist-generated` |
| [0051](0051-github-stage-label-model.md) | The shared issue and unit loops are model-checked at the GitHub stage-label writer, preserving known counterexamples. | accepted | GitHub stage label, issue loop, unit loop, shared transition writer, stale read |
| [0052](0052-dashboard-health-views-locks.md) | A full views pass logs a busy dashboard lock and still runs health scoring under a separate lock. | accepted | dashboard, health scoring, views lock, full views |
| [0054](0054-conflicting-revert-property-probes.md) | Conflicting targeted reverts are judged by their owning property test against the pre-revert source. | accepted | revert replay, property test, focused test |
| [0058](0058-relanded-change-replay-proof.md) | A restored change must prove that a registered escape-test catches the original failure after replay. | accepted | re-land, main revert, escape-test, replay proof |
| [0055](0055-intake-skip-waiters-use-ready-age.md) | Keep one active JSONL row per eligible intake issue skipped after the current capacity target; offer saved waiters before fresh candidates by ready age when intake runs again. | accepted | intake candidate, capacity waiter, ready age |
| [0059](issue-2157-merge-pr-refusal-classes.md) | Engine merge refusals expose stable classes; unit-owned `fix` routes to repair. | accepted | merge-pr refusal, refusal class, CI receipt, merge lane |
| [0060](0060-issue-2136-engine-pin-state.md) | The desired full engine SHA lives in Zenoforge host state and selects an immutable engine artifact; artifact build and preflight need no target checkout or product config, while `engine-live` remains the active and rollback pointer. | accepted | engine pin, desired pin, active pin, engine release artifact, `engine-live` |
| [0056](0056-factory-operation-config-precedence.md) | Factory-operation settings resolve from host files before engine defaults. | accepted | factory-operation config, hand priority, scheduling policy, ROI prices |
| [0057](0057-command-build-refusal-park.md) | Park units after three repeated command-build refusals and recheck automatically without dispatching a worker. | accepted | command-build refusal, normalized failure reason, unit head, parked unit, dispatch pass |
| [0059](0059-issue-2153-blocker-root-graph-cache.md) | Reuse the saved blocker-root graph only after a clean issue-update probe; invalidate it before full reads and replace it only after a successful sweep. | accepted | blocker-root sweep, open-issue graph, issue update search, snapshot cache |
| [0061](0061-issue-2163-dispatch-pending-step-lock-window.md) | A dispatch pass keeps a nonblocking pass lease while releasing the dispatch step lock before GitHub work. | accepted | unit loop, dispatch pass, dispatch pass lease, step lock, refill |
| [0062](0062-issue-2154-bounded-traffic-baseline.md) | Derive traffic bounds from up to 14 complete days within a bounded 30-day lookback. | accepted | complete traffic day, traffic baseline, scorecard |
| [0063](0063-issue-2198-roadmap-tree-snapshot.md) | Reuse roadmap trees after a clean issue probe. | accepted | issue loop, roadmap admission, issue update probe, roadmap tree snapshot |
| [0064](0064-issue-2067-github-fetch-attribution.md) | GitHub measurement windows attribute API and bounded Git fetch bytes to scope and caller; read caching lasts one dispatch cadence and stays capped. | accepted | GitHub fetch, measurement window, process scope, cache hit, repeated path, packfile bytes |
| [0065](0065-issue-2226-retro-verify-effective-engine.md) | Judge merged retro changes by effective engine exposure and report guard metrics with an INCONCLUSIVE verdict when evidence is insufficient or guards warn. | accepted | retro verification, effective engine exposure, pin-live time, guard metric, INCONCLUSIVE |
| [0067](0067-issue-2278-roadmap-placement-retry.md) | Roadmap issue placement stores a bounded outcome and retries only the incomplete native parent or milestone write. | accepted | roadmap issue, native parent, milestone, placement outcome, retry |

| [0066](0066-issue-2301-adr-number-allocation.md) | Workers allocate the next ADR number from origin/main and every open PR. | accepted | ADR number, allocator, open PR, origin/main |

## Added decisions

| ADR | Decision | Status | Terms |
|---|---|---|---|
| [0068](0068-issue-2451-main-red-teammate-revert.md) | When CI attributes a main-red culprit to the repository owner or an author in `teammate_pr_authors`, leave the commit on main and open or update one issue assigned to its author, marked `session-owned`, and containing the commit, failed workflow run, and failure message. Log `MAIN-RED-TEAMMATE`; keep the automatic revert path for factory-authored culprits. This supersedes ADR-0004 only for attributed main-red commits. | accepted | main-red culprit, teammate author, factory author, `session-owned` |
| [issue-2056-main-revert-retires-suites](issue-2056-main-revert-retires-suites.md) | When a main revert removes selectable engine suites added by the culprit, push one retirement entry per suite in a follow-up commit in the same push, keyed to the revert SHA. | accepted | main-red-revert, suite-set-check, retired-suites, baseline suite |
| [issue-2078-scheduler-tick-guard](issue-2078-scheduler-tick-guard.md) | Loop-launched and direct full scheduler ticks take the same nonblocking process-owned record lock for the whole tick. A competing full tick returns 75; the loop follows its existing retry cadence. The lock survives exec but is not inherited on fork, so it ends with the full tick even when detached children remain. | accepted | unit loop, full tick, scheduler lock, timeout, detached worker, station |
