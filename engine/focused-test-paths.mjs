import { execFileSync } from 'node:child_process';
import { readFileSync, realpathSync, existsSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { zfConfigJson } from './pack-dir.mjs';
// Where the pack sits in the target repository (ZF_PACK_REL, config.sh). The tables and rules below name pack paths as
// engine/...; packPath re-roots one onto PACK_PREFIX. Same string unless the deployment moved the pack.
const PACK_REL = process.env.ZF_PACK_REL || 'engine';
const PACK_PREFIX = `${PACK_REL}/`;
const packPath = (path) => path.startsWith('engine/') ? PACK_PREFIX + path.slice('engine/'.length) : path;
export const AUDIT_TESTS = new Map(Object.entries(JSON.parse(readFileSync(new URL('./repo-wide-audit-tests.json', import.meta.url), 'utf8'))).map(([path, tests]) => [packPath(path), tests.map(packPath)]));
const AUDIT_PATTERNS = [...AUDIT_TESTS].map(([path, tests]) => [new RegExp(`^${path.replace(/[.+^${}()|\\]/g, '\\$&').replace(/\*/g, '.*').replace(/\?/g, '.').replace(/\[!/g, '[^')}${path.endsWith('/') ? '.*' : ''}$`), tests]);
const DEPENDENCY_FILE_TESTS = Object.freeze([
  // Suites that import an installed package (yaml) or spawn loaders, plus suites naming the files.
  'engine/ci-priority-lane.test.mjs', 'engine/ci-runner-lanes.test.mjs',
  'engine/check-rulings.test.sh',
  'engine/ci-toolchain-preflight.test.mjs',
  'engine/landing-fast-path.test.mjs',
  'engine/ci-infrastructure-focused.test.sh',
  'engine/link-worktree-dependencies.test.sh',
  'scripts/ci/dagger-input.test.mjs',
  'scripts/ensure-ci-runner-disk.test.mjs',
  'scripts/deploy-regression-contract.test.mjs',
].map(packPath));
export const CI_TREE_TESTS = Object.freeze([
  'engine/ci-infrastructure-focused.test.sh', 'engine/ci-toolchain-preflight.test.mjs',
  'engine/ci-wiring-pr-skips-full-plane.test.mjs',
  'scripts/ci/dagger-input.test.mjs',
  'scripts/ci/dagger-run.test.mjs',
  'scripts/ci/prepare-dagger-input.test.mjs',
].map(packPath));
export const RELATED_TESTS = (await import('./related-tests-dir.mjs').catch(() => ({ addRelatedTestFragments: (map) => map }))).addRelatedTestFragments(new Map([ // new rows: related-tests.d/*.json; a lone copy of this file has none

  ['tools/main-red-revert.sh', ['tools/main-red-revert.test.sh', 'tools/pin-fail-triage.test.sh']], ['tools/pin-fail-triage.sh', ['tools/pin-fail-triage.test.sh']],
  ['engine/supervisor/**', ['engine/supervisor.test.sh']],
  ['engine/eval/graders.mjs', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['engine/eval/compare.mjs', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['engine/eval/run-eval.mjs', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['engine/eval/stage-call.sh', ['engine/bin/agent-sandbox-dispatch.test.sh', 'engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['engine/eval/cases/triage.json', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['.zenoforge/eval/cases/triage.json', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['engine/eval/cases/advisor.json', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['.zenoforge/eval/cases/advisor.json', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['engine/eval/cases/implement.json', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['.zenoforge/eval/cases/implement.json', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['engine/eval/cases/review.json', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['.zenoforge/eval/cases/review.json', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['engine/eval/cases/end-to-end.json', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['.zenoforge/eval/cases/end-to-end.json', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['.zenoforge/eval/cases/supervisor.json', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['engine/eval/README.md', ['engine/eval/graders.test.mjs', 'engine/eval/compare.test.mjs', 'engine/eval/runner.test.mjs', 'engine/eval/cases.test.mjs']],
  ['engine/codex-repair-run.sh', ['engine/repair-resume.test.sh']],
  ['engine/mac-autopilot/scheduler.sh', [
    'engine/repair-resume.test.sh', 'engine/mac-autopilot/scheduler.test.sh', 'engine/mac-autopilot/scheduler-gates.test.sh', 'engine/mac-autopilot/scheduler.d/dispatch-station.test.sh', 'engine/mac-autopilot/scheduler-self-check.test.sh',
    'engine/mac-autopilot/worker-rules-lanes.test.sh', 'engine/mac-autopilot/usage_reader.test.sh', 'engine/mac-autopilot/scheduler.d/footprint-convoy.test.sh', 'engine/mac-autopilot/token-spend-gate.test.sh',
  ]],
  ['engine/mac-autopilot/scheduler.d/models.sh', ['engine/mac-autopilot/models-shape.test.sh']], ['engine/mac-autopilot/arbiter_health.py', ['engine/mac-autopilot/node_health.test.sh']], ['engine/mac-autopilot/explore_health.py', ['engine/mac-autopilot/node_health.test.sh']], ['engine/mac-autopilot/health_standards.py', ['engine/mac-autopilot/health-standards.test.sh', 'engine/mac-autopilot/node_health.test.sh', 'engine/mac-autopilot/proof-browser-health.test.sh']], ['engine/mac-autopilot/health-standards.json', ['engine/mac-autopilot/health-standards.test.sh', 'engine/mac-autopilot/node_health.test.sh', 'engine/mac-autopilot/proof-browser-health.test.sh']], ['engine/mac-autopilot/station_standards.py', ['engine/mac-autopilot/node_health.test.sh', 'engine/mac-autopilot/proof-browser-health.test.sh']], ['engine/mac-autopilot/live_delivery.py', ['engine/mac-autopilot/health-standards.test.sh', 'engine/mac-autopilot/node_health.test.sh', 'engine/mac-autopilot/proof-browser-health.test.sh']], ['engine/mac-autopilot/proof_browser_run.py', ['engine/mac-autopilot/proof-browser-health.test.sh']], ['engine/mac-autopilot/proof_browser_health.py', ['engine/mac-autopilot/proof-browser-health.test.sh']], ['engine/mac-autopilot/proof-browser-health.test.sh', ['engine/mac-autopilot/proof-browser-health.test.sh']], ['engine/mac-autopilot/release_batch.py', ['engine/mac-autopilot/node_health.test.sh']], ['engine/mac-autopilot/cancel_audit.py', ['engine/mac-autopilot/node_health.test.sh']],
  ['engine/mac-autopilot/gen_dashboard.py', ['engine/mac-autopilot/models-shape.test.sh']], ['engine/mac-autopilot/intake_rows.py', ['engine/mac-autopilot/intake-auto-filed.test.sh']], ['engine/mac-autopilot/founder_reqs.py', ['engine/mac-autopilot/dashboard-front.test.sh', 'engine/mac-autopilot/founder_reqs.test.sh']],
  ['engine/mac-autopilot/dashboard.html', ['engine/mac-autopilot/models-shape.test.sh']],
  ['engine/incident-rule.sh', ['engine/mac-autopilot/incident-prior-art-gate.test.sh']],
  ['engine/mac-autopilot/bell.sh', ['engine/mac-autopilot/advisor-provider-missing.test.sh']],
  ['engine/issue-pipeline.sh', [
    'engine/issue-pipeline-maintenance-budget.test.sh',
    'engine/issue-pipeline.test.sh', 'engine/intake-blocked-by-tick.test.sh',
    'engine/main-red-bisect.test.sh',
    'engine/sweep-unlabeled-issues.test.sh', 'engine/batch-units-slice.test.sh',
  ]],
  ['engine/issue-pipeline-maintenance-budget.test.sh', ['engine/issue-pipeline-maintenance-budget.test.sh']],
  ['engine/lib.d/holds.sh', ['engine/hold.test.sh']], ['engine/lib.d/hand-dependency.sh', ['engine/intake-blocked-by-tick.test.sh', 'engine/hand-blocked-on-dependency.test.sh', 'engine/intake-backlog.test.sh']], ['engine/lib.d/issue-rest.sh', ['engine/issue-rest.test.sh', 'engine/hold.test.sh', 'engine/hold-rule.test.sh', 'engine/mac-autopilot/supervisor-arbiter.test.sh']], ['engine/lib.d/hold-rule.sh', ['engine/hold-rule.test.sh', 'engine/hold.test.sh']],
  ['engine/hold.test.sh', ['engine/hold.test.sh']],
  ['engine/mac-autopilot/advisor-provider-missing.test.sh', ['engine/mac-autopilot/advisor-provider-missing.test.sh']],
  ['engine/mac-autopilot/scheduler.d/review-rules.sh', ['engine/mac-autopilot/incident-prior-art-gate.test.sh']], ['engine/mac-autopilot/scheduler.d/self-check.sh', ['engine/mac-autopilot/scheduler-gates.test.sh', 'engine/mac-autopilot/scheduler.d/dispatch-census-capacity.test.sh']],
  ['engine/mac-autopilot/scheduler.d/stop-loss.sh', ['engine/mac-autopilot/noop-repair-rounds.test.sh', 'engine/mac-autopilot/scheduler.d/dispatch-station.test.sh']], ['engine/mac-autopilot/scheduler.d/harvest-workers.sh', ['engine/mac-autopilot/incident-report-resume.test.sh']], ['engine/mac-autopilot/scheduler.d/worker-command.sh', ['engine/mac-autopilot/incident-report-resume.test.sh', 'engine/mac-autopilot/worker-command.test.sh']], ['engine/hotfix/hf-release.sh', ['engine/hotfix/hf-release.test.sh', 'engine/batch-units-slice.test.sh']], ['engine/hotfix/hf-merge.sh', ['engine/hotfix/hf-merge.test.sh', 'engine/batch-units-slice.test.sh']], ['engine/web-advisor-provider-job.sh', ['engine/web-advisor-provider-job.test.sh', 'engine/batch-units-slice.test.sh']], ['engine/providers/web-advisor-provider.sh', ['engine/batch-units-slice.test.sh']], ['engine/mac-autopilot/scheduler.d/health-release.sh', ['engine/mac-autopilot/scheduler.test.sh', 'engine/batch-units-slice.test.sh']], ['engine/batch-units-slice.test.sh', ['engine/batch-units-slice.test.sh']], ['engine/mac-autopilot/scheduler.d/harvest-collect.sh', ['engine/mac-autopilot/harvest-late-report.test.sh']], ['engine/mac-autopilot/scheduler.d/pr-body.sh', ['engine/mac-autopilot/pr-body-merge-lane.test.sh', 'engine/mac-autopilot/pr-body-rerender.test.sh']], ['engine/mac-autopilot/scheduler.d/lock-free-calls.sh', ['engine/mac-autopilot/stuck-worker-disposition.test.sh', 'engine/mac-autopilot/harvest-late-report.test.sh']],
  ['engine/mac-autopilot/scheduler.d/evals-arbiter.sh', ['engine/mac-autopilot/noop-repair-rounds.test.sh', 'engine/mac-autopilot/eval-regression-revert.test.sh']],
  ['engine/mac-autopilot/scheduler.d/supervisor-arbiter.sh', ['engine/bin/agent-sandbox-dispatch.test.sh', 'engine/mac-autopilot/noop-repair-rounds.test.sh', 'engine/mac-autopilot/scheduler.test.sh']],
  ['engine/mac-autopilot/scheduler.d/ci-admission.sh', ['engine/mac-autopilot/scheduler-gates-ci-slots.test.sh', 'engine/mac-autopilot/scheduler.d/ci-admission-draft-starve.test.sh']],
  ['engine/mac-autopilot/scheduler.d/ci-status.sh', ['engine/mac-autopilot/no-finding-repair-route.test.sh']],
  ['engine/mac-autopilot/scheduler.d/ci-stuck-unqueued.sh', ['engine/mac-autopilot/scheduler.d/ci-merge-admission-batch.test.sh']],
  ['engine/mac-autopilot/scheduler.d/harvest-station.sh', ['engine/mac-autopilot/scheduler.d/harvest-station.test.sh', 'engine/mac-autopilot/claude-implement-harvest.test.sh']],
  ['engine/mac-autopilot/scheduler.d/merge-lane.sh', ['engine/mac-autopilot/scheduler-gates-merge-entry.test.sh', 'engine/mac-autopilot/scheduler-gates-merge-station.test.sh', 'engine/mac-autopilot/scheduler.d/ci-merge-admission-batch.test.sh', 'engine/mac-autopilot/scheduler.d/merge-tree-sweep.test.sh', 'engine/mac-autopilot/scheduler.d/merge-result-check.test.sh']],
  ['engine/mac-autopilot/scheduler.d/footprint.sh', ['engine/mac-autopilot/scheduler.d/footprint-convoy.test.sh', 'engine/mac-autopilot/scheduler.d/footprint-scope-memo.test.sh']],
  ['engine/mac-autopilot/scheduler.d/intake.sh', ['engine/mac-autopilot/intake-existing-walk.test.sh', 'engine/mac-autopilot/intake-handoff-skip.test.sh', 'engine/mac-autopilot/scheduler.d/footprint-convoy.test.sh', 'engine/mac-autopilot/scheduler.d/recut-reopen.test.sh']], ['engine/mac-autopilot/scheduler.d/recut-reopen.sh', ['engine/mac-autopilot/scheduler.d/recut-reopen.test.sh']],
  ['engine/mac-autopilot/scheduler.d/units.sh', ['engine/mac-autopilot/scheduler.d/footprint-convoy.test.sh', 'engine/mac-autopilot/dependencies-onepass.test.sh']], ['engine/mac-autopilot/scheduler.d/dependencies-fresh.sh', ['engine/mac-autopilot/dep-dead-sweep.test.sh', 'engine/mac-autopilot/scheduler.d/dep-fresh-tick.test.sh']], ['engine/mac-autopilot/scheduler.d/dependencies.sh', ['engine/mac-autopilot/dependencies-onepass.test.sh', 'engine/mac-autopilot/dep-dead-sweep.test.sh']], ['engine/mac-autopilot/flow_unstarted_health.py', ['engine/mac-autopilot/node_health.test.sh']],
  ['docs/agents/issue-pipeline.md', ['engine/repair-resume.test.sh']],
  ['package.json', DEPENDENCY_FILE_TESTS],
  ['pnpm-lock.yaml', DEPENDENCY_FILE_TESTS],
  ['pnpm-workspace.yaml', DEPENDENCY_FILE_TESTS],
  ['.dagger/**', CI_TREE_TESTS],
  ['scripts/ci/**', [...CI_TREE_TESTS, 'engine/blind-rerun-gate.test.sh']],
  ['.github/workflows/agent-workflow-contract.yml', [
    'engine/ci-priority-lane.test.mjs',
    'engine/pipeline-system-deliver.test.mjs',
    'scripts/deploy-regression-contract.test.mjs',
  ]],
  // The worker prompt reads the product-boundary lines from CLAUDE.md.
  ['CLAUDE.md', [
    'engine/mac-autopilot/worker-rules-lanes.test.sh', 'engine/mac-autopilot/eval-regression-revert.test.sh',
    'engine/mac-autopilot/worker-command.test.sh', 'engine/land-admit.test.sh',
    'engine/matt-skills.test.sh', 'engine/triage-claude-fallback.test.sh',
  ]],
  ['CONTRIBUTING.md', ['engine/mac-autopilot/worker-rules-lanes.test.sh']],
  ['GLOSSARY.md', ['engine/mac-autopilot/worker-rules-lanes.test.sh']],
  ['docs/adr/**', ['engine/mac-autopilot/worker-rules-lanes.test.sh', 'engine/practices-index.test.mjs']],
  ['.trellis/spec/**', ['engine/mac-autopilot/worker-rules-lanes.test.sh']],
  ['engine/mac-autopilot/required-pr-checks.json', [
    'engine/ci-priority-lane.test.mjs',
    'engine/hold.test.sh',
    'engine/lib.test.sh',
    'engine/merge-gate-checks-fail-closed.test.sh',
    'engine/mac-autopilot/scheduler-gates.test.sh',
    'engine/sweep-merges.test.sh',
    'scripts/deploy-regression-contract.test.mjs',
  ]],
  ['.zenoforge/mac-autopilot/required-pr-checks.json', [
    'engine/lib.test.sh',
    'engine/mac-autopilot/scheduler-gates.test.sh',
    'engine/hotfix/hf-merge.test.sh',
  ]],
  ['.zenoforge/mac-autopilot/NODE-HEALTH.md', [
    'engine/mac-autopilot/dashboard-front.test.sh',
    'engine/mac-autopilot/node_health.test.sh',
  ]],
  ['.zenoforge/mac-autopilot/config.template.json', [
    'engine/mac-autopilot/scheduler-gates.test.sh',
    'engine/mac-autopilot/start.test.sh',
  ]],
  ['.zenoforge/mac-autopilot/product-lane-skills.txt', ['engine/mac-autopilot/scheduler-gates.test.sh']],
  ['.zenoforge/model-policy.default.json', [
    'engine/lib.test.sh',
    'engine/apply-model-policy-default-view.test.sh',
  ]],
  ['.zenoforge/prompts/advisor-batch.md', ['engine/run-advisor-batch.test.sh', 'engine/advisor-plan.test.mjs', 'engine/advisor-plan-brief.test.sh', 'engine/advisor-plan-batch.test.sh']],
  ['.zenoforge/prompts/advisor.md', ['engine/run-advisor.test.sh', 'engine/run-advisor-batch.test.sh', 'engine/advisor-plan.test.mjs', 'engine/advisor-plan-brief.test.sh', 'engine/advisor-plan-batch.test.sh']],
  ['.zenoforge/prompts/advisor.schema.json', ['engine/run-advisor.test.sh', 'engine/run-advisor-batch.test.sh', 'engine/advisor-plan.test.mjs', 'engine/advisor-plan-brief.test.sh', 'engine/advisor-plan-batch.test.sh']],
  ['.zenoforge/prompts/agent-settings.json', [
    'engine/eval/runner.test.mjs',
    'engine/run-advisor.test.sh',
    'engine/run-advisor-batch.test.sh',
    'engine/run-recut.test.sh',
    'engine/run-triage.test.sh',
    'engine/run-triage-batch.test.sh',
  ]],
  ['.zenoforge/prompts/founder-outcome.schema.json', ['engine/notify.test.sh']],
  ['.zenoforge/prompts/implement-contract.md', ['engine/eval/runner.test.mjs']],
  ['.zenoforge/prompts/triage.md', ['engine/run-triage.test.sh', 'engine/run-triage-batch.test.sh']],
  ['.zenoforge/prompts/triage.schema.json', ['engine/run-triage.test.sh', 'engine/run-triage-batch.test.sh']],
  ['.zenoforge/prompts/recut.md', ['engine/run-recut.test.sh']],
  ['.zenoforge/prompts/recut.schema.json', ['engine/run-recut.test.sh']],
  ['.zenoforge/prompts/review-contract.md', [
    'engine/mac-autopilot/scheduler.test.sh',
    'engine/mac-autopilot/supervisor-arbiter.test.sh',
  ]],
  ['.zenoforge/prompts/supervisor-arbiter.md', [
    'engine/eval/runner.test.mjs',
    'engine/mac-autopilot/scheduler.test.sh',
    'engine/mac-autopilot/supervisor-arbiter.test.sh',
  ]],
  ['.zenoforge/state/ci-known-flakes.json', ['engine/ci-flake-classification.test.sh']],
  ['.zenoforge/state/hand-priority.json', ['engine/dispatch-load-guard.test.sh']],
  ['.zenoforge/state/risk-paths.json', ['engine/risk-class.test.mjs']],
  ['.zenoforge/state/deploy-culprit.json', ['engine/deploy-culprit.test.sh']],
  ['.zenoforge/state/feature-map.json', ['engine/verification-plan.test.mjs']],
  ['.zenoforge/state/focused-test-map.json', ['engine/focused-test-paths.test.mjs']],
  ['.zenoforge/state/user-surface-paths.json', ['engine/verification-map-audit.test.mjs']],
  ['.zenoforge/state/production-tenant-marker-exceptions.json', ['engine/night/production-tenant-marker-readonly.test.sh']],
  ['.zenoforge/mac-autopilot/worker-docs.json', ['engine/mac-autopilot/sched-pack-file.test.sh']],
  ['.zenoforge/fixtures/advisor-batch-broken-from-journal.ndjson', ['engine/run-advisor-batch.test.sh']],
  ['.zenoforge/state/rule-files.json', ['engine/rule-lane.test.sh', 'engine/landed-incident-guards.test.sh']],
  ['.zenoforge/state/rulings.json', [
    'engine/check-rulings.test.sh',
    'engine/pipeline-system-close-evidence.test.sh',
  ]],
  ['.zenoforge/state/scheduling-policy.json', ['engine/check-rulings.test.sh']],
  ['engine/execution-admission.py', ['engine/execution-admission.test.sh', 'engine/execution-admission-metrics.test.sh']],
  ['engine/efficiency-metrics-sink.sh', ['engine/delivery-metrics.test.sh', 'engine/execution-admission-metrics.test.sh']],
  ['engine/mac-autopilot/roi_ledger.py', ['engine/mac-autopilot/worker_cost.test.sh']],
  ['engine/mac-autopilot/roi_collect.py', ['engine/mac-autopilot/worker_cost.test.sh']],
  ['engine/mac-autopilot/roi_rollup.py', ['engine/mac-autopilot/worker_cost.test.sh']],
  ['engine/execution-admission.test.py', ['engine/execution-admission.test.sh']],
  ['engine/execution-admission-metrics.test.py', ['engine/execution-admission-metrics.test.sh']],
  ['engine/execution-shim/systemd-run', ['engine/execution-admission.test.sh']],
  ['engine/open-pr-snapshot.py', ['engine/tick-speed.test.sh']],
  ['engine/open-pr-snapshot.test.py', ['engine/tick-speed.test.sh']],
  // The test wrapper delegates to Python, which executes the installer in an isolated HOME.
  ['engine/install-traffic-monitor.sh', ['engine/network-traffic.test.sh']],
  ['engine/network-traffic.py', ['engine/network-traffic.test.sh']],
  ['engine/network-traffic-check.py', ['engine/network-traffic.test.sh']],
  ['engine/ci-runner-lanes.mjs', ['engine/ci-runner-lanes.test.mjs']],
  ['engine/ci-reserved-runners.mjs', ['engine/ci-priority-lane.test.mjs']],
  ['.github/workflows/pipeline-suites.yml', [
    'engine/ci-runner-lanes.test.mjs',
    'engine/pipeline-suites-scope.test.mjs',
    'scripts/deploy-regression-contract.test.mjs',
  ]],
  ['scripts/check-regression-contract-teeth.mjs', [
    'scripts/branch-delivery-preflight.test.mjs',
    'scripts/deploy-regression-contract.test.mjs',
  ]],
  ['scripts/ops/nexus-retention.py', ['engine/nexus-retention-reference-owners.test.sh']],
  ['scripts/ops/nexus-retention.test.py', ['engine/nexus-retention-reference-owners.test.sh']],
  // #2774 wrapped the Postsubmit runner call and turned this incident probe red on main unnoticed.
  // pipeline-suites-scope.test.mjs pins the workflow structure and FULL_SUITE_PATHS membership;
  // 845f5cb1b landed a ci.yml edit with that suite stale and main stayed red ~2h (#4359).
  ['.github/workflows/ci.yml', [
    'engine/pipeline-suites-scope.test.mjs',
    'scripts/deploy-regression-contract.test.mjs',
    'scripts/ensure-ci-runner-disk.test.mjs',
  ]],
  ['engine/ci/pr-required-aggregate.mjs', ['engine/ci/pr-required-aggregate.test.mjs']],
  ['.github/workflows/migration-sql-gate.yml', ['scripts/deploy-regression-contract.test.mjs']],
  ['engine/git-merge-state-json.sh', ['engine/state-json-merge.test.sh', 'engine/land-direct-main.test.sh']],
  ['engine/land-direct-main-bootstrap.sh', ['engine/land-direct-main.test.sh', 'engine/pipeline-system-deliver.test.mjs', 'engine/land-shared-append.test.sh']],
  ['engine/land-shared-append.sh', ['engine/land-shared-append.test.sh', 'engine/land-agent-home.test.sh']],
  ['engine/land-direct-main.sh', ['engine/land-direct-main.test.sh', 'engine/land-merge-result-check.test.sh', 'engine/syntax-only-landing.test.sh', 'engine/land-agent-home.test.sh', 'engine/pipeline-system-deliver.test.mjs']],
  ['engine/land-direct-main-policy.sh', ['engine/land-direct-main.test.sh', 'engine/syntax-only-landing.test.sh']],
  ['engine/rule-file-paths.sh', ['engine/land-direct-main.test.sh', 'engine/rule-lane.test.sh', 'engine/syntax-only-landing.test.sh']],
  ['engine/rule-lane.sh', ['engine/land-direct-main.test.sh', 'engine/rule-lane.test.sh']],
  ['engine/state/rule-files.json', ['engine/land-direct-main.test.sh', 'engine/rule-lane.test.sh', 'engine/landed-incident-guards.test.sh']],
  ['engine/state/rulings.json', ['engine/state/rulings.test.mjs']],
  ['engine/land-queue.sh', ['engine/land-queue.test.sh', 'engine/land-direct-main.test.sh', 'engine/land-queue-completed-rebase.test.sh']],
  ['engine/roadmap.sh', ['engine/roadmap-order.test.sh']], ['engine/mac-autopilot/gh_caller.py', ['engine/gh-measure/gh-measure.test.sh']], ['engine/mac-autopilot/intake_laneless_health.py', ['engine/mac-autopilot/node_health.test.sh']], ['engine/mac-autopilot/gh_key_cache.py', ['engine/gh-key-cache.test.sh', 'engine/mac-autopilot/gh-keyed-readers.test.sh']], ['engine/roadmap-body-check.sh', ['engine/roadmap-issue-create.test.sh']],
  ['engine/check-rulings.sh', [
    'engine/check-rulings.test.sh',
    'engine/night/night.test.sh',
    'scripts/branch-delivery-preflight.test.mjs',
  ]],
  // Remaining readers of the incident registry data.
  ['engine/state/incident-guards.json', [
    'engine/mac-autopilot/noop-repair-rounds.test.sh', 'engine/generate-lesson-enforcers.test.mjs',
    'engine/check-rulings.test.sh',
    'engine/land-direct-main.test.sh',
    'engine/lesson-fragments.test.sh',
    'engine/night/maintainer-health-mail.test.sh',
    'engine/night/incident-guard-audit.test.mjs',
    'engine/pipeline-system-deliver.test.mjs',
    'scripts/branch-delivery-preflight.test.mjs',
  ]],
  ['.zenoforge/state/incident-guards.json', [
    'engine/check-rulings.test.sh',
    'engine/landed-incident-guards.test.sh',
    'engine/lesson-fragments.test.sh',
    'engine/generate-lesson-enforcers.test.mjs',
    'engine/lesson-recurrence-ranking.test.mjs',
    'engine/night/maintainer-health-mail.test.sh',
    'engine/night/incident-guard-audit.test.mjs',
    'engine/mac-autopilot/node_health.test.sh',
  ]],
  ['engine/gh-auto-merge-guard.sh', ['engine/night/merge-lock.test.sh']],
  ['engine/install-gitnexus-wrapper.sh', ['engine/gitnexus-wrapper.test.sh']],
  ['engine/record-unit-result.sh', ['engine/issue-pipeline.test.sh']],
  ['engine/advisor-core.sh', [
    'engine/run-advisor.test.sh',
    'engine/run-advisor-batch.test.sh',
  ]],
  ['engine/night/dispatch.sh', ['engine/bin/agent-sandbox-dispatch.test.sh', 'engine/night/night.test.sh', 'engine/night/hand-handoff-chain.test.sh']],
  ['engine/night/hand-exit-handoff.sh', ['engine/night/hand-handoff-chain.test.sh', 'engine/night/night.test.sh']],
  ['engine/night/night-test-progress.mjs', [
    'engine/night/night-test-progress.test.mjs',
    'engine/night/night.test.sh',
    'scripts/branch-delivery-preflight.test.mjs',
  ]],
  ['engine/night/night.test.sh', ['engine/night/night-test-progress.test.mjs']],
  ['engine/night/hand-agent-watchdog.sh', [
    'engine/night/night.test.sh',
    'engine/night/pipeline-codex-pid.test.sh',
  ]],
  ['engine/night/daily-perf-report.sh', ['engine/night/daily-perf-report.test.sh']],
  ['engine/night/efficiency-regression.mjs', ['engine/night/efficiency-regression.test.mjs']],
  ['engine/night/maintainer-health-mail.sh', [
    'engine/night/maintainer-health-mail.test.sh',
    'engine/night/maintainer-health-mail-incident.test.sh',
    'engine/notify.test.sh',
    'engine/night/daily-perf-report.test.sh',
    'scripts/release/run-release.test.sh',
  ]],
  ['engine/night/maintainer-health-mail.test.sh', ['scripts/release/run-release.test.sh']],
  ['engine/night/maintainer-health-mail-incident.test.sh', ['scripts/release/run-release.test.sh']],
  ['engine/notify.sh', ['engine/notify.test.sh', 'scripts/release/run-release.test.sh', 'engine/issue-pipeline-maintenance-budget.test.sh']],
  ['engine/notify.test.sh', ['scripts/release/run-release.test.sh']],
  ['engine/run-release.sh', ['engine/tests/release-runner.test.sh']],
  ['engine/lib.d/fix-forward.sh', ['engine/tests/fix-forward-release-helper.test.sh']],
  ['scripts/release/run-release.sh', [
    'scripts/release/run-release.test.sh',
    'engine/night/maintainer-health-mail-incident.test.sh',
    'scripts/release/run-release-group-summary.test.sh',
    'scripts/release/run-release-shard-deadline.test.sh',
    'scripts/release/run-release-shard-profiles.test.sh',
    'scripts/release/run-release-suite-partition.test.mjs',
    'scripts/release/run-release-suite-postdeploy.test.sh',
    'scripts/release/run-release-suite-reconcile.test.sh',
    'scripts/release/run-release-suite-release-entry.test.sh',
    'scripts/release/run-release-suite-rollback.test.sh',
    'scripts/release/production-e2e-taxonomy.test.sh',
    'scripts/release/container-audit.test.sh',
  ]],
  ['scripts/release/run-release.test.sh', ['scripts/release/run-release-group-summary.test.sh']],
  ['engine/hotfix-loss-probe.sh', ['scripts/release/release-hotfix-snapshot.test.sh']],
  ['scripts/release/changed-images.mjs', ['scripts/release/changed-images.test.mjs', 'scripts/release/run-release.test.sh']],
  ['scripts/release/fruit-chain-unaccepted-drift.sh', ['scripts/release/release-hotfix-snapshot.test.sh', 'scripts/release/run-release.test.sh', 'scripts/release/run-release-shard-profiles.test.sh']],
  ['scripts/release/fruit-migrate.mjs', ['scripts/checks/check-fruit-migration-role.test.mjs', 'scripts/release/run-release.test.sh']],
  ['scripts/release/fruit-runtime-coverage.sh', ['scripts/release/run-release-shard-profiles.test.sh']],
  ['scripts/release/release-candidate.sh', ['scripts/release/release-candidate.test.sh', 'scripts/release/run-release.test.sh']],
  ['scripts/release/release-drift-capture.sh', ['scripts/release/release-drift-capture.test.sh']],
  ['scripts/release/release-fleet-actual.sh', ['scripts/release/release-fleet-actual.test.sh']],
  ['scripts/release/release-hotfix-snapshot.sh', ['scripts/release/release-hotfix-snapshot.test.sh']],
  ['scripts/release/release-reconcile.sh', ['scripts/release/release-candidate.test.sh', 'scripts/release/run-release.test.sh']],
  ['scripts/release/release-drift-carried.sh', ['scripts/release/release-drift-capture.test.sh']],
  ['scripts/release/post-deploy-migrations.mjs', ['scripts/release/post-deploy-migrations.test.mjs']],
  ['engine/systemd/pipeline-timers.list', [
    'engine/run-tick.test.sh',
    'engine/night/daily-perf-report.test.sh',
    'engine/night/night.test.sh',
    'engine/night/node-health-rules.test.sh',
    'engine/rescue-local-writes.test.sh',
  ]],
  ['.zenoforge/systemd/pipeline-timers.list', [
    'engine/run-tick.test.sh',
    'engine/night/daily-perf-report.test.sh',
    'engine/night/night.test.sh',
    'engine/night/node-health-rules.test.sh',
    'engine/rescue-local-writes.test.sh',
  ]],
  ['engine/rescue-local-writes.sh', ['engine/rescue-local-writes.test.sh']],
  ['engine/night/node-health.sh', [
    'engine/night/node-health-rules.test.sh',
    'engine/night/prod-errors-readonly.test.sh',
    'engine/night/prod-errors-assess.test.py',
  ]],
  ['scripts/ensure-ci-runner-disk.sh', ['scripts/ensure-ci-runner-disk.test.mjs']],
  ['engine/night/node-health-rules.sh', [
    'engine/night/node-health-rules.test.sh',
    'engine/night/prod-errors-readonly.test.sh',
    'engine/night/prod-errors-assess.test.py',
  ]],
  ['engine/night/prod-errors-readonly.sh', ['engine/night/prod-errors-readonly.test.sh', 'engine/night/node-health-rules.test.sh']],
  ['engine/night/health-maintenance.sh', ['engine/night/health-maintenance.test.sh']],
  ['engine/probe-codex-sandbox.sh', ['engine/lib.test.sh']],
  ['engine/deploy-culprit.sh', ['scripts/release/run-release.test.sh', 'engine/mac-autopilot/eval-regression-revert.test.sh']],
  ['engine/post-deploy-migrations.mjs', ['engine/post-deploy-migrations.test.mjs', 'scripts/release/run-release.test.sh']],
  ['engine/post-deploy-migrations.test.mjs', ['engine/post-deploy-migrations.test.mjs']],
  // git-fetch-bounded.test.sh greps these scripts for network git calls that escalate after 10s.
  ['engine/worktree-lifecycle.sh', ['engine/worktree-lifecycle.test.sh', 'engine/worktree-lifecycle-transport.test.sh', 'engine/git-fetch-bounded.test.sh', 'engine/execution-admission.test.sh']],
  ['engine/worktree-backlog-sweep.sh', ['engine/worktree-lifecycle.test.sh']],
  ['engine/supervise-pipeline.sh', ['engine/supervise-pipeline.test.sh', 'engine/git-fetch-bounded.test.sh']],
  ['engine/pipeline-timers.sh', ['engine/pipeline-timers.test.sh', 'engine/run-tick-timer-repair.test.sh']],
  ['engine/run-tick.sh', ['engine/run-tick.test.sh', 'engine/git-fetch-bounded.test.sh', 'engine/run-tick-timer-repair.test.sh']],
  ['engine/main-ci-red-replay.mjs', ['engine/main-ci-red-scope.test.sh']],
  ['engine/lib.sh', [
    'engine/ci-priority-lane.test.mjs',
    'engine/ci-flake-classification.test.sh',
    'engine/hold.test.sh',
    'engine/lib.test.sh',
    'engine/main-release-ready-cache.test.sh',
    'engine/pipeline-system-close-evidence.test.sh',
    'engine/main-ci-red-scope.test.sh',
    'engine/sweep-merges.test.sh',
    'engine/optimistic-merge.test.sh',
    'engine/main-red-bisect.test.sh',
    'engine/night/merge-lock.test.sh',
    'engine/guarded-hand-brief.test.sh',
    'engine/git-fetch-bounded.test.sh',
  ]],
  ['.zenoforge/prompts/guarded-recut-hand.md', [
    'engine/guarded-hand-brief.test.sh',
    'engine/run-recut.test.sh',
    'engine/hold.test.sh',
  ]],
  ['engine/supervisor-holds.sh', [
    'engine/hold.test.sh',
    'engine/issue-pipeline.test.sh',
    'engine/night/night.test.sh',
    'engine/run-recut.test.sh',
    'engine/guarded-hand-brief.test.sh',
  ]],
  ['engine/write-guard.sh', ['engine/test-write-guard.test.sh']],
  ['engine/lesson-guard-schema.mjs', ['engine/check-rulings.test.sh']],
  ['engine/lesson-fragments.sh', [
    'engine/check-rulings.test.sh',
    'engine/land-direct-main.test.sh',
    'engine/night/night.test.sh',
    'engine/pipeline-system-deliver.test.mjs',
    'scripts/branch-delivery-preflight.test.mjs',
  ]],
  ['engine/verification-plan.mjs', ['engine/verification-plan.test.mjs']],
  ['engine/verification-plan-runtime.sh', [
    'engine/verification-plan-runtime.test.sh',
  ]],
  ['engine/verification-map-audit.mjs', ['engine/verification-map-audit.test.mjs']],
  ['engine/throughput-metrics.mjs', ['engine/throughput-metrics.test.mjs']],
  ['scripts/e2e/yangfeng-regression/catalog.json', [
    'engine/verification-plan.test.mjs',
    'engine/verification-map-audit.test.mjs',
    'scripts/e2e/yangfeng-regression/verify-feature.test.mjs',
  ]],
  ['engine/prod-e2e.mjs', [
    'scripts/release/production-e2e-taxonomy.test.sh',
    'engine/prod-e2e-reporting.test.mjs',
  ]],
  ['engine/ticket-progress.sh', [
    'engine/ticket-progress.test.sh',
    'engine/night/night.test.sh',
  ]],
  ['scripts/branch-delivery-policy.mjs', ['scripts/branch-delivery-policy.test.mjs']],
  ['engine/ci-repair-receipt.mjs', ['engine/ci-repair-receipt.test.mjs', 'scripts/branch-delivery-preflight.test.mjs', 'engine/pre-push-guard.test.sh']],
  ['engine/pre-push-guard.sh', ['engine/pre-push-guard.test.sh']],
  ['scripts/branch-delivery-preflight.mjs', ['scripts/branch-delivery-preflight.test.mjs', 'engine/landing-fast-path.test.mjs']],
  ['engine/focused-test-paths.mjs', ['engine/focused-test-paths.test.mjs', 'engine/landing-fast-path.test.mjs']],
  ['engine/pack-dir.mjs', ['engine/risk-class.test.mjs', 'engine/verification-plan.test.mjs']],
  ['engine/incident-guards.mjs', ['engine/incident-guards.test.mjs', 'engine/generate-lesson-enforcers.test.mjs', 'engine/lesson-recurrence-ranking.test.mjs', 'engine/night/incident-guard-audit.test.mjs']],
].map(([key, tests]) => [packPath(key), tests.map(packPath)])), packPath);

// The target config's (or, during migration, the pack's) state/focused-test-map.json adds or replaces
// entries; its pack_root lets the same data follow a relocated pack. With neither, the generic map stands.
const packTestMap = zfConfigJson('state/focused-test-map.json') ?? {};
const packDataPrefix = packTestMap.pack_root ? `${packTestMap.pack_root}/` : '';
const packDataPath = (path) => packDataPrefix && path.startsWith(packDataPrefix) ? PACK_PREFIX + path.slice(packDataPrefix.length) : path;
for (const [path, tests] of Object.entries(packTestMap.related_tests ?? {})) RELATED_TESTS.set(packDataPath(path), tests.map(packDataPath));

export const CROSS_SCRIPT_TESTS = Object.freeze([
  // Repo-wide scan: a direct (unaudited) run cancellation anywhere under engine turned main red (2026-10-20).
  'engine/closed-pr-ci.test.mjs',
  'engine/jq-arg-safety.test.sh', 'engine/notify.test.sh',
  'engine/queue-order.test.sh',
  'engine/self-contained-imports.test.mjs',
  'engine/target-main-write.test.mjs',
].map(packPath));

function gitText(args, cwd) {
  try {
    return execFileSync('git', args, {
      cwd,
      encoding: 'utf8',
      maxBuffer: 8 * 1024 * 1024,
      stdio: ['ignore', 'pipe', 'ignore'],
    });
  } catch (error) {
    if ((args[0] === 'grep' && error.status === 1) || (args[0] === 'show' && error.status === 128)) {
      return '';
    }
    throw error;
  }
}

function hereDocAt(line, index) {
  if (line.startsWith('<<<', index)) return undefined;
  let cursor = index + 2;
  const stripTabs = line[cursor] === '-';
  if (stripTabs) cursor += 1;
  while (/\s/.test(line[cursor] ?? '')) cursor += 1;

  const quote = line[cursor] === "'" || line[cursor] === '"' ? line[cursor++] : '';
  let delimiter = '';
  while (cursor < line.length) {
    const char = line[cursor];
    if (quote ? char === quote : /[\s;&|()<>]/.test(char)) break;
    if (char === '\\' && cursor + 1 < line.length) cursor += 1;
    delimiter += line[cursor++];
  }
  return delimiter ? { delimiter, stripTabs, end: cursor + (quote && line[cursor] === quote ? 1 : 0) } : null;
}

export function shellFunctionRanges(source) {
  try {
    execFileSync('bash', ['-n'], { input: source, stdio: ['pipe', 'ignore', 'ignore'] });
  } catch {
    return null;
  }

  const ranges = [];
  const pendingHereDocs = [];
  let quote = '';
  let depth = 0;
  let currentFunction = null;

  for (const [index, rawLine] of source.split('\n').entries()) {
    const line = rawLine.replace(/\r$/, '');
    if (pendingHereDocs.length > 0) {
      const { delimiter, stripTabs } = pendingHereDocs[0];
      const content = stripTabs ? line.replace(/^\t+/, '') : line;
      if (content === delimiter) pendingHereDocs.shift();
      continue;
    }

    const declaration = depth === 0 && !quote
      ? /^\s*(?:function\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*\(\s*\))?|([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\))\s*\{/.exec(line)
      : null;
    const functionLike = depth === 0 && !quote
      && /^\s*function\s+[A-Za-z_][A-Za-z0-9_]*(?:\s*\(\s*\))?\b/.test(line);
    if (functionLike && !declaration) return null;
    if (declaration) currentFunction = { name: declaration[1] ?? declaration[2], start: index + 1 };

    let lineDelta = 0;
    for (let cursor = 0; cursor < line.length; cursor += 1) {
      const char = line[cursor];
      if (quote === "'") {
        if (char === "'") quote = '';
        continue;
      }
      if (quote === '"' || quote === '`') {
        if (char === '\\') cursor += 1;
        else if (char === quote) quote = '';
        continue;
      }
      if (char === '\\') {
        cursor += 1;
        continue;
      }
      if (char === "'" || char === '"' || char === '`') {
        quote = char;
        continue;
      }
      if (char === '#' && (cursor === 0 || /\s|[;&|()]/.test(line[cursor - 1]))) break;
      if (char === '<' && line[cursor + 1] === '<') {
        if (line.startsWith('<<<', cursor)) {
          cursor += 2;
          continue;
        }
        const arithmeticOpen = line.lastIndexOf('((', cursor);
        const arithmeticClose = line.lastIndexOf('))', cursor);
        if (arithmeticOpen > arithmeticClose) {
          cursor += 1;
          continue;
        }
        const hereDoc = hereDocAt(line, cursor);
        if (hereDoc === null) return null;
        if (hereDoc) {
          pendingHereDocs.push(hereDoc);
          cursor = hereDoc.end - 1;
          continue;
        }
      }
      if (char === '{') lineDelta += 1;
      if (char === '}') lineDelta -= 1;
    }

    depth += lineDelta;
    if (depth < 0) return null;
    if (currentFunction && depth === 0) {
      ranges.push({ ...currentFunction, end: index + 1 });
      currentFunction = null;
    }
  }

  if (quote || depth !== 0 || currentFunction || pendingHereDocs.length > 0) return null;
  return ranges;
}

function functionForRange(ranges, start, count) {
  let name;
  for (let line = start; line < start + count; line += 1) {
    const range = ranges.find((candidate) => candidate.start <= line && line <= candidate.end);
    if (!range || (name && name !== range.name)) return null;
    name = range.name;
  }
  return name ?? null;
}

function changedFunctions(diff, before, after) {
  const oldFunctions = shellFunctionRanges(before);
  const newFunctions = shellFunctionRanges(after);
  if (!oldFunctions || !newFunctions) return null;

  const names = new Set();
  let changedLineCount = 0;
  for (const match of diff.matchAll(/^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/gm)) {
    const oldStart = Number(match[1]);
    const oldCount = Number(match[2] ?? 1);
    const newStart = Number(match[3]);
    const newCount = Number(match[4] ?? 1);
    if (oldCount > 0) {
      const name = functionForRange(oldFunctions, oldStart, oldCount);
      if (!name) return null;
      names.add(name);
      changedLineCount += oldCount;
    }
    if (newCount > 0) {
      const name = functionForRange(newFunctions, newStart, newCount);
      if (!name) return null;
      names.add(name);
      changedLineCount += newCount;
    }
  }
  return changedLineCount > 0 && names.size > 0 ? [...names] : null;
}

function hasFunctionCall(source, name) {
  const call = new RegExp(`(^|[^A-Za-z0-9_])${name}(?=$|[\\s;&|()])`);
  const declaration = new RegExp(`^\\s*(?:function\\s+)?${name}\\s*\\(\\s*\\)\\s*\\{`);
  return source.split('\n').some((line) => {
    const code = line.replace(/(^|\s)#.*$/, '$1');
    return code.trim() && !declaration.test(code) && call.test(code);
  });
}

function shellFunctionCallers(source, functions) {
  const ranges = shellFunctionRanges(source);
  if (!ranges) return null;

  const lines = source.split('\n');
  const callersByFunction = new Map(functions.map((name) => [name, new Set([name])]));
  let changed = true;
  while (changed) {
    changed = false;
    for (const range of ranges) {
      const body = lines.slice(range.start - 1, range.end).join('\n');
      for (const callers of callersByFunction.values()) {
        if (![...callers].some((name) => hasFunctionCall(body, name)) || callers.has(range.name)) continue;
        callers.add(range.name);
        changed = true;
      }
    }
  }
  return callersByFunction;
}

function sourcesHelper(source, helperPath) {
  const basename = helperPath.split('/').at(-1).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const sourceLine = new RegExp(`^\\s*(?:source|\\.)\\s+.*\\b${basename}\\b`);
  return source.split('\n').some((line) => sourceLine.test(line.replace(/(^|\s)#.*$/, '$1')));
}

const REFERENCE_SOURCE_PATTERN = /(?:\.(?:sh|[cm]?js|ts|py|json|ya?ml)|(?:^|\/)[^/.]+)$/;

function configuredSuiteRoots(repoRoot) {
  const roots = zfConfigJson('ci.json', repoRoot)?.pipeline_suite_roots;
  return Array.isArray(roots) ? roots.filter((root) => typeof root === 'string' && root.length > 0).map((root) => root.replace(/\/+$/, '')) : [];
}
function isSelectableTestPath(path, suiteRoots = []) {
  return !path.startsWith('packages/') && !path.startsWith('apps/') && (/\.test\.(?:sh|mjs)$/.test(path)
    || (/(^|\/)test-[^/]+\.sh$/.test(path) && path.split('/').at(-1) !== 'test-env.sh' && suiteRoots.some((root) => root === '.' || path.startsWith(`${root}/`))));
}

// Generic mappings keep the suite's default path. If a target moved that suite,
// resolve its basename only inside the suite roots declared by that target.
export function resolveTrackedSuitePaths(candidates, trackedPaths, repoRoot = process.cwd()) {
  const tracked = trackedPaths instanceof Set ? trackedPaths : new Set(trackedPaths);
  const resolved = new Set(candidates.filter((candidate) => tracked.has(candidate)));
  const configuredRoots = configuredSuiteRoots(repoRoot);
  for (const candidate of candidates) {
    if (tracked.has(candidate)) continue;
    const basename = candidate.split('/').at(-1);
    for (const path of tracked) {
      if (!isSelectableTestPath(path, configuredRoots) || path.split('/').at(-1) !== basename) continue;
      if (configuredRoots.some((root) => root === '.' || path.startsWith(`${root}/`))) resolved.add(path);
    }
  }
  return [...resolved].sort();
}

// A script that pins another file carries its own same-named suite into the
// selection when the pinned file changes (#4599: lesson-lints.mjs anchors
// lib.sh and supervisor-holds.sh, so lesson-lints.test.mjs must run too).
function sameNameOwnerTests(scriptPath, tracked) {
  const stem = scriptPath.replace(/\.[^/]+$/, '');
  return ['.test.sh', '.test.mjs']
    .map((suffix) => `${stem}${suffix}`)
    .filter((candidate) => tracked.has(candidate));
}

function readTracked(path, cwd) {
  try {
    return readFileSync(join(cwd, path), 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return undefined;
    throw error;
  }
}

function referencingPaths(filename, tracked, { suiteRef, cwd, suiteRoots }) {
  if (suiteRef) {
    return gitText(['grep', '-l', '-I', '-F', filename, suiteRef, '--'], cwd)
      .split('\n')
      .filter(Boolean)
      .map((path) => path.startsWith(`${suiteRef}:`) ? path.slice(suiteRef.length + 1) : path);
  }
  // Without refs, select against the working tree (staged files count) by
  // reading the tracked tests and the tracked scripts that own one.
  return [...tracked].filter((path) => (
    (isSelectableTestPath(path, suiteRoots) || sameNameOwnerTests(path, tracked).length > 0)
    && (readTracked(path, cwd) ?? '').includes(filename)
  ));
}

function filenameReferencedTests(changedPaths, tracked, refs) {
  const { headRef, mappingRef, cwd } = refs;
  const hints = fixtureHints(changedPaths, refs);
  const suiteRef = mappingRef ?? headRef, suiteRoots = configuredSuiteRoots(cwd);
  const testsByScript = new Map();

  for (const changedPath of changedPaths) {
    if (
      !REFERENCE_SOURCE_PATTERN.test(changedPath)
      || isSelectableTestPath(changedPath, suiteRoots)
    ) continue;

    const filename = changedPath.split('/').at(-1);
    const references = referencingPaths(filename, tracked, { suiteRef, cwd, suiteRoots });
    const tests = new Set(references.filter((path) => isSelectableTestPath(path, suiteRoots)));
    const fixtures = new Set([...tests].filter(suite => hints.has(suite) && Object.hasOwn(hints.get(suite), changedPath)));
    for (const suite of fixtures) tests.delete(suite);
    for (const reference of references) {
      if (isSelectableTestPath(reference, suiteRoots)) continue;
      for (const owner of [...sameNameOwnerTests(reference, tracked), ...(RELATED_TESTS.get(reference) ?? [])]) {
        if (fixtures.has(owner) && Object.hasOwn(hints.get(owner)[changedPath], reference)) continue;
        tests.add(owner);
      }
    }

    testsByScript.set(changedPath, resolveTrackedSuitePaths([...tests], tracked, cwd));
  }

  return testsByScript;
}

// ponytail: dynamic shell dispatch has no static caller edge; it falls back to filename selection.
function helperCallerTests(changedPaths, tracked, { baseRef, headRef, mappingRef, cwd }) {
  const tests = new Set();
  const mappedPaths = new Set();
  if (!baseRef || !headRef) return { tests, mappedPaths };
  const suiteRef = mappingRef ?? headRef;

  for (const helperPath of changedPaths) {
    if (!helperPath.startsWith(PACK_PREFIX) || !helperPath.endsWith('.sh') || helperPath.endsWith('.test.sh')) {
      continue;
    }
    const diff = gitText(['diff', '--unified=0', `${baseRef}..${headRef}`, '--', helperPath], cwd);
    const before = gitText(['show', `${baseRef}:${helperPath}`], cwd);
    const after = gitText(['show', `${headRef}:${helperPath}`], cwd);
    const functions = changedFunctions(diff, before, after);
    if (!functions) continue;

    const callersByChangedFunction = shellFunctionCallers(after, functions);
    if (!callersByChangedFunction) continue;
    const searchableFunctions = [...new Set([...callersByChangedFunction.values()].flatMap((names) => [...names]))];
    const pattern = `(^|[^[:alnum:]_])(${searchableFunctions.join('|')})([^[:alnum:]_]|$)`;
    const candidates = gitText(['grep', '-l', '-I', '-E', pattern, suiteRef, '--', PACK_REL], cwd)
      .split('\n')
      .filter(Boolean)
      .map((path) => path.startsWith(`${suiteRef}:`) ? path.slice(suiteRef.length + 1) : path);
    const coveredFunctions = new Set();
    for (const ownerPath of candidates) {
      if (ownerPath === helperPath || !tracked.has(ownerPath)) continue;
      const isTest = /\.test\.(?:sh|mjs)$/.test(ownerPath);
      if (!isTest && (!ownerPath.endsWith('.sh') || ownerPath.endsWith('.test.sh'))) continue;
      const source = gitText(['show', `${suiteRef}:${ownerPath}`], cwd);
      if (!sourcesHelper(source, helperPath)) continue;

      for (const name of functions) {
        if (![...callersByChangedFunction.get(name)].some((caller) => hasFunctionCall(source, caller))) continue;
        if (isTest) {
          tests.add(ownerPath);
          coveredFunctions.add(name);
          continue;
        }

        const candidatesForOwner = RELATED_TESTS.get(ownerPath)
          ?? [ownerPath.replace(/\.sh$/, '.test.sh')];
        const matched = resolveTrackedSuitePaths(candidatesForOwner, tracked, cwd);
        if (matched.length === 0) throw new Error(`No focused test exists for changed helper caller ${ownerPath}.`);
        for (const candidate of matched) tests.add(candidate);
        coveredFunctions.add(name);
      }
    }

    if (functions.every((name) => coveredFunctions.has(name))) mappedPaths.add(helperPath);
  }
  return { tests, mappedPaths };
}

const trackedTestSources = (tracked, cwd) => [...tracked].filter((path) => /\.test\.(?:sh|mjs)$/.test(path))
  .map((path) => [path, readTracked(path, cwd)]).filter(([, source]) => source !== undefined);

function changedGhEndpointTests(changedPaths, tracked, { baseRef, headRef, cwd = process.cwd() }) {
  const shellPaths = changedPaths.filter((path) => path.endsWith('.sh') && !path.endsWith('.test.sh'));
  if (!baseRef || !headRef || shellPaths.length === 0) return [];
  const diff = gitText(['diff', '--unified=0', `${baseRef}..${headRef}`, '--', ...shellPaths], cwd);
  const isVariable = (segment) => /[$@{}]/.test(segment);
  const patterns = new Set();
  for (const line of diff.matchAll(/^[+-](?![+-]).*/gm)) {
    for (const [endpoint] of line[0].matchAll(/repos\/[^\s"'?]+/g)) {
      const segments = endpoint.split('/').slice(3).filter(Boolean);
      if (segments.filter((segment) => !isVariable(segment)).length < 2) continue;
      patterns.add(segments.map((segment) => isVariable(segment) ? '[^/\\s]+' : segment.replace(/[.*+?^()|[\]\\]/g, '\\$&')).join('/'));
    }
  }
  if (patterns.size === 0) return [];
  const sources = trackedTestSources(tracked, cwd);
  const tests = new Set();
  for (const pattern of patterns) {
    const matches = sources.filter(([, source]) => new RegExp(pattern).test(source)).map(([path]) => path);
    if (matches.length > 15) console.error(`focused-test-paths: gh endpoint ${pattern} selects ${matches.length} test files`);
    matches.forEach((path) => tests.add(path));
  }
  return tests;
}

function changedShellLogKeyTests(changedPaths, tracked, { baseRef, headRef, cwd = process.cwd() }) {
  const shellPaths = changedPaths.filter((path) => path.endsWith('.sh'));
  if (!baseRef || !headRef || shellPaths.length === 0) return [];
  const diff = gitText(['diff', '--unified=0', `${baseRef}..${headRef}`, '--', ...shellPaths], cwd);
  const keys = new Set();
  for (const line of diff.matchAll(/^[+-](?![+-]).*/gm))
    for (const quoted of line[0].matchAll(/"((?:\\.|[^"\\])*)"|'((?:\\.|[^'\\])*)'/g))
      for (const [, key] of (quoted[1] ?? quoted[2]).matchAll(/(?:^|[^A-Za-z0-9_{$])([a-z][a-z0-9_]{3,})=/g)) keys.add(key);
  if (keys.size === 0) return [];
  const sources = trackedTestSources(tracked, cwd);
  const tests = new Set();
  for (const key of keys) {
    const matches = sources.filter(([, source]) => source.includes(`${key}=`)).map(([path]) => path);
    if (matches.length > 15) { console.error(`focused-test-paths: skipped log key ${key} (${matches.length} test files)`); continue; }
    matches.forEach((path) => tests.add(path));
  }
  return tests;
}

// node --test cannot run vitest files; their package's own gate (Touched packages PR gate) runs them.
function isPackageVitestFile(path, cwd) {
  if (!path.startsWith('packages/')) return false;
  try {
    return /from ['"]vitest['"]/.test(readFileSync(join(cwd, path), 'utf8'));
  } catch {
    return false;
  }
}

function fixtureHints(changedPaths, { baseRef, headRef, mappingRef, cwd }) {
  const hints = new Map();
  const rules = packTestMap.fixture_references;
  const sha = /^[0-9a-f]{40}$/;
  if (!rules || !sha.test(baseRef) || !sha.test(headRef) || mappingRef !== 'HEAD') return hints;
  const path = /^(?:[\w.-]+\/)+[\w.-]+$/;
  const valid = value => path.test(value) && !value.split('/').some(p => p === '.' || p === '..');
  const record = value => value && typeof value === 'object' && !Array.isArray(value);
  const config = '.zenoforge/state/focused-test-map.json';
  try {
    const pairs = Object.entries(rules).filter(([suite, rule]) =>
      valid(suite) && isSelectableTestPath(suite) && record(rule?.sources)
      && Object.keys(rule.sources).some(source => changedPaths.includes(source)));
    if (!pairs.length || gitText(['rev-parse', 'HEAD'], cwd).trim() !== headRef) return hints;
    gitText(['merge-base', '--is-ancestor', baseRef, headRef], cwd);
    gitText(['diff', '--quiet', '--no-ext-diff', baseRef, headRef, '--', '.zenoforge'], cwd);
    if (!gitText(['ls-tree', baseRef, '--', config], cwd).startsWith('100644 blob ')) return hints;
    const trusted = JSON.parse(gitText(['show', `${baseRef}:${config}`], cwd));
    if (JSON.stringify(trusted) !== JSON.stringify(packTestMap)) return hints;
    for (const [suite, rule] of pairs) {
      const directory = suite.slice(0, suite.lastIndexOf('/') + 1);
      const sources = Object.keys(rule.sources);
      if (!sources.every(valid) || !Object.values(rule.sources).every(record)) continue;
      const pins = [[suite, rule.blob], ...Object.values(rule.sources).flatMap(owners => Object.entries(owners))];
      if (!pins.every(([file, blob]) => valid(file) && file.startsWith(directory) && sha.test(blob))) continue;
      gitText(['diff', '--quiet', '--no-ext-diff', baseRef, headRef, '--', directory], cwd);
      const files = [...new Set([...sources, ...pins.map(([file]) => file)])];
      const read = ref => new Map(gitText(['ls-tree', '-z', ref, '--', ...files], cwd)
        .split('\0').flatMap(line => {
          const match = /^(100644|100755) blob ([0-9a-f]{40})\t(.+)$/.exec(line);
          return match ? [[match[3], { mode: match[1], blob: match[2] }]] : [];
        }));
      const before = read(baseRef), after = read(headRef);
      if (!files.every(file => before.has(file) && before.get(file).mode === after.get(file)?.mode)) continue;
      if (!pins.every(([file, blob]) => before.get(file).blob === blob && after.get(file).blob === blob)) continue;
      hints.set(suite, rule.sources);
    }
    return hints;
  } catch {
    return new Map();
  }
}

export function focusedTestPaths(changedPaths, trackedPaths, refs = {}) {
  const tracked = trackedPaths instanceof Set ? trackedPaths : new Set(trackedPaths);
  const tests = new Set();
  for (const testPath of changedShellLogKeyTests(changedPaths, tracked, refs)) tests.add(testPath);
  for (const testPath of changedGhEndpointTests(changedPaths, tracked, refs)) tests.add(testPath);
  const helperTests = helperCallerTests(changedPaths, tracked, {
    cwd: process.cwd(),
    ...refs,
  });
  const filenameTests = filenameReferencedTests(
    changedPaths,
    tracked,
    { cwd: process.cwd(), ...refs },
  );

  // A pipeline script the change deletes has nothing left to cover.
  let deletedPaths = new Set();
  try {
    const range = refs.baseRef && refs.headRef ? `${refs.baseRef}..${refs.headRef}` : refs.baseRef ?? 'HEAD';
    deletedPaths = new Set(gitText(['diff', '--name-only', '--diff-filter=D', '--no-renames', range], refs.cwd ?? process.cwd()).split(/\r?\n/).filter(Boolean));
  } catch { /* Unresolvable refs: every changed script still needs coverage. */ }

  for (const path of changedPaths) {
    for (const [pattern, suites] of AUDIT_PATTERNS) if (pattern.test(path)) for (const candidate of resolveTrackedSuitePaths(suites, tracked, refs.cwd ?? process.cwd())) tests.add(candidate);
    if (path.startsWith(`${PACK_PREFIX}vendor/`)) { if (/\.(?:bash|sh|mjs|py|js|ts|cjs)$/.test(path)) for (const candidate of resolveTrackedSuitePaths([packPath('engine/suppression-ratchet.test.sh')], tracked, refs.cwd ?? process.cwd())) tests.add(candidate); if (/\.(?:bash|sh|mjs|cjs|js|ts|tsx|jsx|py)$/.test(path) || (existsSync(join(refs.cwd ?? process.cwd(), path)) && statSync(join(refs.cwd ?? process.cwd(), path)).isFile() && (statSync(join(refs.cwd ?? process.cwd(), path)).mode & 0o111) !== 0 && readFileSync(join(refs.cwd ?? process.cwd(), path), 'utf8').startsWith('#!'))) for (const candidate of resolveTrackedSuitePaths([packPath('engine/target-main-write.test.mjs')], tracked, refs.cwd ?? process.cwd())) tests.add(candidate); continue; }
    // Growth of any engine/tools source file (or an edit to the baseline) must fail before merge, not on main CI.
    if (path === 'tools/size-baseline.txt' || path === 'tools/shortcut-baseline.txt' || path === 'tools/comment-baseline.txt' || path === 'tools/suppression-baseline.txt' || path === 'tools/suppression-exceptions.json' || (/^(?:engine|tools|cli)\/.*\.(?:bash|sh|mjs|py|js|ts|cjs)$/.test(path) && !/\.test\.|(?:^|\/)test-[^/]*\.sh$|\/vendor\/|\/fixtures?\//.test(path))) for (const candidate of resolveTrackedSuitePaths(path === 'tools/suppression-baseline.txt' || path === 'tools/suppression-exceptions.json' ? [packPath('engine/suppression-ratchet.test.sh')] : path.startsWith('cli/') ? [packPath('engine/comment-ratchet.test.sh'), packPath('engine/suppression-ratchet.test.sh')] : [packPath('engine/size-ratchet.test.sh'), packPath('engine/shortcut-ratchet.test.sh'), packPath('engine/comment-ratchet.test.sh'), packPath('engine/suppression-ratchet.test.sh')], tracked, refs.cwd ?? process.cwd())) tests.add(candidate);
    if (path === 'engine/source-extract-baseline.txt' || /^engine\/.*\.test\.sh$/.test(path)) for (const candidate of resolveTrackedSuitePaths([packPath('engine/source-extract-ratchet.test.sh')], tracked, refs.cwd ?? process.cwd())) tests.add(candidate); // 11-18: #1244 grew scheduler-gates.test.sh past its source-extract baseline and turned main red; the ratchet was never selected.
    if (/^engine\/(?:lib\.sh$|lib\.d\/[^/]*\.sh$|mac-autopilot\/scheduler\.d\/[^/]*\.sh$)|^engine\/agent-lib-call-baseline\.txt$/.test(path)) for (const candidate of resolveTrackedSuitePaths([packPath('engine/agent-lib-call-ratchet.test.sh')], tracked, refs.cwd ?? process.cwd())) tests.add(candidate); // 11-18 row 563: a bare scheduler.d call to a lib-only function passed its focused test.
    if ((path.startsWith(PACK_PREFIX) || path.startsWith('tools/')) && (/\.(?:bash|sh|mjs|cjs|js|ts|tsx|jsx|py|md|json)$/.test(path) || !path.slice(path.lastIndexOf('/') + 1).includes('.') || (existsSync(join(refs.cwd ?? process.cwd(), path)) && (statSync(join(refs.cwd ?? process.cwd(), path)).mode & 0o111) !== 0 && readFileSync(join(refs.cwd ?? process.cwd(), path), 'utf8').startsWith('#!'))) && !/\/fixtures?\//.test(path)) for (const candidate of resolveTrackedSuitePaths(CROSS_SCRIPT_TESTS, tracked, refs.cwd ?? process.cwd())) tests.add(candidate);

    if (/\.test\.(?:sh|mjs)$/.test(path)) {
      if (tracked.has(path) && !isPackageVitestFile(path, refs.cwd ?? process.cwd())) tests.add(path);
      for (const candidate of resolveTrackedSuitePaths(RELATED_TESTS.get(path) ?? [], tracked, refs.cwd ?? process.cwd())) tests.add(candidate);
      continue;
    }

    // Release fixtures load mail indirectly, beyond the shell function caller scan. 11-17: so do the ci-admission.sh and harvest-station.sh suites (wrappers).
    // A guard fragment is the registry's data: it maps to the same tests as the registry file.
    let candidates = RELATED_TESTS.get(path.replace(/\/incident-guards\.d\/[^/]+\.json$/, '/incident-guards.json').replace(/^docs\/adr\/[^/]+\.md$/, 'docs/adr/index.md').replace(/^docs\/agents\/practices\.d\/[^/]+\.md$/, 'docs/agents/practices.md').replace(/^tools\/size-baseline\.d\/.+\.txt$/, 'tools/size-baseline.txt'));
    if (!candidates && path.startsWith('lessons/')) candidates = [packPath('engine/land-direct-main.test.sh')];
    if (!candidates && path.startsWith(PACK_PREFIX) && /\.(?:sh|[cm]?js|ts|py)$/.test(path)) {
      candidates = [path.replace(/\.(?:sh|[cm]?js|ts|py)$/, path.endsWith('.sh') || path.endsWith('.py') ? '.test.sh' : '.test.mjs')];
    } else if (path.startsWith(`${PACK_PREFIX}prompts/`)) {
      const prompt = path.slice(`${PACK_PREFIX}prompts/`.length);
      const promptOwner = new Map([
        ['triage.md', 'run-triage'], ['byte-budgets.tsv', 'run-triage-batch'],
        ['advisor.md', 'run-advisor'],
        ['advisor-batch.md', 'run-advisor-batch'],
        ['advisor.schema.json', ['run-advisor', 'run-advisor-batch']],
        ['recut.md', 'run-recut'],
        ['recut.schema.json', 'run-recut'],
        ['retro.md', 'retro/retro'],
        ['retro.schema.json', 'retro/retro'],
      ]).get(prompt);
      // Every .md prompt also runs run-triage-batch.test.sh: it holds the prompt byte budgets (#1281 went past one; main red).
      // A RELATED_TESTS fragment row for the same prompt adds to these owners; it never replaces them.
      const owned = [...(Array.isArray(promptOwner) ? promptOwner : promptOwner ? [promptOwner] : []), ...(prompt.endsWith('.md') ? ['run-triage-batch'] : [])]
        .map((owner) => `${PACK_PREFIX}${owner}.test.sh`);
      candidates = [...(candidates ?? []), ...owned];
      if (!candidates.length) candidates = undefined;
    }
    if (!candidates && path === 'scripts/code-intelligence-preflight.mjs') candidates = ['scripts/code-intelligence-preflight.test.mjs'];

    if (!candidates) continue;
    const matched = resolveTrackedSuitePaths(candidates, tracked, refs.cwd ?? process.cwd());
    if (path.startsWith(PACK_PREFIX) && /\.(?:sh|[cm]?js|ts|py)$/.test(path)
      && !deletedPaths.has(path) && matched.length === 0
      && (filenameTests.get(path)?.length ?? 0) === 0 && !helperTests.mappedPaths.has(path)
      && !RELATED_TESTS.get(path)?.some((candidate) => tracked.has(candidate))) throw new Error(`No focused test exists for changed pipeline script ${path}.`);
    for (const candidate of matched) tests.add(candidate);
  }

  for (const testPath of helperTests.tests) tests.add(testPath);

  for (const [sourcePath, scriptTests] of refs.direct ? [] : filenameTests) {
    for (const testPath of scriptTests) {
      // Shell caller coverage cannot see Node harnesses dynamically loading the helper.
      if (!helperTests.mappedPaths.has(sourcePath) || testPath.endsWith('.test.mjs')) tests.add(testPath);
    }
  }

  if (changedPaths.some((path) => path.startsWith('.dagger/'))) {
    for (const candidate of resolveTrackedSuitePaths(CI_TREE_TESTS, tracked, refs.cwd ?? process.cwd())) tests.add(candidate);
  }

  if (tracked.has(packPath('engine/ci-infrastructure-focused.test.sh')) && changedPaths.some((path) => (
    path.startsWith('scripts/ci/') || path.startsWith('.github/workflows/')
    || path === 'scripts/check-production-image-contract.mjs' || path === 'scripts/production-image-contract.json'
  ))) tests.add(packPath('engine/ci-infrastructure-focused.test.sh'));

  // 11-17: scheduler.test.sh alone runs partition 0 only (SCHED_TEST_PART), so #1226's PR CI missed a red part-1.
  if (tests.has(packPath('engine/mac-autopilot/scheduler.test.sh'))) for (let p = 1; p <= 7; p++) { const c = packPath(`engine/mac-autopilot/scheduler-part-${p}.test.sh`); if (tracked.has(c)) tests.add(c); }
  if (tests.has(packPath('engine/mac-autopilot/scheduler-gates.test.sh'))) for (let p = 1; p <= 43; p++) { const c = packPath(`engine/mac-autopilot/scheduler-gates-part-${p}.test.sh`); if (tracked.has(c)) tests.add(c); }
  return [...tests].sort();
}

export function routesToDaggerSuite(changedPaths, trackedPaths, refs = {}) {
  const repoRoot = refs.cwd ?? process.cwd();
  const daggerSuites = new Set(resolveTrackedSuitePaths(CI_TREE_TESTS, trackedPaths, repoRoot));
  return focusedTestPaths(changedPaths, trackedPaths, refs).some((path) => daggerSuites.has(path));
}

// A suite that failed last time runs first; then fastest first. Unknown suites take the median slot.
export function orderFocusedTestPaths(testPaths, records = {}) {
  const durationOf = (path) => {
    const value = records[path]?.duration_ms;
    return Number.isFinite(value) ? value : undefined;
  };
  const known = testPaths.map(durationOf).filter((value) => value !== undefined).sort((a, b) => a - b);
  const middle = Math.floor(known.length / 2);
  const median = known.length === 0 ? 0 : known.length % 2 ? known[middle] : (known[middle - 1] + known[middle]) / 2;
  const key = (path) => [['fail', 'timeout'].includes(records[path]?.status) ? 0 : 1, durationOf(path) ?? median];
  return [...testPaths].sort((a, b) => {
    const [failedA, durationA] = key(a);
    const [failedB, durationB] = key(b);
    return failedA - failedB || durationA - durationB || (a < b ? -1 : a > b ? 1 : 0);
  });
}

export function intersectingFocusedTestPaths(branchChangedPaths, mainChangedPaths, trackedPaths, refs = {}) {
  const branchTests = new Set(focusedTestPaths(branchChangedPaths, trackedPaths, refs.branch));
  return focusedTestPaths(mainChangedPaths, trackedPaths, refs.main)
    .filter((testPath) => branchTests.has(testPath))
    .sort();
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  const [mode, oldBase, newMain] = process.argv.slice(2);
  if (mode === '--routes-to-dagger-suite') {
    if (process.argv.length !== 3) {
      console.error(`Usage: node ${process.argv[1]} --routes-to-dagger-suite < FOOTPRINT_JSON`);
      process.exit(2);
    }
    const footprint = JSON.parse(readFileSync(0, 'utf8'));
    const repoRoot = process.env.ZF_REPO_DIR || process.cwd();
    const tracked = new Set(execFileSync('git', ['ls-files'], { encoding: 'utf8', cwd: repoRoot }).trim().split('\n').filter(Boolean));
    await new Promise((resolve) => process.stdout.write(`${routesToDaggerSuite(footprint, tracked, { cwd: repoRoot })}\n`, resolve));
    process.exit(0);
  }
  if (!['--intersection', '--range'].includes(mode) || !oldBase || !newMain || process.argv.length !== 5) {
    console.error(`Usage: node ${process.argv[1]} --intersection OLD_MAIN NEW_MAIN | --range FROM TO`);
    process.exit(2);
  }

  const changedPaths = (range) => execFileSync('git', ['diff', '--name-only', '--no-renames', range], {
    encoding: 'utf8',
  }).trim().split('\n').filter(Boolean);
  if (mode === '--range') {
    // Apply today's suite map and tracked tests to historical ranges.
    const mappingRef = 'HEAD';
    const tracked = new Set(execFileSync('git', ['ls-tree', '-r', '--name-only', mappingRef], { encoding: 'utf8' })
      .trim().split('\n').filter(Boolean));
    const selected = focusedTestPaths(changedPaths(`${oldBase}..${newMain}`), tracked, {
      baseRef: oldBase, headRef: newMain, mappingRef, cwd: process.cwd(), direct: process.env.ZF_FOCUS_DIRECT === '1',
    });
    // Wait for the write: process.exit() drops a piped stdout past 64 KiB (10-29 census incident).
    if (selected.length > 0) await new Promise((resolve) => process.stdout.write(`${selected.join('\n')}\n`, resolve));
    process.exit(0);
  }
  const trackedPaths = new Set([
    ...execFileSync('git', ['ls-files'], { encoding: 'utf8' }).trim().split('\n').filter(Boolean),
    ...execFileSync('git', ['ls-tree', '-r', '--name-only', oldBase], { encoding: 'utf8' }).trim().split('\n').filter(Boolean),
  ]);
  const selected = intersectingFocusedTestPaths(
    changedPaths(`${newMain}..HEAD`),
    changedPaths(`${oldBase}..${newMain}`),
    trackedPaths,
    {
      branch: { baseRef: newMain, headRef: 'HEAD', cwd: process.cwd() },
      main: { baseRef: oldBase, headRef: newMain, cwd: process.cwd() },
    },
  );
  if (selected.length > 0) process.stdout.write(`${selected.join('\n')}\n`);
}
