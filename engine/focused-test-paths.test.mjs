import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

// The map loads <repo>/.zenoforge/state/focused-test-map.json when the module loads, and that data replaces Engine
// entries such as engine/land-direct-main.sh. These tests assert the Engine's own map, so an engine placed inside a
// product checkout must not read the checkout's config: point the config root at an empty directory first.
// An inherited ZF_PACK_DIR would feed the same map in through the pack seam, so clear it too.
process.env.ZF_PACK_DIR = '';
process.env.ZF_CONFIG_ROOT = mkdtempSync(join(tmpdir(), 'focused-empty-config-'));
process.on('exit', () => rmSync(process.env.ZF_CONFIG_ROOT, { recursive: true, force: true }));
const {
  focusedTestPaths,
  intersectingFocusedTestPaths,
  orderFocusedTestPaths,
  routesToDaggerSuite,
  RELATED_TESTS,
  AUDIT_TESTS,
} = await import('./focused-test-paths.mjs');
const { readPackJson } = await import('./pack-dir.mjs');

test('engine shell changes select the stage-label audit, but outside markdown does not', () => {
  const audit = 'engine/stage-label-writers.test.sh';
  const otherAudits = ['engine/codex-plugins-off-lint.test.sh', 'engine/agent-lib-call-ratchet.test.sh', 'engine/issue-loop-merge-boundary.test.sh'];
  const tracked = new Set([audit, ...otherAudits, 'engine/issue-pipeline.test.sh']);
  for (const path of ['engine/lib.d/release-walk.sh', 'engine/issue-pipeline.sh']) {
    const selected = focusedTestPaths([path], tracked);
    assert.ok(selected.includes(audit), path);
    assert.ok(selected.includes(otherAudits[0]), path);
  }
  for (const suite of otherAudits) assert.ok(focusedTestPaths(['engine/lib.d/release-walk.sh'], tracked).includes(suite), suite);
  assert.ok(!focusedTestPaths(['docs/notes.md'], tracked).includes(audit));
});

test('target-main writer audit follows engine and tools source and prompt changes', () => {
  const audit = 'engine/target-main-write.test.mjs';
  const tracked = new Set([audit, 'engine/lib.test.sh']);
  for (const path of [
    'engine/factory/common.md',
    'engine/prompts/implement.md',
    'engine/state/example.json',
    'engine/lib.sh',
    'engine/execution-shim/systemd-run',
    'tools/automation.sh',
    'tools/config.json',
    'tools/helper-script',
  ]) assert.ok(focusedTestPaths([path], tracked).includes(audit), path);
  assert.throws(() => focusedTestPaths(['engine/unmapped-target-writer.sh'], new Set([audit])), /No focused test exists/);
});

test('target-main writer audit follows executable sources with unknown suffixes', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-target-main-executable-'));
  const audit = 'engine/target-main-write.test.mjs';
  const tracked = new Set([audit]);
  try {
    for (const path of ['engine/helper.v2', 'tools/release.v1']) {
      mkdirSync(dirname(join(root, path)), { recursive: true });
      writeFileSync(join(root, path), '#!/bin/sh\ngit push origin main\n', { mode: 0o755 });
      assert.ok(focusedTestPaths([path], tracked, { cwd: root }).includes(audit), path);
    }
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('target-main writer audit follows vendored engine and tools scripts', () => {
  const audit = 'engine/target-main-write.test.mjs';
  for (const path of ['engine/vendor/pstack/commands/helper.sh', 'tools/vendor/release/helper.sh']) {
    assert.ok(focusedTestPaths([path], new Set([audit])).includes(audit), path);
  }
});

test('added engine shell sources select model policy audits at any depth', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-model-policy-'));
  const suites = ['engine/lib-model-policy.test.sh', 'engine/apply-model-policy-default-view.test.sh'];
  const paths = [
    'engine/formal/x/y.sh', 'engine/lib.d/fixture.sh', 'engine/fixture.sh',
    'engine/lib.d/model-not-found-cache.bash', 'engine/model-policy-same-failure.guard', 'engine/new/deep/script',
  ];
  const git = (...args) => execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim();
  try {
    mkdirSync(join(root, 'engine'), { recursive: true });
    for (const suite of suites) writeFileSync(join(root, suite), 'exit 0\n');
    for (const path of paths.filter((path) => path.endsWith('.sh'))) {
      mkdirSync(dirname(join(root, path)), { recursive: true });
      writeFileSync(join(root, path.replace(/\.sh$/, '.test.sh')), 'exit 0\n');
    }
    git('init', '-q', '-b', 'main');
    git('config', 'user.name', 'fixture');
    git('config', 'user.email', 'fixture@example.invalid');
    git('add', '.'); git('commit', '-qm', 'base');
    for (const path of paths) {
      const base = git('rev-parse', 'HEAD');
      mkdirSync(dirname(join(root, path)), { recursive: true });
      writeFileSync(join(root, path), 'value=fixture\n');
      git('add', path); git('commit', '-qm', 'add source');
      assert.equal(git('diff', '--name-only', base, 'HEAD'), path);
      const selected = execFileSync(process.execPath, [fileURLToPath(new URL('./focused-test-paths.mjs', import.meta.url)), '--range', base, 'HEAD'], { cwd: root, encoding: 'utf8' }).trim().split('\n');
      for (const suite of suites) assert.ok(selected.includes(suite), `${path} did not select ${suite}`);
    }
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('changing an engine test selects the audit selection guard', () => {
  const guard = 'engine/focused-test-paths.test.mjs';
  for (const path of ['engine/new-audit.test.sh', 'engine/new-audit.test.mjs', 'engine/open-pr-snapshot.test.py']) {
    assert.ok(focusedTestPaths([path], new Set([guard, 'engine/tick-speed.test.sh'])).includes(guard), path);
  }
});

test('schema changes select the strict structured-output audit', () => {
  const audit = 'engine/output-schemas-strict.test.mjs';
  const tracked = new Set([audit]);
  assert.ok(AUDIT_TESTS.get('engine/*.schema.json')?.includes(audit));
  assert.ok(AUDIT_TESTS.get('engine/**/*.schema.json')?.includes(audit));
  for (const path of [
    'engine/root.schema.json',
    'engine/prompts/advisor.schema.json',
    'engine/mac-autopilot/supply-cut.schema.json',
  ]) assert.ok(focusedTestPaths([path], tracked).includes(audit), `${path} did not select ${audit}`);
  assert.ok(focusedTestPaths([audit], tracked).includes(audit), 'editing the audit did not select it');
});

test('tracked engine audit globs have focused selection rules', () => {
  const root = new URL('../', import.meta.url);
  const suites = execFileSync('git', ['ls-files', '-z', '--', 'engine/*.test.sh', 'engine/*.test.mjs', 'engine/*.test.py'], {
    cwd: root, encoding: 'utf8',
  }).split('\0').filter(Boolean);
  const missingRules = (suite, source) => {
    const owners = suite.endsWith('.test.py')
      ? [...(RELATED_TESTS.get(suite) ?? []), suite.replace(/\.py$/, '.sh')].filter((path) => suites.includes(path))
      : [suite];
    return source.replace(/\\\r?\n\s*/g, ' ').split('\n').flatMap((line) => {
      const args = line.match(/\bgit\b[^|\n]*\bls-files\b([^|\n]*)/)?.[1] ?? '';
      return [...args.matchAll(/(['"])(engine\/[^'"]+)\1/g)]
        .map(([, , path]) => path)
        .filter((path) => /[*?[]/.test(path) || path.endsWith('/') || (existsSync(new URL(`../${path}`, import.meta.url)) && statSync(new URL(`../${path}`, import.meta.url)).isDirectory()))
        .map((path) => /[*?[]/.test(path) || path.endsWith('/') ? path : `${path}/`)
        .filter((path) => !AUDIT_TESTS.get(path)?.some((test) => owners.includes(test)))
        .map((path) => `${suite}: ${path}`);
    });
  };
  const uncovered = suites.flatMap((suite) => missingRules(suite, readFileSync(new URL(`../${suite}`, import.meta.url), 'utf8')));
  assert.deepEqual(uncovered, []);
  const unregistered = [
    'git ls-files',
    "'engine/unregistered-*.sh'",
  ].join(' ');
  assert.deepEqual(missingRules('engine/unregistered.test.sh', unregistered), [
    'engine/unregistered.test.sh: engine/unregistered-*.sh',
  ]);
  const directory = [
    'git ls-files',
    "'engine/unregistered/'",
  ].join(' ');
  assert.deepEqual(missingRules('engine/unregistered.test.sh', directory), [
    'engine/unregistered.test.sh: engine/unregistered/',
  ]);
});

test('maps the traffic installer to its executable owner contract', () => {
  const suites = ['engine/network-traffic.test.sh'];
  assert.deepEqual(focusedTestPaths(['engine/install-traffic-monitor.sh'], new Set(suites)), suites);
});

test('model policy helpers select their policy tests', () => {
  const suites = ['engine/config.test.sh', 'engine/lib-model-policy.test.sh'];
  const selected = focusedTestPaths(['engine/lib.d/model-policy-restrictions.sh'], new Set(suites));
  for (const suite of suites) assert.ok(selected.includes(suite), `${suite} was not selected`);
  const defaultSuites = [
    'engine/lib-model-policy.test.sh',
    'engine/model-policy-generic.test.sh',
    'engine/model-policy-live.test.sh',
  ];
  const defaultSelected = focusedTestPaths(['engine/lib.d/model-policy.sh'], new Set(defaultSuites));
  for (const suite of defaultSuites) assert.ok(defaultSelected.includes(suite), `${suite} was not selected`);
});

test('maps retro admission and skill evaluation inputs to their changed suites', () => {
  const cases = [
    ['engine/eval/decision-stages.sh', 'engine/mac-autopilot/eval-regression-revert.test.sh'],
    ['engine/retro/retro-verify.py', 'engine/retro/retro.test.sh'],
    ['engine/retro/run-retro.sh', 'engine/retro/retro.test.sh'],
    ['engine/matt-skills.sh', 'engine/matt-skills.test.sh'],
    ['engine/advisor-config.sh', 'engine/run-advisor.test.sh'],
    ['engine/advisor-config.sh', 'engine/run-advisor-batch.test.sh'],
    ['engine/lib.d/sweeps.sh', 'engine/sweep-incomplete-closed-issues.test.sh'],
    ['engine/run-triage.sh', 'engine/run-triage-handoff.test.sh'],
    ['engine/apply-model-policy-default.sh', 'engine/apply-model-policy-default-view.test.sh'],
    ['engine/apply-model-policy-default.sh', 'engine/model-policy-generic.test.sh'],
    ['engine/comms-format.sh', 'engine/notify.test.sh'],
    ['engine/comms-format.sh', 'engine/night/maintainer-health-mail.test.sh'],
    ['engine/comms-format.sh', 'engine/night/maintainer-health-mail-output-contract.test.sh'],
    ['engine/rule-lane.sh', 'engine/rule-lane.test.sh'],
    ['engine/related-tests.d/retro-candidate-admission.json', 'engine/focused-test-paths.test.mjs'],
    ['engine/related-tests.d/advisor-verdicts.json', 'engine/focused-test-paths.test.mjs'],
    ['engine/related-tests.d/incomplete-closure.json', 'engine/focused-test-paths.test.mjs'],
    ['engine/related-tests.d/source-comments.json', 'engine/focused-test-paths.test.mjs'],
    ['engine/prompts/advisor-verdicts.json', 'engine/advisor-plan.test.mjs'],
    ['engine/prompts/advisor-verdicts.json', 'engine/advisor-plan-brief.test.sh'],
    ['engine/advisor-core.sh', 'engine/advisor-plan-brief.test.sh'],
    ['engine/advisor-plan.mjs', 'engine/advisor-plan.test.mjs'],
    ['engine/related-tests.d/land-direct-main-push.json', 'engine/focused-test-paths.test.mjs'],
    ['engine/source-comments.mjs', 'engine/mac-autopilot/supply-cut-comment-targets.test.mjs'],
    ['engine/prompts/retro.md', 'engine/retro/retro.test.sh'],
    ['engine/prompts/retro.schema.json', 'engine/retro/retro.test.sh'],
  ];
  for (const [source, suite] of cases) {
    assert.ok(focusedTestPaths([source], new Set([suite])).includes(suite), `${source} did not select ${suite}`);
  }
});

test('maps PR admission changes to the scheduler merge-lane suites', () => {
  const suites = [
    'engine/mac-autopilot/scheduler-gates.test.sh',
    'engine/mac-autopilot/scheduler-gates-merge-station.test.sh',
    'engine/mac-autopilot/scheduler-gates-merge-entry.test.sh',
    'engine/mac-autopilot/pr-body-merge-lane.test.sh',
    'engine/mac-autopilot/scheduler-gates-suites-retired.test.sh',
    'engine/mac-autopilot/scheduler-gates-main-workflow.test.sh',
  ];
  for (const suite of suites) {
    assert.ok(focusedTestPaths(['engine/land-admit.sh'], new Set([suite])).includes(suite), `${suite} was not selected`);
  }
});

test('maps pin-failure triage and its shared revert path to their regression test', () => {
  const suite = 'tools/pin-fail-triage.test.sh';
  for (const source of ['tools/pin-fail-triage.sh', 'tools/main-red-revert.sh']) {
    assert.deepEqual(focusedTestPaths([source], new Set([suite])), [suite]);
  }
});

test('maps both shared-pool provisioners to their owner suites', () => {
  const paths = [
    '.github/workflows/pipeline-suites.yml',
    'engine/ci-runner-lanes.mjs',
    'engine/provision-cihost-ci-runner.sh',
    'scripts/check-regression-contract-teeth.mjs',
  ];
  const suites = [
    'engine/ci-runner-lanes.test.mjs',
    'engine/provision-cihost-ci-runner.test.sh',
    'scripts/branch-delivery-preflight.test.mjs',
    'scripts/deploy-regression-contract.test.mjs',
  ];
  assert.deepEqual(focusedTestPaths(paths, new Set(suites)), [...suites].sort());
});

test('maps release exploration dispatch and runner to their behavior tests', () => {
  const suite = 'engine/explore.test.sh';
  for (const source of [
    'engine/issue-pipeline-slices.sh',
    'engine/run-explore.sh',
    'engine/lib.d/explore.sh',
  ]) {
    assert.ok(focusedTestPaths([source], new Set([suite])).includes(suite));
  }
  assert.deepEqual(focusedTestPaths(['engine/pipeline-issue-upsert.sh'], new Set([
    'engine/pipeline-issue-upsert.test.sh',
  ])), ['engine/pipeline-issue-upsert.test.sh']);
});

test('Python and CommonJS pipeline sources require owner coverage', () => {
  const suite = 'engine/network-traffic.test.sh';
  assert.deepEqual(focusedTestPaths(['engine/network-traffic.py'], new Set([suite])), [suite]);
  for (const extension of ['py', 'cjs', 'js', 'ts']) {
    assert.throws(() => focusedTestPaths([`engine/uncovered.${extension}`], new Set()), /No focused test exists/);
  }
});

test('a deleted pipeline script needs no focused test, a changed one still does', () => {
  const repo = mkdtempSync(join(tmpdir(), 'focused-deleted-'));
  try {
    const git = (...args) => execFileSync('git', ['-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@t', ...args], { encoding: 'utf8' });
    git('init', '-q');
    mkdirSync(join(repo, 'engine'), { recursive: true });
    writeFileSync(join(repo, 'engine/retired.mjs'), 'export {};\n');
    git('add', '.');
    git('commit', '-q', '-m', 'add');
    git('rm', '-q', 'engine/retired.mjs');
    assert.deepEqual(focusedTestPaths(['engine/retired.mjs'], new Set(), { cwd: repo }), []);
    assert.throws(() => focusedTestPaths(['engine/uncovered.mjs'], new Set(), { cwd: repo }), /No focused test exists/);
    git('commit', '-q', '-m', 'delete');
    const refs = { baseRef: 'HEAD~1', headRef: 'HEAD', cwd: repo };
    assert.deepEqual(focusedTestPaths(['engine/retired.mjs'], new Set(), refs), []);
    assert.throws(() => focusedTestPaths(['engine/uncovered.mjs'], new Set(), refs), /No focused test exists/);
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});

test('retired work-plan runner paths do not select its deleted test', () => {
  for (const path of [
    'engine/check-work-plan.sh',
    'engine/systemd/zf-work-plan-acceptance.service',
    'engine/systemd/zf-work-plan-acceptance.timer',
  ]) assert.equal(RELATED_TESTS.has(path), false, path);
});

test('maps lifecycle source to cleanup and shared phase admission coverage', () => {
  const suites = ['engine/execution-admission.test.sh', 'engine/git-fetch-bounded.test.sh', 'engine/worktree-lifecycle.test.sh'];
  assert.deepEqual(focusedTestPaths(['engine/worktree-lifecycle.sh'], new Set(suites)), suites);
});

test('maps the PR required-check aggregate and shared merge policy to their focused tests', () => {
  const aggregate = 'engine/ci/pr-required-aggregate.test.mjs';
  assert.deepEqual(focusedTestPaths(['engine/ci/pr-required-aggregate.mjs'], new Set([aggregate])), [aggregate]);
  assert.ok(RELATED_TESTS.get('engine/lib.sh').includes('engine/main-release-ready-cache.test.sh'));
});

test('maps shared merge-policy changes to aggregate-check consumer suites', () => {
  const suites = [
    'engine/ci-priority-lane.test.mjs',
    'engine/hold.test.sh',
    'engine/sweep-merges.test.sh',
  ];
  for (const source of ['engine/lib.sh', 'engine/mac-autopilot/required-pr-checks.json']) {
    const selected = focusedTestPaths([source], new Set(suites));
    assert.deepEqual([...selected].sort(), [...suites].sort(), source);
  }
});

test('maps release helper modules to their focused suites', () => {
  const suites = new Set([
    'engine/release/runner.test.sh',
    'engine/release/drift-filter.test.sh',
    'engine/release/helpers.test.sh',
  ]);
  for (const [source, expected] of [
    ['engine/release/runner.sh', ['engine/release/runner.test.sh', 'engine/release/drift-filter.test.sh', 'engine/release/helpers.test.sh']],
    ['engine/release/drift-filter.sh', ['engine/release/drift-filter.test.sh']],
    ['engine/release/rollback.sh', ['engine/release/helpers.test.sh']],
    ['engine/release/loss-probe.sh', ['engine/release/helpers.test.sh']],
    ['engine/release/post-deploy.sh', ['engine/release/helpers.test.sh']],
  ]) {
    assert.deepEqual([...focusedTestPaths([source], suites)].sort(), [...expected].sort(), source);
  }
});

test('maps target config data to its reader suites', () => {
  for (const [source, suites] of [
    ['.zenoforge/model-policy.default.json', ['engine/lib.test.sh', 'engine/apply-model-policy-default-view.test.sh']],
    ['.zenoforge/mac-autopilot/NODE-HEALTH.md', ['engine/mac-autopilot/dashboard-front.test.sh', 'engine/mac-autopilot/node_health.test.sh']],
    ['.zenoforge/mac-autopilot/config.template.json', ['engine/mac-autopilot/scheduler-gates.test.sh', 'engine/mac-autopilot/start.test.sh']],
    ['.zenoforge/mac-autopilot/product-lane-skills.txt', ['engine/mac-autopilot/scheduler-gates.test.sh']],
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
    ['.zenoforge/prompts/recut.md', ['engine/run-recut.test.sh']],
    ['.zenoforge/prompts/recut.schema.json', ['engine/run-recut.test.sh']],
    ['.zenoforge/prompts/review-contract.md', ['engine/mac-autopilot/scheduler.test.sh', 'engine/mac-autopilot/supervisor-arbiter.test.sh']],
    ['.zenoforge/prompts/supervisor-arbiter.md', [
      'engine/eval/runner.test.mjs',
      'engine/mac-autopilot/scheduler.test.sh',
      'engine/mac-autopilot/supervisor-arbiter.test.sh',
    ]],
    ['.zenoforge/prompts/triage.md', ['engine/run-triage.test.sh', 'engine/run-triage-batch.test.sh']],
    ['.zenoforge/prompts/triage.schema.json', ['engine/run-triage.test.sh', 'engine/run-triage-batch.test.sh']],
    ['.zenoforge/mac-autopilot/required-pr-checks.json', ['engine/lib.test.sh', 'engine/mac-autopilot/scheduler-gates.test.sh', 'engine/hotfix/hf-merge.test.sh']],
    ['.zenoforge/state/ci-known-flakes.json', ['engine/ci-flake-classification.test.sh']],
    ['.zenoforge/state/hand-priority.json', ['engine/dispatch-load-guard.test.sh']],
    ['.zenoforge/state/risk-paths.json', ['engine/risk-class.test.mjs']],
    ['.zenoforge/state/rule-files.json', ['engine/rule-lane.test.sh', 'engine/landed-incident-guards.test.sh']],
    ['.zenoforge/state/rulings.json', ['engine/check-rulings.test.sh', 'engine/pipeline-system-close-evidence.test.sh']],
    ['.zenoforge/state/scheduling-policy.json', ['engine/check-rulings.test.sh']],
    ['.zenoforge/state/incident-guards.json', ['engine/night/incident-guard-audit.test.mjs']],
    ['.zenoforge/state/deploy-culprit.json', ['engine/deploy-culprit.test.sh']],
    ['.zenoforge/state/feature-map.json', ['engine/verification-plan.test.mjs']],
    ['.zenoforge/state/focused-test-map.json', ['engine/focused-test-paths.test.mjs']],
    ['.zenoforge/state/user-surface-paths.json', ['engine/verification-map-audit.test.mjs']],
    ['.zenoforge/state/production-tenant-marker-exceptions.json', ['engine/night/production-tenant-marker-readonly.test.sh']],
    ['.zenoforge/mac-autopilot/worker-docs.json', ['engine/mac-autopilot/sched-pack-file.test.sh']],
    ['.zenoforge/fixtures/advisor-batch-broken-from-journal.ndjson', ['engine/run-advisor-batch.test.sh']],
  ]) {
    assert.deepEqual(focusedTestPaths([source], new Set(suites)), [...suites].sort(), source);
  }
});

test('the config root focused-test map wins over a retained pack copy', () => {
  const root = mkdtempSync(join(tmpdir(), 'zf-focused-map-config-'));
  const configRoot = join(root, '.zenoforge');
  const packDir = join(root, 'pack');
  mkdirSync(join(configRoot, 'state'), { recursive: true });
  mkdirSync(join(packDir, 'state'), { recursive: true });
  writeFileSync(join(configRoot, 'state/focused-test-map.json'), JSON.stringify({
    pack_root: 'scripts/agent',
    related_tests: { 'docs/config-only.md': ['scripts/agent/config-suite.test.sh'] },
  }));
  writeFileSync(join(packDir, 'state/focused-test-map.json'), JSON.stringify({
    pack_root: 'scripts/agent',
    related_tests: { 'docs/config-only.md': ['scripts/agent/pack-suite.test.sh'] },
  }));
  const code = `import(${JSON.stringify(new URL('./focused-test-paths.mjs', import.meta.url).href)})
    .then(({ focusedTestPaths }) => console.log(JSON.stringify(
      focusedTestPaths(['docs/config-only.md'], new Set(['engine/config-suite.test.sh', 'engine/pack-suite.test.sh'])))))`;
  const result = spawnSync(process.execPath, ['--input-type=module', '-e', code], {
    encoding: 'utf8',
    env: { ...process.env, ZF_CONFIG_ROOT: configRoot, ZF_PACK_DIR: packDir },
  });
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(JSON.parse(result.stdout), ['engine/config-suite.test.sh']);
});

test('maps Nexus retention code and unit tests to the tracked owner-classification suite', () => {
  const suite = 'engine/nexus-retention-reference-owners.test.sh';
  const tracked = new Set([suite]);
  assert.deepEqual(focusedTestPaths(['scripts/ops/nexus-retention.py'], tracked), [suite]);
  assert.deepEqual(focusedTestPaths(['scripts/ops/nexus-retention.test.py'], tracked), [suite]);
});

test('maps tick source to existing fetch and timer repair coverage', () => {
  const suites = ['engine/git-fetch-bounded.test.sh', 'engine/run-tick-timer-repair.test.sh', 'engine/run-tick.test.sh'];
  assert.deepEqual(focusedTestPaths(['engine/run-tick.sh'], new Set(suites)), suites);
});

test('helper caller coverage without a same-name suite is selectable', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-helper-owner-'));
  const git = (...args) => execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim();
  try {
    mkdirSync(join(root, 'engine'), { recursive: true });
    const helper = 'engine/shared-helper.sh';
    const suite = 'engine/consumer.test.sh';
    writeFileSync(join(root, helper), 'shared_value() { printf old; }\n');
    writeFileSync(join(root, suite), 'source engine/shared-helper.sh\nshared_value\n');
    git('init', '-q'); git('config', 'user.name', 'fixture'); git('config', 'user.email', 'fixture@example.invalid');
    git('add', '.'); git('commit', '-qm', 'base');
    const baseRef = git('rev-parse', 'HEAD');
    writeFileSync(join(root, helper), 'shared_value() { printf new; }\n');
    git('add', '.'); git('commit', '-qm', 'change helper');
    assert.deepEqual(focusedTestPaths([helper], new Set([helper, suite]), {
      baseRef, headRef: 'HEAD', cwd: root,
    }), [suite]);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('direct mode drops tests that only mention a changed source file name', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-direct-'));
  const git = (...args) => execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim();
  try {
    mkdirSync(join(root, 'engine'), { recursive: true });
    const source = 'engine/widget.sh', owner = 'engine/widget.test.sh', mention = 'engine/other.test.sh';
    writeFileSync(join(root, source), 'echo old\n');
    writeFileSync(join(root, owner), 'bash engine/widget.sh\n');
    writeFileSync(join(root, mention), '# widget.sh is read by the factory\n');
    git('init', '-q'); git('config', 'user.name', 'fixture'); git('config', 'user.email', 'fixture@example.invalid');
    git('add', '.'); git('commit', '-qm', 'base');
    const baseRef = git('rev-parse', 'HEAD');
    writeFileSync(join(root, source), 'echo new\n');
    git('add', '.'); git('commit', '-qm', 'change source');
    const tracked = new Set([source, owner, mention]);
    const refs = { baseRef, headRef: 'HEAD', cwd: root };
    const full = focusedTestPaths([source], tracked, refs);
    assert.ok(full.includes(owner) && full.includes(mention), full.join());
    assert.deepEqual(focusedTestPaths([source], tracked, { ...refs, direct: true }).filter((p) => p === owner || p === mention), [owner]);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('selects tests for changed quoted shell log keys and skips broad keys', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-log-keys-'));
  const shell = 'scripts/emit.sh';
  const fooTest = 'engine/foo-key.test.sh';
  const plainTest = 'engine/plain-key.test.sh';
  const broadTests = Array.from({ length: 16 }, (_, index) => `engine/broad-${index}.test.mjs`);
  const tracked = new Set([shell, fooTest, plainTest, ...broadTests]);
  const skipped = [];
  const originalError = console.error;
  const git = (...args) => execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim();
  try {
    mkdirSync(join(root, 'scripts'), { recursive: true });
    mkdirSync(join(root, 'engine'), { recursive: true });
    writeFileSync(join(root, shell), "printf '%s\\n' old\n");
    writeFileSync(join(root, fooTest), "grep -F 'foo_key=' output\n");
    writeFileSync(join(root, plainTest), "grep -F 'plain_key=' output\n");
    for (const path of broadTests) writeFileSync(join(root, path), 'assert.match(log, /broad_key=/);\n');
    git('init', '-q'); git('config', 'user.name', 'fixture'); git('config', 'user.email', 'fixture@example.invalid');
    git('add', '.'); git('commit', '-qm', 'base');
    const baseRef = git('rev-parse', 'HEAD');
    writeFileSync(join(root, shell), "printf '%s\\n' \"foo_key=$foo broad_key=$broad\"\nplain_key=$plain\n");
    git('add', shell); git('commit', '-qm', 'change log keys');

    console.error = (message) => skipped.push(message);
    assert.deepEqual(focusedTestPaths([shell], tracked, { baseRef, headRef: 'HEAD', cwd: root }), [fooTest]);
    assert.match(skipped.join('\n'), /broad_key/);
  } finally {
    console.error = originalError;
    rmSync(root, { recursive: true, force: true });
  }
});

test('selects tests that stub a changed gh api endpoint without naming the changed function', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-gh-endpoints-'));
  const shell = 'scripts/fetch.sh';
  const blockedTest = 'engine/stub-blocked-by.test.sh';
  const commentsTest = 'engine/stub-pr-comments.test.sh';
  const otherTest = 'engine/stub-other-endpoint.test.sh';
  const genericTests = Array.from({ length: 20 }, (_, index) => `engine/stub-issue-${index}.test.sh`);
  const tracked = new Set([shell, blockedTest, commentsTest, otherTest, ...genericTests]);
  const git = (...args) => execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim();
  try {
    mkdirSync(join(root, 'scripts'), { recursive: true });
    mkdirSync(join(root, 'engine'), { recursive: true });
    writeFileSync(join(root, shell), 'fetch() {\n  gh api "repos/$1/issues/$2/dependencies/blocked_by"\n  gh api --paginate "repos/{owner}/{repo}/pulls/$pr/comments"\n  gh api "repos/$1/issues/$2"\n}\n');
    writeFileSync(join(root, blockedTest), "[[ $1 =~ ^repos/[^/]+/[^/]+/issues/([0-9]+)/dependencies/blocked_by$ ]]\n");
    writeFileSync(join(root, commentsTest), "case $* in 'api --paginate repos/{owner}/{repo}/pulls/505/comments'*) cat comments.json ;; esac\n");
    writeFileSync(join(root, otherTest), 'case $2 in repos/o/r/issues/7/labels) echo ok ;; esac\n');
    for (const path of genericTests) writeFileSync(join(root, path), 'case $2 in repos/o/r/issues/7) echo ok ;; esac\n');
    git('init', '-q'); git('config', 'user.name', 'fixture'); git('config', 'user.email', 'fixture@example.invalid');
    git('add', '.'); git('commit', '-qm', 'base');
    const baseRef = git('rev-parse', 'HEAD');
    writeFileSync(join(root, shell), 'fetch() {\n  gh api "repos/$1/issues/$2/dependencies/blocked_by?per_page=100"\n  set -- api --paginate "repos/{owner}/{repo}/pulls/$pr/comments"\n  gh api "repos/$1/issues/$2?x=1"\n}\n');
    git('add', shell); git('commit', '-qm', 'change endpoints');

    assert.deepEqual(focusedTestPaths([shell], tracked, { baseRef, headRef: 'HEAD', cwd: root }), [blockedTest, commentsTest]);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('routes CI infrastructure changes through focused contracts', () => {
  const suite = 'engine/ci-infrastructure-focused.test.sh';
  const tracked = new Set([suite]);
  for (const path of [
    '.dagger/src/index.ts',
    'scripts/ci/dagger-run.mjs',
    '.github/workflows/postsubmit.yml',
    'scripts/check-production-image-contract.mjs',
    'scripts/production-image-contract.json',
  ]) {
    assert.ok(focusedTestPaths([path], tracked).includes(suite), path);
  }
});

test('routes Dagger scope through the target pipeline suite roots', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-dagger-scope-'));
  const configRoot = join(root, '.zenoforge');
  const priorConfigRoot = process.env.ZF_CONFIG_ROOT;
  const suite = 'project-tests/ci-infrastructure-focused.test.sh';
  mkdirSync(configRoot, { recursive: true });
  writeFileSync(join(configRoot, 'ci.json'), JSON.stringify({ pipeline_suite_roots: ['project-tests'] }));
  process.env.ZF_CONFIG_ROOT = configRoot;
  try {
    assert.equal(routesToDaggerSuite(['.dagger/src/index.ts'], new Set([suite]), { cwd: root }), true);
    assert.equal(routesToDaggerSuite(['docs/overview.md'], new Set([suite]), { cwd: root }), false);
  } finally {
    if (priorConfigRoot === undefined) delete process.env.ZF_CONFIG_ROOT;
    else process.env.ZF_CONFIG_ROOT = priorConfigRoot;
    rmSync(root, { recursive: true, force: true });
  }
});

test('workflow proxy removals select their regression contract', () => {
  const regression = 'scripts/deploy-regression-contract.test.mjs';
  const tracked = new Set([regression]);
  for (const path of [
    '.github/workflows/agent-workflow-contract.yml',
    '.github/workflows/migration-sql-gate.yml',
  ]) {
    assert.ok(focusedTestPaths([path], tracked).includes(regression), path);
  }
});

test('maps shared test write guard to its refusal regression', () => {
  assert.deepEqual(focusedTestPaths([
    'engine/write-guard.sh',
  ], new Set(['engine/test-write-guard.test.sh'])), [
    'engine/test-write-guard.test.sh',
  ]);
});

test('maps direct-main files to tracked local tests', () => {
  const productTests = Object.values(readPackJson('state/focused-test-map.json')?.related_tests ?? {}).flat();
  const capacityTest = productTests.find((path) => (
    path.startsWith('scripts/ops/') && path.endsWith('build-capacity-reclaim.test.sh')
  )) ?? 'engine/systemd/cihost-build-capacity-reclaim.test.sh';
  const capacitySource = [...RELATED_TESTS.entries()].find(([, tests]) => tests.includes(capacityTest))?.[0]
    ?? 'engine/systemd/cihost-build-capacity-reclaim.sh';
  assert.deepEqual(new Set(focusedTestPaths([
    'engine/land-direct-main.sh',
    'engine/land-direct-main-push.sh',
    'engine/night/health-maintenance.sh',
    'engine/night/node-health-rules.sh',
    'engine/check-rulings.sh',
    'engine/probe-codex-sandbox.sh',
    'engine/pipeline-system-deliver.mjs',
    'engine/record-unit-result.sh',
    'engine/hotfix-loss-probe.sh',
    'engine/run-release.sh',
    capacitySource,
    'engine/state/rulings.json',
    'engine/systemd/zenoforge-health-maintenance.service',
    'engine/systemd/zenoforge-health-maintenance.timer',
    'engine/systemd/zenoforge-health-mail.service',
    'engine/systemd/zenoforge-health-mail.timer',
    'docs/agents/branch-delivery-preflight.md',
  ], new Set([
    'engine/land-direct-main.test.sh',
    'engine/land-merge-result-check.test.sh',
    'engine/lib.test.sh',
    'engine/night/night.test.sh',
    'engine/night/node-health-rules.test.sh',
    'engine/night/health-maintenance.test.sh',
    'engine/night/merge-lock.test.sh',
    'engine/issue-pipeline.test.sh',
    'engine/pipeline-system-deliver.test.mjs',
    'engine/check-rulings.test.sh',
    'scripts/release/release-hotfix-snapshot.test.sh',
    'engine/tests/release-runner.test.sh',
    capacityTest,
  ]))), new Set([
    'engine/check-rulings.test.sh',
    'engine/issue-pipeline.test.sh',
    'engine/land-merge-result-check.test.sh',
    'engine/land-direct-main.test.sh',
    'engine/lib.test.sh',
    'engine/night/night.test.sh',
    'engine/night/node-health-rules.test.sh',
    'engine/night/health-maintenance.test.sh',
    'engine/pipeline-system-deliver.test.mjs',
    'scripts/release/release-hotfix-snapshot.test.sh',
    'engine/tests/release-runner.test.sh',
    capacityTest,
  ]));
});

test('maps the maintainer rulings registry to its metadata contract test', () => {
  const suite = 'engine/state/rulings.test.mjs';
  assert.deepEqual(focusedTestPaths(
    ['engine/state/rulings.json'],
    new Set([suite]),
  ), [suite]);
});

test('maps the practices index and AGENTS pointer to their documentation check', () => {
  const suite = 'engine/practices-index.test.mjs';
  for (const source of ['AGENTS.md', 'docs/agents/practices.md', 'docs/adr/index.md']) {
    assert.deepEqual(focusedTestPaths([source], new Set([suite])), [suite], source);
  }
});

test('selects index and size checks for independent fragments', () => {
  const tracked = new Set(['engine/practices-index.test.mjs', 'engine/size-ratchet.test.sh']);
  for (const source of ['docs/adr/issue-42-example.md', 'docs/agents/practices.d/issue-42.md']) {
    assert.ok(focusedTestPaths([source], tracked).includes('engine/practices-index.test.mjs'), source);
  }
  assert.ok(focusedTestPaths(['tools/size-baseline.d/engine/example.sh.txt'], tracked).includes('engine/size-ratchet.test.sh'));
});

test('routes the remote GitNexus index publisher to its fake-host test', () => {
  const productTests = Object.values(readPackJson('state/focused-test-map.json')?.related_tests ?? {}).flat();
  const indexTest = productTests.find((path) => (
    path.startsWith('scripts/ops/') && path.includes('gitnexus') && path.endsWith('index.test.sh')
  )) ?? 'engine/gitnexus-cihost-index.test.sh';
  const indexSource = [...RELATED_TESTS.entries()].find(([, tests]) => tests.includes(indexTest))?.[0]
    ?? 'engine/gitnexus-cihost-index.sh';
  assert.deepEqual(
    focusedTestPaths(
      [indexSource],
      new Set([indexTest]),
    ),
    [indexTest],
  );
});


test('maps feature verification sources to their planner coverage', () => {
  const tracked = new Set([
    'engine/verification-plan.test.mjs',
    'engine/verification-plan-runtime.test.sh',
  ]);
  assert.deepEqual(focusedTestPaths(['engine/verification-plan.mjs'], tracked), [
    'engine/verification-plan.test.mjs',
  ]);
  assert.deepEqual(focusedTestPaths(['scripts/e2e/yangfeng-regression/catalog.json'], tracked), [
    'engine/verification-plan.test.mjs',
  ]);
  const runtime = focusedTestPaths(['engine/verification-plan-runtime.sh'], tracked);
  assert.ok(runtime.includes('engine/verification-plan-runtime.test.sh'));
});

test('maps manual lesson folding to its remaining fixtures', () => {
  const tracked = new Set([
    'engine/check-rulings.test.sh',
    'engine/land-direct-main.test.sh',
    'engine/night/night.test.sh',
    'engine/pipeline-system-deliver.test.mjs',
    'scripts/branch-delivery-preflight.test.mjs',
  ]);
  for (const source of ['engine/lesson-fragments.sh']) {
    const selected = focusedTestPaths([source], tracked);
    assert.ok(selected.includes('engine/check-rulings.test.sh'));
    assert.ok(selected.includes('engine/land-direct-main.test.sh'));
    assert.ok(selected.includes('engine/night/night.test.sh'));
    assert.ok(selected.includes('engine/pipeline-system-deliver.test.mjs'));
    assert.ok(selected.includes('scripts/branch-delivery-preflight.test.mjs'));
  }
});

test('maps verification maintenance sources to map-audit coverage', () => {
  const tracked = new Set([
    'engine/verification-plan.test.mjs',
    'engine/verification-map-audit.test.mjs',
  ]);
  assert.deepEqual(focusedTestPaths(['engine/verification-map-audit.mjs'], tracked), [
    'engine/verification-map-audit.test.mjs',
  ]);
  const mapTests = focusedTestPaths(['scripts/e2e/yangfeng-regression/catalog.json'], tracked);
  assert.ok(mapTests.includes('engine/verification-plan.test.mjs'));
  assert.ok(mapTests.includes('engine/verification-map-audit.test.mjs'));
});

test('maps throughput metrics to their focused coverage', () => {
  assert.deepEqual(focusedTestPaths(
    ['engine/throughput-metrics.mjs'],
    new Set(['engine/throughput-metrics.test.mjs']),
  ), ['engine/throughput-metrics.test.mjs']);
});

test('adds cross-script scanners for any pipeline shell or module change', () => {
  const scanners = [
    'engine/jq-arg-safety.test.sh',
    'engine/notify.test.sh',
    'engine/queue-order.test.sh',
    'engine/self-contained-imports.test.mjs',
  ];
  const tracked = new Set([...scanners, 'engine/run-recut.test.sh']);

  assert.deepEqual(focusedTestPaths(['engine/run-recut.sh'], tracked), [
    'engine/jq-arg-safety.test.sh',
    'engine/notify.test.sh',
    'engine/queue-order.test.sh',
    'engine/run-recut.test.sh',
    'engine/self-contained-imports.test.mjs',
  ]);
  assert.deepEqual(focusedTestPaths(['engine/focused-test-paths.mjs'], new Set([
    ...scanners,
    'engine/focused-test-paths.test.mjs',
  ])), [
    'engine/focused-test-paths.test.mjs',
    ...scanners,
  ]);
});

test('adds cross-script scanners when a pipeline test file itself changes', () => {
  const scanners = [
    'engine/jq-arg-safety.test.sh',
    'engine/notify.test.sh',
    'engine/queue-order.test.sh',
    'engine/self-contained-imports.test.mjs',
  ];
  assert.deepEqual(focusedTestPaths(['engine/focused-test-paths.test.mjs'], new Set([
    ...scanners,
    'engine/focused-test-paths.test.mjs',
  ])), [
    'engine/focused-test-paths.test.mjs',
    ...scanners,
  ]);
});

test('maps supervisor hold helper to its live hold regressions', () => {
  assert.deepEqual(focusedTestPaths(['engine/supervisor-holds.sh'], new Set([
    'engine/hold.test.sh',
    'engine/issue-pipeline.test.sh',
    'engine/jq-arg-safety.test.sh',
    'engine/night/night.test.sh',
    'engine/notify.test.sh',
    'engine/queue-order.test.sh',
    'engine/run-recut.test.sh',
  ])), [
    'engine/hold.test.sh',
    'engine/issue-pipeline.test.sh',
    'engine/jq-arg-safety.test.sh',
    'engine/night/night.test.sh',
    'engine/notify.test.sh',
    'engine/queue-order.test.sh',
    'engine/run-recut.test.sh',
  ]);
});

test('maps land queue to enqueue and worker coverage', () => {
  assert.deepEqual(focusedTestPaths([
    'engine/land-queue.sh',
  ], new Set(['engine/land-direct-main.test.sh', 'engine/land-queue.test.sh'])), [
    'engine/land-direct-main.test.sh',
    'engine/land-queue.test.sh',
  ]);
});

test('maps incident guard changes to ruling and lesson allocation coverage', () => {
  assert.deepEqual(focusedTestPaths([
    'engine/state/incident-guards.json',
  ], new Set(['engine/check-rulings.test.sh', 'engine/land-direct-main.test.sh'])), [
    'engine/check-rulings.test.sh',
    'engine/land-direct-main.test.sh',
  ]);
});

test('maps the hand watchdog and production anomaly monitor to live regressions', () => {
  assert.deepEqual(new Set(focusedTestPaths([
    'engine/night/hand-agent-watchdog.sh',
    'engine/night/node-health.sh',
  ], new Set([
    'engine/night/night.test.sh',
    'engine/night/node-health-rules.test.sh',
    'engine/night/prod-errors-readonly.test.sh',
    'engine/night/prod-errors-assess.test.py',
    'engine/night/pipeline-codex-pid.test.sh',
  ]))), new Set([
    'engine/night/night.test.sh',
    'engine/night/node-health-rules.test.sh',
    'engine/night/pipeline-codex-pid.test.sh',
    'engine/night/prod-errors-assess.test.py',
    'engine/night/prod-errors-readonly.test.sh',
  ]));
});

test('maps lesson document changes to lesson ID allocation coverage', () => {
  assert.deepEqual(focusedTestPaths([
    'lessons/RULES.md',
  ], new Set(['engine/land-direct-main.test.sh'])), [
    'engine/land-direct-main.test.sh',
  ]);
});

test('maps lesson changes to a same-named suite under configured pipeline roots', () => {
  const repo = mkdtempSync(join(tmpdir(), 'focused-configured-suite-'));
  const suite = 'project-tests/land-direct-main.test.sh';
  try {
    writeFileSync(join(process.env.ZF_CONFIG_ROOT, 'ci.json'), JSON.stringify({ pipeline_suite_roots: ['project-tests'] }));
    assert.deepEqual(focusedTestPaths(['lessons/x.md'], new Set([suite]), { cwd: repo }), [suite]);
  } finally {
    rmSync(join(process.env.ZF_CONFIG_ROOT, 'ci.json'), { force: true });
    rmSync(repo, { recursive: true, force: true });
  }
});

test('intersects selected suites when main changes a shared landing helper', () => {
  assert.deepEqual(intersectingFocusedTestPaths(
    ['engine/land-direct-main.sh'],
    ['engine/land-direct-main-bootstrap.sh'],
    new Set([
      'engine/land-direct-main.test.sh',
      'engine/jq-arg-safety.test.sh',
      'engine/notify.test.sh',
      'engine/queue-order.test.sh',
    ]),
  ), [
    'engine/jq-arg-safety.test.sh',
    'engine/land-direct-main.test.sh',
    'engine/notify.test.sh',
    'engine/queue-order.test.sh',
  ]);
});

test('returns no focused suites for a disjoint main advance', () => {
  assert.deepEqual(intersectingFocusedTestPaths(
    ['engine/land-direct-main.sh'],
    ['docs/agents/landing.md'],
    new Set([
      'engine/land-direct-main.test.sh',
      'engine/jq-arg-safety.test.sh',
      'engine/notify.test.sh',
      'engine/queue-order.test.sh',
    ]),
  ), []);
});

test('maps deploy culprit helper to release regression', () => {
  assert.deepEqual(focusedTestPaths([
    'engine/deploy-culprit.sh',
  ], new Set(['scripts/release/run-release.test.sh'])), [
    'scripts/release/run-release.test.sh',
  ]);
});

test('maps the Engine release dispatcher to its dispatch contract', () => {
  assert.deepEqual(focusedTestPaths(
    ['engine/run-release.sh'],
    new Set(['engine/tests/release-runner.test.sh']),
  ), ['engine/tests/release-runner.test.sh']);
});

test('keeps release concurrency default regression selected when runner changes', () => {
  assert.deepEqual(focusedTestPaths([
    'scripts/release/run-release.test.sh',
  ], new Set([
    'scripts/release/run-release.test.sh',
    'scripts/release/run-release-group-summary.test.sh',
  ])), [
    'scripts/release/run-release-group-summary.test.sh',
    'scripts/release/run-release.test.sh',
  ]);
});

test('maps maintainer health mail runner to notify contract coverage', () => {
  assert.deepEqual(focusedTestPaths([
    'engine/night/maintainer-health-mail.sh',
  ], new Set([
    'engine/night/maintainer-health-mail.test.sh',
    'engine/notify.test.sh',
    'engine/night/daily-perf-report.test.sh',
    'engine/night/maintainer-health-mail-incident.test.sh',
  ])), [
    'engine/night/daily-perf-report.test.sh',
    'engine/night/maintainer-health-mail-incident.test.sh',
    'engine/night/maintainer-health-mail.test.sh',
    'engine/notify.test.sh',
  ]);
});

test('historical ranges use current focused-test mappings', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-test-history-'));
  const mapper = join(root, 'engine/focused-test-paths.mjs');
  try {
    mkdirSync(dirname(mapper), { recursive: true });
    writeFileSync(mapper, readFileSync(new URL('./focused-test-paths.mjs', import.meta.url), 'utf8'));
    writeFileSync(join(dirname(mapper), 'pack-dir.mjs'), readFileSync(new URL('./pack-dir.mjs', import.meta.url), 'utf8'));
    copyFileSync(new URL('./repo-wide-audit-tests.json', import.meta.url), join(dirname(mapper), 'repo-wide-audit-tests.json'));
    writeFileSync(join(root, 'engine/roadmap.sh'), '#!/usr/bin/env bash\necho old\n');
    execFileSync('git', ['init', '-q', '-b', 'main'], { cwd: root });
    execFileSync('git', ['config', 'user.name', 'fixture'], { cwd: root });
    execFileSync('git', ['config', 'user.email', 'fixture@example.invalid'], { cwd: root });
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'base'], { cwd: root });
    const base = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).trim();
    writeFileSync(join(root, 'engine/roadmap.sh'), '#!/usr/bin/env bash\necho changed\n');
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'historical roadmap change'], { cwd: root });
    const historicalHead = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).trim();
    writeFileSync(join(root, 'engine/roadmap-order.test.sh'), '#!/usr/bin/env bash\n');
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'add current roadmap coverage'], { cwd: root });

    const selected = execFileSync(process.execPath, [mapper, '--range', base, historicalHead], {
      cwd: root,
      encoding: 'utf8',
    }).trim().split('\n');
    assert.deepEqual(selected, ['engine/roadmap-order.test.sh']);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('replays the #1220 scheduler helper and caller shape without losing owner suites', () => {
  const repo = mkdtempSync(join(tmpdir(), 'focused-scheduler-history-'));
  const changes = [
    ['engine/mac-autopilot/scheduler.d/core.sh', 'tick_rest_usage_summary() { printf old; }\n', 'tick_rest_usage_summary() { printf new; }\n'],
    ['engine/mac-autopilot/scheduler.d/ci-stuck-unqueued.sh', 'ci_stuck_unqueued_pending() { printf old; }\n', 'ci_stuck_unqueued_pending() { printf new; }\n'],
    ['engine/mac-autopilot/scheduler.d/merge-lane.sh',
      'source "$HERE/ci-stuck-unqueued.sh"\nmerge_entry() { printf old; }\nrun_merge_lane_pass() { ci_stuck_unqueued_pending; }\n',
      'source "$HERE/ci-stuck-unqueued.sh"\nmerge_entry() { tick_rest_usage_summary; }\nrun_merge_lane_pass() { ci_stuck_unqueued_pending; }\n'],
    ['engine/mac-autopilot/scheduler.sh',
      'source "$HERE/scheduler.d/core.sh"\nsource "$HERE/scheduler.d/merge-lane.sh"\nsource "$HERE/scheduler.d/ci-admission.sh"\nsource "$HERE/scheduler.d/harvest-station.sh"\nmain() { :; }\n',
      'source "$HERE/scheduler.d/core.sh"\nsource "$HERE/scheduler.d/merge-lane.sh"\nsource "$HERE/scheduler.d/ci-admission.sh"\nsource "$HERE/scheduler.d/harvest-station.sh"\nmain() { tick_rest_usage_summary; merge_entry; ci_station_tick; harvest_station_tick; }\n'],
    ['engine/mac-autopilot/scheduler.d/existing-walk-station.sh', 'existing_walk_tick_pass() { printf old; }\n', 'existing_walk_tick_pass() { printf new; }\n'],
    ['engine/mac-autopilot/scheduler.d/harvest-station.sh',
      'harvest_station_tick() { printf old; }\nreport_only_pr_requeue_harvest() { printf old; }\n',
      'harvest_station_tick() { tick_rest_usage_summary; }\nreport_only_pr_requeue_harvest() { gh_run_list_cached; }\n'],
    ['engine/mac-autopilot/scheduler.d/ci-admission.sh',
      'ci_assign_wip() { printf old; }\nci_station_tick() { ci_assign_wip; }\n',
      'ci_assign_wip() { gh_run_list_cached; }\nci_station_tick() { tick_rest_usage_summary; ci_assign_wip; }\n'],
    ['engine/mac-autopilot/scheduler.d/ci-status.sh', 'ci_cancelled() { printf old; }\n', 'ci_cancelled() { gh_run_list_cached; }\n'],
  ];
  const suites = [
    'engine/mac-autopilot/scheduler.d/existing-walk-station.test.sh',
    'engine/mac-autopilot/scheduler.d/harvest-station.test.sh',
    'engine/mac-autopilot/scheduler-gates.test.sh',
    'engine/mac-autopilot/scheduler-gates-ci-slots.test.sh',
    'engine/mac-autopilot/token-spend-gate.test.sh',
    'engine/mac-autopilot/claude-implement-harvest.test.sh',
    'engine/mac-autopilot/no-finding-repair-route.test.sh',
    'engine/mac-autopilot/scheduler.d/ci-admission-draft-starve.test.sh',
    'engine/mac-autopilot/scheduler.d/ci-merge-admission-batch.test.sh',
    'engine/mac-autopilot/scheduler-gates-merge-entry.test.sh',
    'engine/mac-autopilot/scheduler-gates-merge-station.test.sh',
  ];
  const git = (...args) => execFileSync('git', args, { cwd: repo, encoding: 'utf8' }).trim();
  try {
    for (const [path, before] of changes) {
      mkdirSync(dirname(join(repo, path)), { recursive: true });
      writeFileSync(join(repo, path), before);
    }
    for (const path of suites) {
      mkdirSync(dirname(join(repo, path)), { recursive: true });
      writeFileSync(join(repo, path), '#!/usr/bin/env bash\n');
    }
    git('init', '-q', '-b', 'main');
    git('config', 'user.name', 'fixture');
    git('config', 'user.email', 'fixture@example.invalid');
    git('add', '.');
    git('commit', '-qm', 'before #1220 scheduler changes');
    const baseRef = git('rev-parse', 'HEAD');
    for (const [path, , after] of changes) writeFileSync(join(repo, path), after);
    git('add', '.');
    git('commit', '-qm', '#1220 scheduler change shape');
    const headRef = git('rev-parse', 'HEAD');
    const changed = git('diff', '--name-only', '--no-renames', `${baseRef}..${headRef}`).split('\n');
    const tracked = new Set(git('ls-tree', '-r', '--name-only', 'HEAD').split('\n'));
    let selected;
    assert.doesNotThrow(() => {
      selected = focusedTestPaths(changed, tracked, { baseRef, headRef, mappingRef: 'HEAD', cwd: repo });
    });
    for (const suite of suites.slice(0, 7)) assert.ok(selected.includes(suite), suite);
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});

test('mail lifecycle changes always select the release integration regression', () => {
  const release = 'scripts/release/run-release.test.sh';
  for (const path of [
    'engine/night/maintainer-health-mail.sh',
    'engine/night/maintainer-health-mail.test.sh',
    'engine/night/maintainer-health-mail-incident.test.sh',
    'engine/notify.sh',
    'engine/notify.test.sh',
  ]) {
    assert.ok(focusedTestPaths([path], new Set([path, release])).includes(release), path);
  }
});

test('maps the Product release runner to release and incident follow-up coverage', () => {
  assert.deepEqual(focusedTestPaths([
    'scripts/release/run-release.sh',
  ], new Set([
    'scripts/release/run-release.test.sh',
    'engine/night/maintainer-health-mail-incident.test.sh',
  ])), [
    'engine/night/maintainer-health-mail-incident.test.sh',
    'scripts/release/run-release.test.sh',
  ]);
});

test('maps daily performance timer files and timer registry to their checks', () => {
  assert.deepEqual(focusedTestPaths([
    'engine/systemd/pipeline-timers.list',
    '.zenoforge/systemd/pipeline-timers.list',
    'engine/systemd/zenoforge-daily-perf-report.service',
    'engine/systemd/zenoforge-daily-perf-report.timer',
    'engine/systemd/zenoforge-health-maintenance.service',
    'engine/systemd/zenoforge-health-maintenance.timer',
    'engine/systemd/zenoforge-health-mail.service',
    'engine/systemd/zenoforge-health-mail.timer',
  ], new Set(['engine/run-tick.test.sh', 'engine/night/daily-perf-report.test.sh', 'engine/night/night.test.sh'])), [
    'engine/night/daily-perf-report.test.sh',
    'engine/night/night.test.sh',
    'engine/run-tick.test.sh',
  ]);
});

test('maps daily performance script to its fake-ledger suite', () => {
  assert.deepEqual(focusedTestPaths([
    'engine/night/daily-perf-report.sh',
  ], new Set(['engine/night/daily-perf-report.test.sh'])), [
    'engine/night/daily-perf-report.test.sh',
  ]);
});

test('fails closed when a changed pipeline script lacks focused test', () => {
  assert.throws(() => focusedTestPaths([
    'engine/uncovered.sh',
  ], new Set()), /No focused test exists/);
  assert.throws(() => focusedTestPaths([
    'engine/roadmap.sh',
  ], new Set()), /No focused test exists/);
});

test('adds each sourced helper caller suite for functions changed in its diff', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-test-paths-'));
  const files = {
    'engine/lib.sh': 'admit_guarded_leaf() { printf old; }\nadmit_guarded_inner() { admit_guarded_leaf "$1"; }\nadmit_guarded() { admit_guarded_inner "$1"; }\nother_helper() { :; }\n',
    'engine/lib.test.sh': '#!/usr/bin/env bash\nsource "$SCRIPT_DIR/lib.sh"\nadmit_guarded expected\n',
    'engine/run-advisor.sh': 'source "$SCRIPT_DIR/lib.sh"\nadmit_guarded "$N"\n',
    'engine/run-advisor.test.sh': '#!/usr/bin/env bash\n',
    'engine/run-advisor-batch.sh': 'source "$SCRIPT_DIR/lib.sh"\nadmit_guarded "$n"\n',
    'engine/run-advisor-batch.test.sh': '#!/usr/bin/env bash\n',
    'engine/run-recut.sh': 'source "$SCRIPT_DIR/lib.sh"\nadmit_guarded "$N"\n',
    'engine/run-recut.test.sh': '#!/usr/bin/env bash\n',
    'engine/night/merge-lock.test.sh': '#!/usr/bin/env bash\nsource "$SCRIPT_DIR/../lib.sh"\nadmit_guarded "$N"\n',
    'engine/unrelated.sh': 'source "$SCRIPT_DIR/lib.sh"\nother_helper\n',
    'engine/unrelated.test.sh': '#!/usr/bin/env bash\n',
    'engine/filename-only.test.sh': '# lib.sh appears only in this fixture note\n',
  };

  try {
    execFileSync('git', ['init', '-q', '-b', 'main'], { cwd: root });
    execFileSync('git', ['config', 'user.name', 'fixture'], { cwd: root });
    execFileSync('git', ['config', 'user.email', 'fixture@example.invalid'], { cwd: root });
    for (const [path, content] of Object.entries(files)) {
      const fullPath = join(root, path);
      mkdirSync(dirname(fullPath), { recursive: true });
      writeFileSync(fullPath, content);
    }
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'base'], { cwd: root });
    const baseRef = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).trim();
    writeFileSync(join(root, 'engine/lib.sh'), 'admit_guarded_leaf() { printf new; }\nadmit_guarded_inner() { admit_guarded_leaf "$1"; }\nadmit_guarded() { admit_guarded_inner "$1"; }\nother_helper() { :; }\n');
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'change helper body'], { cwd: root });
    const tracked = new Set(execFileSync('git', ['ls-tree', '-r', '--name-only', 'HEAD'], {
      cwd: root,
      encoding: 'utf8',
    }).trim().split('\n'));

    const selected = focusedTestPaths(['engine/lib.sh'], tracked, {
      baseRef,
      headRef: 'HEAD',
      cwd: root,
    });
    assert.deepEqual(selected, [
      'engine/lib.test.sh',
      'engine/night/merge-lock.test.sh',
      'engine/run-advisor-batch.test.sh',
      'engine/run-advisor.test.sh',
      'engine/run-recut.test.sh',
    ]);
    assert.deepEqual(intersectingFocusedTestPaths(
      ['engine/lib.sh'],
      ['engine/lib.sh'],
      tracked,
      {
        branch: { baseRef, headRef: 'HEAD', cwd: root },
        main: { baseRef, headRef: 'HEAD', cwd: root },
      },
    ), selected);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('function selection keeps caller suite that fails when changed helper function is broken', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-test-mutation-'));
  const files = {
    'engine/lib.sh': 'check_value_locked() { [[ "$1" == expected ]]; }\ncheck_value_inner() { check_value_locked "$1"; }\ncheck_value() { check_value_inner "$1"; }\n',
    'engine/caller.sh': 'SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"\nsource "$SCRIPT_DIR/lib.sh"\ncall_helper() { check_value "$1"; }\n',
    'engine/caller.test.sh': '#!/usr/bin/env bash\nset -euo pipefail\nSCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"\nsource "$SCRIPT_DIR/caller.sh"\ncall_helper expected\n',
    'engine/land-direct-main.test.sh': '# seed repo copies lib.sh\n',
    'engine/indirect-loader.test.mjs': 'import { execFileSync } from "node:child_process";\nexecFileSync("bash", ["-c", "source engine/lib.sh; check_value expected"]);\n',
    'engine/filename-only.test.sh': '# lib.sh copied as fixture; does not call check_value\n',
  };

  try {
    execFileSync('git', ['init', '-q', '-b', 'main'], { cwd: root });
    execFileSync('git', ['config', 'user.name', 'fixture'], { cwd: root });
    execFileSync('git', ['config', 'user.email', 'fixture@example.invalid'], { cwd: root });
    for (const [path, content] of Object.entries(files)) {
      const fullPath = join(root, path);
      mkdirSync(dirname(fullPath), { recursive: true });
      writeFileSync(fullPath, content);
    }
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'base'], { cwd: root });
    const baseRef = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).trim();
    execFileSync(process.execPath, ['engine/indirect-loader.test.mjs'], { cwd: root });
    writeFileSync(join(root, 'engine/lib.sh'), 'check_value_locked() { [[ "$1" != expected ]]; }\ncheck_value_inner() { check_value_locked "$1"; }\ncheck_value() { check_value_inner "$1"; }\n');
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'mutate changed helper'], { cwd: root });

    const tracked = new Set(execFileSync('git', ['ls-tree', '-r', '--name-only', 'HEAD'], {
      cwd: root,
      encoding: 'utf8',
    }).trim().split('\n'));
    const selected = focusedTestPaths(['engine/lib.sh'], tracked, {
      baseRef,
      headRef: 'HEAD',
      cwd: root,
    });
    assert.ok(selected.includes('engine/caller.test.sh'));
    assert.ok(selected.includes('engine/indirect-loader.test.mjs'));
    assert.ok(!selected.includes('engine/filename-only.test.sh'));
    assert.throws(() => execFileSync('bash', [selected[0]], {
      cwd: root,
      stdio: 'pipe',
    }), (error) => error.status === 1);
    assert.throws(() => execFileSync(process.execPath, ['engine/indirect-loader.test.mjs'], {
      cwd: root,
      stdio: 'pipe',
    }), (error) => error.status === 1);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

function withFilenameFixture(callback) {
  const root = mkdtempSync(join(tmpdir(), 'focused-test-filenames-'));
  const files = {
    'engine/supervise-pipeline.sh': '#!/usr/bin/env bash\n',
    'engine/supervise-pipeline.test.sh': '#!/usr/bin/env bash\n',
    'engine/supervise-exceptions.test.sh': '# references supervise-pipeline.sh through a copied fixture\n',
    'engine/lib.sh': '#!/usr/bin/env bash\n',
    'engine/lib.test.sh': '#!/usr/bin/env bash\n',
    'engine/land-direct-main.test.sh': '# seed repo copies lib.sh\n',
    'engine/filename-only.test.sh': '# lib.sh is copied into a fixture\n',
    'engine/uncovered-helper.sh': '#!/usr/bin/env bash\n',
    'engine/indirect-loader.test.mjs': '// fixture loads uncovered-helper.sh\n',
    'engine/night/maintainer-health-mail.sh': 'claim_digest() { printf old; }\n',
    'engine/night/maintainer-health-mail.test.sh': 'source "$SCRIPT_DIR/maintainer-health-mail.sh"\nclaim_digest\n',
    'scripts/release/run-release.test.sh': '# fixture runs run-release.sh, which loads mail indirectly\n',
  };

  try {
    execFileSync('git', ['init', '-q', '-b', 'main'], { cwd: root });
    execFileSync('git', ['config', 'user.name', 'fixture'], { cwd: root });
    execFileSync('git', ['config', 'user.email', 'fixture@example.invalid'], { cwd: root });
    for (const [path, content] of Object.entries(files)) {
      const fullPath = join(root, path);
      mkdirSync(dirname(fullPath), { recursive: true });
      writeFileSync(fullPath, content);
    }
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'base'], { cwd: root });
    const tracked = new Set(execFileSync('git', ['ls-tree', '-r', '--name-only', 'HEAD'], {
      cwd: root,
      encoding: 'utf8',
    }).trim().split('\n'));
    callback({
      root,
      tracked,
      refs: { baseRef: 'HEAD', headRef: 'HEAD', cwd: root },
    });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

test('maps filename-referencing suite for indirect supervise-pipeline fixture', () => {
  withFilenameFixture(({ tracked, refs }) => {
    const selected = focusedTestPaths(['engine/supervise-pipeline.sh'], tracked, refs);
    assert.ok(selected.includes('engine/supervise-exceptions.test.sh'));
  });
});

test('shared JSON default mutations select referencing shell and Node fixtures', () => {
  withFilenameFixture(({ root, tracked }) => {
    const policy = 'engine/model-policy.default.json';
    const shellSuite = 'engine/policy-copy.test.sh';
    const nodeSuite = 'engine/policy-read.test.mjs';
    writeFileSync(join(root, policy), '{"enabled":true}\n');
    writeFileSync(join(root, shellSuite), '# fixture copies model-policy.default.json\n');
    writeFileSync(join(root, nodeSuite), 'import assert from "node:assert/strict";\nimport { readFileSync } from "node:fs";\nassert.equal(JSON.parse(readFileSync("engine/model-policy.default.json", "utf8")).enabled, true);\n');
    for (const path of [policy, shellSuite, nodeSuite]) tracked.add(path);
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'default policy fixture'], { cwd: root });
    const baseRef = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).trim();
    execFileSync(process.execPath, [nodeSuite], { cwd: root });
    writeFileSync(join(root, policy), '{"enabled":false}\n');
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'mutate shared default'], { cwd: root });
    const selected = focusedTestPaths([policy], tracked, { baseRef, headRef: 'HEAD', cwd: root });
    assert.deepEqual(selected, [shellSuite, nodeSuite]);
    assert.throws(() => execFileSync(process.execPath, [nodeSuite], { cwd: root, stdio: 'pipe' }),
      (error) => error.status === 1);
  });
});

test('function caller selection retains the indirect release mail regression', () => {
  withFilenameFixture(({ root, tracked }) => {
    const baseRef = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).trim();
    writeFileSync(join(root, 'engine/night/maintainer-health-mail.sh'), 'claim_digest() { printf new; }\n');
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'change digest helper'], { cwd: root });
    const selected = focusedTestPaths(['engine/night/maintainer-health-mail.sh'], tracked, {
      baseRef, headRef: 'HEAD', cwd: root,
    });
    assert.ok(selected.includes('engine/night/maintainer-health-mail.test.sh'));
    assert.ok(selected.includes('scripts/release/run-release.test.sh'));
  });
});

test('maps filename-referencing suite for lib.sh seed repo fixture', () => {
  withFilenameFixture(({ tracked, refs }) => {
    const selected = focusedTestPaths(['engine/lib.sh'], tracked, refs);
    assert.ok(selected.includes('engine/land-direct-main.test.sh'));
  });
});

test('uses filename-referencing suites when script has no mapped or same-named test', () => {
  withFilenameFixture(({ tracked, refs }) => {
    assert.deepEqual(focusedTestPaths(['engine/uncovered-helper.sh'], tracked, refs), [
      'engine/indirect-loader.test.mjs',
    ]);
  });
});

test('maps the extensionless sandbox runner to the dispatch regression', () => {
  const suite = 'engine/dispatch-codex.test.sh';
  assert.ok(focusedTestPaths(['engine/bin/agent-sandbox-run'], new Set([suite]), { mappingRef: 'HEAD' }).includes(suite));
});

test('falls back to filename selection outside a function and after shell parse failure', () => {
  withFilenameFixture(({ root, tracked }) => {
    const baseRef = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).trim();
    writeFileSync(join(root, 'engine/lib.sh'), '#!/usr/bin/env bash\nLIB_MODE=changed\n');
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'change top-level setting'], { cwd: root });
    let selected = focusedTestPaths(['engine/lib.sh'], tracked, {
      baseRef,
      headRef: 'HEAD',
      cwd: root,
    });
    assert.ok(selected.includes('engine/land-direct-main.test.sh'));
    assert.ok(selected.includes('engine/filename-only.test.sh'));

    const nextBaseRef = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).trim();
    writeFileSync(join(root, 'engine/lib.sh'), '#!/usr/bin/env bash\nfunction broken() {\n');
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'leave parse error'], { cwd: root });
    selected = focusedTestPaths(['engine/lib.sh'], tracked, {
      baseRef: nextBaseRef,
      headRef: 'HEAD',
      cwd: root,
    });
    assert.ok(selected.includes('engine/land-direct-main.test.sh'));
    assert.ok(selected.includes('engine/filename-only.test.sh'));
  });
});

function withReferenceFixture(callback) {
  const root = mkdtempSync(join(tmpdir(), 'focused-test-references-'));
  const files = {
    // #4543 shape: a suite reads a workflow file by full path.
    '.github/workflows/ci.yml': 'jobs: {}\n',
    'engine/ci-lane.test.mjs': '// pins runner lanes from .github/workflows/ci.yml\n',
    // #4599 shape: a lint registry anchors lib.sh, and only its own suite follows.
    'engine/lib.sh': '#!/usr/bin/env bash\n',
    'engine/lesson-lints.mjs': 'const lib = "engine/lib.sh";\n',
    'engine/lesson-lints.test.mjs': 'import { lessonLints } from "./lesson-lints.mjs";\n',
    'engine/policy-reader.test.sh': '# greps engine/lesson-lints.mjs for its anchors\n',
    'engine/night/queue.sh': '#!/usr/bin/env bash\n',
    'engine/queue-consumer.test.sh': '# fixture copies night/queue.sh\n',
  };
  try {
    execFileSync('git', ['init', '-q', '-b', 'main'], { cwd: root });
    execFileSync('git', ['config', 'user.name', 'fixture'], { cwd: root });
    execFileSync('git', ['config', 'user.email', 'fixture@example.invalid'], { cwd: root });
    for (const [path, content] of Object.entries(files)) {
      const fullPath = join(root, path);
      mkdirSync(dirname(fullPath), { recursive: true });
      writeFileSync(fullPath, content);
    }
    execFileSync('git', ['add', '.'], { cwd: root });
    execFileSync('git', ['commit', '-qm', 'base'], { cwd: root });
    callback({
      root,
      files,
      tracked: new Set(Object.keys(files)),
      commit: (message) => {
        execFileSync('git', ['add', '.'], { cwd: root });
        execFileSync('git', ['commit', '-qm', message], { cwd: root });
        return execFileSync('git', ['rev-parse', 'HEAD~1'], { cwd: root, encoding: 'utf8' }).trim();
      },
    });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

test('a changed file referenced by path selects the referencing suite', () => {
  withReferenceFixture(({ root, tracked, commit }) => {
    writeFileSync(join(root, '.github/workflows/ci.yml'), 'jobs: {ci: {}}\n');
    const baseRef = commit('change workflow lanes');
    for (const refs of [{ baseRef, headRef: 'HEAD', cwd: root }, { cwd: root }]) {
      assert.deepEqual(focusedTestPaths(['.github/workflows/ci.yml'], tracked, refs), [
        'engine/ci-lane.test.mjs',
      ]);
    }
  });
});

test('a deleted file referenced by filename keeps the referencing suite selected', () => {
  withReferenceFixture(({ root, tracked, commit }) => {
    rmSync(join(root, 'engine/night/queue.sh'));
    const baseRef = commit('retire the night queue');
    assert.deepEqual(focusedTestPaths(['engine/night/queue.sh'], tracked, {
      baseRef,
      headRef: 'HEAD',
      cwd: root,
    }), ['engine/queue-consumer.test.sh']);
  });
});

test('a script anchoring a changed file carries its own suite, not every naming test', () => {
  withReferenceFixture(({ root, tracked, commit }) => {
    writeFileSync(join(root, 'engine/lib.sh'), '#!/usr/bin/env bash\nLIB_MODE=changed\n');
    const baseRef = commit('change lib.sh');
    for (const refs of [{ baseRef, headRef: 'HEAD', cwd: root }, { cwd: root }]) {
      const selected = focusedTestPaths(['engine/lib.sh'], tracked, refs);
      assert.deepEqual(selected, ['engine/lesson-lints.test.mjs']);
    }
  });
});

test('focused suites run last-failed first, then fastest first, with unknown suites at the median', () => {
  const records = {
    'engine/slow.test.sh': { duration_ms: 300000, status: 'pass' },
    'engine/fast.test.sh': { duration_ms: 6000, status: 'pass' },
    'engine/mid.test.sh': { duration_ms: 60000, status: 'pass' },
    'engine/red.test.sh': { duration_ms: 900000, status: 'fail' },
    'engine/timed-out.test.sh': { duration_ms: 120000, status: 'timeout' },
  };
  const paths = [
    'engine/slow.test.sh',
    'engine/unknown.test.sh',
    'engine/fast.test.sh',
    'engine/mid.test.sh',
    'engine/timed-out.test.sh',
    'engine/red.test.sh',
  ];
  assert.deepEqual(orderFocusedTestPaths(paths, records), [
    'engine/timed-out.test.sh',
    'engine/red.test.sh',
    'engine/fast.test.sh',
    'engine/mid.test.sh',
    'engine/unknown.test.sh',
    'engine/slow.test.sh',
  ]);
  assert.deepEqual(orderFocusedTestPaths(paths, {}), [...paths].sort(), 'no records keeps a deterministic order');
  assert.deepEqual(orderFocusedTestPaths(['engine/fast.test.sh', 'engine/fast.test.sh'], records),
    ['engine/fast.test.sh', 'engine/fast.test.sh'], 'ordering never drops a listed run');
});

test('leaves changed package vitest files to their package gate', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-vitest-'));
  try {
    const vitest = 'packages/example-runtime/tests/a.test.mjs';
    const nodeTest = 'packages/example-service/tests/b.test.mjs';
    for (const [path, text] of [[vitest, "import { test } from 'vitest';\n"], [nodeTest, "import test from 'node:test';\n"]]) {
      mkdirSync(dirname(join(root, path)), { recursive: true });
      writeFileSync(join(root, path), text);
    }
    assert.deepEqual(focusedTestPaths([vitest, nodeTest], new Set([vitest, nodeTest]), { cwd: root }), [nodeTest]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('source changes select ratchets and vendored source selects only the suppression ratchet', () => {
  const ratchet = 'engine/size-ratchet.test.sh', suppression = 'engine/suppression-ratchet.test.sh';
  const tracked = new Set([ratchet, suppression, 'engine/issue-pipeline.test.sh', 'engine/new-helper.test.mjs']);
  for (const path of ['engine/issue-pipeline.sh', 'engine/new-helper.mjs', 'engine/source-comments.mjs', 'tools/size-ratchet.sh', 'tools/size-baseline.txt', 'tools/suppression-ratchet.mjs', 'tools/source-comments.mjs', 'tools/suppression-baseline.txt', 'tools/suppression-exceptions.json', 'cli/new-helper.py', 'engine/new-helper.bash']) {
    assert.ok(focusedTestPaths([path], tracked).includes(suppression) && ((path.startsWith('cli/') || path === 'tools/suppression-baseline.txt' || path === 'tools/suppression-exceptions.json') ? !focusedTestPaths([path], tracked).includes(ratchet) : focusedTestPaths([path], tracked).includes(ratchet)), path);
  }
  for (const path of ['engine/issue-pipeline.test.sh', 'engine/vendor/unlisted-vendored.sh', 'engine/vendor/unlisted-vendored.bash', 'engine/notes.md']) {
    assert.ok(path.includes('/vendor/') ? !focusedTestPaths([path], tracked).includes(ratchet) && focusedTestPaths([path], tracked).includes(suppression) : !focusedTestPaths([path], tracked).includes(ratchet) && !focusedTestPaths([path], tracked).includes(suppression), path);
  }
});

test('a changed engine shell test or the extract baseline selects the source-extract ratchet', () => {
  const ratchet = 'engine/source-extract-ratchet.test.sh';
  const tracked = new Set([ratchet, 'engine/mac-autopilot/scheduler-gates.test.sh']);
  for (const path of ['engine/mac-autopilot/scheduler-gates.test.sh', 'engine/source-extract-baseline.txt']) {
    assert.ok(focusedTestPaths([path], tracked).includes(ratchet), path);
  }
  assert.ok(!focusedTestPaths(['engine/notes.md'], tracked).includes(ratchet));
});

test('a changed scheduler or lib shell file or the call baseline selects the agent-lib call ratchet', () => {
  const ratchet = 'engine/agent-lib-call-ratchet.test.sh';
  const tracked = new Set([ratchet]);
  for (const path of ['engine/mac-autopilot/scheduler.d/recut-reopen.sh', 'engine/agent-lib-call-baseline.txt']) {
    assert.ok(focusedTestPaths([path], tracked).includes(ratchet), path);
  }
  assert.ok(!focusedTestPaths(['engine/notes.md'], tracked).includes(ratchet));
});

test('a changed sourced fixture maps to the tests that source it, never to itself', () => {
  const repo = mkdtempSync(join(tmpdir(), 'focused-fixture-'));
  const fixture = 'engine/mac-autopilot/test-scheduler-gates-fixture.sh';
  const script = 'engine/mac-autopilot/scheduler.sh';
  try {
    const git = (...args) => execFileSync('git', ['-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@t', ...args], { encoding: 'utf8' });
    mkdirSync(join(repo, 'engine/mac-autopilot'), { recursive: true });
    // The fixture names scheduler.sh, which is how a change to that script reached the fixture before.
    const base = {
      [fixture]: 'ci_tick_reset() { CI_RUN_JOBS_CACHE=(); }\n# Stubs the gates scheduler.sh sources.\n',
      'engine/mac-autopilot/scheduler-gates.test.sh': 'source "$(dirname -- "${BASH_SOURCE[0]}")/test-scheduler-gates-fixture.sh"\nci_tick_reset\n',
      [script]: 'echo sched\n',
      'engine/mac-autopilot/scheduler.test.sh': 'echo sched-test\n',
    };
    for (const [path, text] of Object.entries(base)) writeFileSync(join(repo, path), text);
    git('init', '-q');
    git('add', '.');
    git('commit', '-q', '-m', 'base');
    writeFileSync(join(repo, fixture), base[fixture].replace('CI_RUN_JOBS_CACHE=();', 'CI_RUN_JOBS_CACHE=(); CI_ADMISSION_CANCELLED=();'));
    writeFileSync(join(repo, script), 'echo sched v2\n');
    git('commit', '-q', '-am', 'change');
    const tracked = new Set(git('ls-files').trim().split('\n'));
    assert.deepEqual(focusedTestPaths([fixture, script], tracked, { baseRef: 'HEAD~1', headRef: 'HEAD', cwd: repo }), [
      'engine/mac-autopilot/scheduler-gates.test.sh',
      'engine/mac-autopilot/scheduler.test.sh',
    ]);
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});

test('a scheduler core change selects all eight scheduler partitions', () => {
  const schedulerTest = 'engine/mac-autopilot/scheduler.test.sh';
  const parts = Array.from({ length: 7 }, (_, index) => `engine/mac-autopilot/scheduler-part-${index + 1}.test.sh`);
  const suites = [schedulerTest, ...parts];
  assert.deepEqual(
    focusedTestPaths(['engine/mac-autopilot/scheduler.d/core.sh'], new Set(suites)),
    [...suites].sort(),
  );
});

test('a scheduler-gates suite selection includes all forty-three gate partitions', () => {
  const schedulerTest = 'engine/mac-autopilot/scheduler-gates.test.sh';
  const parts = Array.from({ length: 43 }, (_, index) => `engine/mac-autopilot/scheduler-gates-part-${index + 1}.test.sh`);
  const suites = [schedulerTest, ...parts];
  assert.deepEqual(focusedTestPaths([schedulerTest], new Set(suites)), [...suites].sort());
});

test('a test-*.sh suite under a configured pipeline root is still selected', () => {
  const repo = mkdtempSync(join(tmpdir(), 'focused-suite-root-'));
  const suite = 'project-tests/test-advisor-convergence.sh';
  try {
    writeFileSync(join(process.env.ZF_CONFIG_ROOT, 'ci.json'), JSON.stringify({ pipeline_suite_roots: ['project-tests'] }));
    mkdirSync(join(repo, 'project-tests'), { recursive: true });
    writeFileSync(join(repo, suite), 'source project-tests/advisor-helper.sh\n');
    assert.deepEqual(focusedTestPaths(['project-tests/advisor-helper.sh'], new Set([suite]), { cwd: repo }), [suite]);
  } finally {
    rmSync(join(process.env.ZF_CONFIG_ROOT, 'ci.json'), { force: true });
    rmSync(repo, { recursive: true, force: true });
  }
});

// 11-19: #1281 grew engine/prompts/implement-contract.md past its byte budget in run-triage-batch.test.sh; no focused run picked that suite and main went red.
test('a stage prompt change runs the prompt byte-budget suite', () => {
  const tracked = new Set(['engine/run-triage-batch.test.sh', 'engine/run-recut.test.sh']);
  assert.deepEqual(focusedTestPaths(['engine/prompts/implement-contract.md'], tracked), ['engine/run-triage-batch.test.sh']);
  assert.deepEqual(focusedTestPaths(['engine/prompts/byte-budgets.tsv'], tracked), ['engine/run-triage-batch.test.sh']);
  assert.deepEqual(focusedTestPaths(['engine/prompts/recut.md'], tracked).sort(), ['engine/run-recut.test.sh', 'engine/run-triage-batch.test.sh']);
});

test('maps acceptance-criteria coverage and its worker contract to the self-check regression', () => {
  const coverageSuite = 'engine/mac-autopilot/incident-report-self-check.test.sh';
  assert.deepEqual(
    focusedTestPaths(['engine/mac-autopilot/scheduler.d/acceptance-criteria-coverage.py'], new Set([coverageSuite])),
    [coverageSuite],
  );
  const reportGateSuites = [coverageSuite, 'engine/mac-autopilot/incident-prior-art-gate.test.sh', 'engine/mac-autopilot/self-check-main-sync.test.sh'].sort();
  assert.deepEqual(
    focusedTestPaths(['engine/mac-autopilot/scheduler.d/review-rules.sh'], new Set(reportGateSuites)),
    reportGateSuites,
  );
  const promptSuites = [coverageSuite, 'engine/run-triage-batch.test.sh'].sort();
  assert.deepEqual(
    focusedTestPaths(['engine/prompts/implement-contract.md'], new Set(promptSuites)),
    promptSuites,
  );
  const intakeSuites = [
    'engine/mac-autopilot/intake-existing-walk.test.sh',
    'engine/mac-autopilot/intake-handoff-skip.test.sh',
    'engine/mac-autopilot/intake-task-untrusted.test.sh',
    'engine/mac-autopilot/scheduler.d/footprint-convoy.test.sh',
    'engine/mac-autopilot/scheduler.d/recut-reopen.test.sh',
  ].sort();
  assert.deepEqual(
    focusedTestPaths(['engine/mac-autopilot/scheduler.d/intake.sh'], new Set(intakeSuites)),
    intakeSuites,
  );
});

test('the RELATED_TESTS literal does not grow: new rows go to engine/related-tests.d', () => {
  const source = readFileSync(new URL('./focused-test-paths.mjs', import.meta.url), 'utf8');
  const literal = source.slice(source.indexOf('export const RELATED_TESTS = '), source.indexOf('].map(([key, tests]) => [packPath(key), tests.map(packPath)])), packPath);'));
  const rows = literal.split('\n').filter((line) => line.startsWith("  ['")).length;
  assert.ok(rows <= 191, `RELATED_TESTS literal has ${rows} rows (cap 191): add new rows as engine/related-tests.d/<name>.json`);
});

test('related-tests.d fragments add rows and extend existing keys', () => {
  const dir = mkdtempSync(join(tmpdir(), 'related-fragments-'));
  try {
    for (const file of ['focused-test-paths.mjs', 'pack-dir.mjs', 'related-tests-dir.mjs', 'repo-wide-audit-tests.json']) copyFileSync(new URL(`./${file}`, import.meta.url), join(dir, file));
    mkdirSync(join(dir, 'related-tests.d'));
    writeFileSync(join(dir, 'related-tests.d', 'a.json'), JSON.stringify({ 'engine/new-a.sh': ['engine/new-a.test.sh'], 'engine/lib.sh': ['engine/extra.test.sh'] }));
    writeFileSync(join(dir, 'related-tests.d', 'b.json'), JSON.stringify({ 'engine/new-b.sh': ['engine/new-b.test.sh'] }));
    const out = execFileSync(process.execPath, ['--input-type=module', '-e',
      `const m = await import(${JSON.stringify(join(dir, 'focused-test-paths.mjs'))}); console.log(JSON.stringify(['engine/new-a.sh', 'engine/new-b.sh', 'engine/lib.sh'].map((k) => m.RELATED_TESTS.get(k))));`],
    { encoding: 'utf8', env: { ...process.env, ZF_PACK_REL: 'engine' } });
    const [a, b, lib] = JSON.parse(out);
    assert.deepEqual(a, ['engine/new-a.test.sh']);
    assert.deepEqual(b, ['engine/new-b.test.sh']);
    assert.ok(lib.includes('engine/extra.test.sh') && lib.includes('engine/main-release-ready-cache.test.sh'), 'a fragment replaced an existing key instead of extending it');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('maps the GitHub budget health collector to its focused test', () => {
  const suite = 'engine/gh-budget.test.sh';
  assert.deepEqual(focusedTestPaths(['engine/mac-autopilot/gh_budget_health.py'], new Set([suite])), [suite]);
});

test('maps the GitHub budget sampler entrypoint to its focused test', () => {
  const suite = 'engine/gh-budget.test.sh';
  assert.deepEqual(focusedTestPaths(['engine/mac-autopilot/gh-budget-sampler.sh'], new Set([suite])), [suite]);
});

test('two parallel row appends to docs/enforced-rules.md and two fragments merge without a conflict', () => {
  const repo = mkdtempSync(join(tmpdir(), 'registry-union-'));
  const git = (...args) => execFileSync('git', ['-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@e.invalid', ...args], { encoding: 'utf8' });
  try {
    git('init', '-q', '-b', 'main');
    copyFileSync(new URL('../.gitattributes', import.meta.url), join(repo, '.gitattributes'));
    mkdirSync(join(repo, 'docs')); mkdirSync(join(repo, 'engine', 'related-tests.d'), { recursive: true });
    writeFileSync(join(repo, 'docs', 'enforced-rules.md'), '| Rule | Enforcer |\n|---|---|\n| base | x |\n');
    git('add', '-A'); git('commit', '-qm', 'base');
    execFileSync('bash', [fileURLToPath(new URL('../tools/configure-enforced-rules-merge.sh', import.meta.url)), repo]);
    for (const side of ['a', 'b']) {
      git('switch', '-q', '-c', side, 'main');
      mkdirSync(join(repo, 'engine', 'related-tests.d'), { recursive: true });
      writeFileSync(join(repo, 'docs', 'enforced-rules.md'), `| Rule | Enforcer |\n|---|---|\n| base | x |\n| rule ${side} | y |\n`);
      writeFileSync(join(repo, 'engine', 'related-tests.d', `${side}.json`), `{"engine/${side}.sh": ["engine/${side}.test.sh"]}\n`);
      git('add', '-A'); git('commit', '-qm', side);
    }
    git('switch', '-q', 'a');
    git('rebase', '-q', 'b'); // quick-land replays a land onto a moved main the same way
    const rules = readFileSync(join(repo, 'docs', 'enforced-rules.md'), 'utf8');
    assert.ok(rules.includes('| rule a | y |') && rules.includes('| rule b | y |'), rules);
  } finally { rmSync(repo, { recursive: true, force: true }); }
});
const fixtureSource = 'packages/widgets/src/render.ts';
const fixtureSuite = 'scripts/bundle/build.test.sh';
const fixtureOwner = 'scripts/bundle/build.sh';
const fixtureMap = '.zenoforge/state/focused-test-map.json';

function withBundleFixture(run, extra = {}) {
  withReferenceFixture(({ root, commit }) => {
    const git = (...args) => execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim();
    const write = (path, value) => {
      mkdirSync(dirname(join(root, path)), { recursive: true });
      writeFileSync(join(root, path), value);
    };
    const select = (base, head = git('rev-parse', 'HEAD')) => execFileSync(process.execPath, [
      fileURLToPath(new URL('./focused-test-paths.mjs', import.meta.url)), '--range', base, head,
    ], {
      cwd: root, encoding: 'utf8',
      env: { ...process.env, ZF_CONFIG_ROOT: join(root, '.zenoforge'), ZF_REPO_DIR: root },
    }).trim().split('\n').filter(Boolean);
    write(fixtureSource, 'export const text = "before";\n');
    write(fixtureSuite, 'printf "mock" > "$tmp/render.ts"\n');
    write('scripts/output/check.test.sh', 'node render.ts\n');
    write(fixtureOwner, 'printf "fixture" > "$tmp/render.ts"\n');
    const rule = {
      blob: git('hash-object', fixtureSuite),
      sources: { [fixtureSource]: { [fixtureOwner]: git('hash-object', fixtureOwner) } },
    };
    write(fixtureMap, JSON.stringify({ fixture_references: { [fixtureSuite]: rule }, ...extra }));
    commit('declare the bundle fixture');
    write(fixtureSource, 'export const text = "after";\n');
    const base = commit('modify the renderer');
    run({ root, git, write, commit, select, base, rule });
  });
}

test('a stable fixture declaration filters only its own filename hint', () => {
  withBundleFixture(({ select, base }) => {
    assert.deepEqual(select(base), ['scripts/output/check.test.sh']);
  });
});

test('undeclared consumers still select their registered suite even in the fixture directory', () => {
  for (const owner of ['scripts/watch.mjs', 'scripts/bundle/watch.mjs']) {
    withBundleFixture(({ select, write, commit }) => {
      write(owner, "readFileSync('packages/widgets/src/render.ts');\n");
      commit('register the consumer');
      write(fixtureSource, 'export const text = "last";\n');
      const previous = commit('change the renderer again');
      assert.ok(select(previous).includes(fixtureSuite));
    }, { related_tests: { [owner]: [fixtureSuite] } });
  }
});

test('an earlier change to the fixture or its owner invalidates the declaration', () => {
  for (const path of [fixtureOwner, fixtureSuite]) {
    withBundleFixture(({ select, write, commit }) => {
      write(path, 'cat packages/widgets/src/render.ts\n');
      commit('read the real renderer');
      write(fixtureSource, 'export const text = "last";\n');
      const previous = commit('change the renderer again');
      assert.ok(select(previous).includes(fixtureSuite));
    });
  }
});

test('registered dependencies still select a suite that mentions a fixture', () => {
  withBundleFixture(({ select, base }) => {
    assert.ok(select(base).includes(fixtureSuite));
  }, { related_tests: { [fixtureSource]: [fixtureSuite] } });
});

test('an unavailable declaration or range preserves the filename selection', () => {
  withBundleFixture(({ select, base, git, write, commit }) => {
    assert.ok(select(git('rev-parse', base + '^')).includes(fixtureSuite));
    assert.ok(select('HEAD^').includes(fixtureSuite));
    const head = git('rev-parse', 'HEAD');
    write('other.ts', 'export {};\n');
    commit('move beyond the range');
    assert.ok(select(base, head).includes(fixtureSuite));
  });
  for (const rule of [undefined, { [fixtureSuite]: ['packages/*/src/render.ts'] }]) {
    withBundleFixture(({ select, base }) => {
      assert.ok(select(base).includes(fixtureSuite));
    }, { fixture_references: rule });
  }
});

test('a changed script, suite or selection config keeps the whole suite', () => {
  for (const path of ['scripts/bundle/build.sh', fixtureSuite, '.zenoforge/ci.json']) {
    withBundleFixture(({ select, base, write, commit }) => {
      write(path, '{}\n');
      commit('change the bundle or its selection');
      assert.ok(select(base).includes(fixtureSuite), path);
    });
  }
});

test('a rename or a different source with the same basename keeps the suite', () => {
  withBundleFixture(({ select, base, git, write, commit }) => {
    write('packages/catalog/render.ts', 'export {};\n');
    commit('add a second renderer');
    assert.ok(select(base).includes(fixtureSuite));
    git('mv', fixtureSource, 'packages/widgets/src/new.ts');
    const before = commit('rename the original renderer');
    assert.ok(select(before).includes(fixtureSuite));
  });
});

test('a candidate cannot activate a fixture declaration for its own change', () => {
  withBundleFixture(({ write, commit, select, rule }) => {
    write(fixtureMap, JSON.stringify({ fixture_references: { [fixtureSuite]: rule } }));
    write(fixtureSource, 'export const text = "candidate";\n');
    const before = commit('request a new fixture rule');
    assert.ok(select(before).includes(fixtureSuite));
  }, { fixture_references: undefined });
});

test('unreadable fixture evidence preserves the filename selection', () => {
  withBundleFixture(({ root, git, select, base }) => {
    const blob = git('rev-parse', base + ':' + fixtureMap);
    rmSync(join(root, '.git', 'objects', blob.slice(0, 2), blob.slice(2)));
    assert.ok(select(base).includes(fixtureSuite));
  });
});
