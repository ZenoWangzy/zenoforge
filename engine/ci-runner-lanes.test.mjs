import assert from 'node:assert/strict';
import test from 'node:test';

import { ciTargetConfig } from './ci-target-config.mjs';
import { validateRunnerLanes, workflowSelectors } from './ci-runner-lanes.mjs';

const runner = (...labels) => ({
  status: 'online',
  labels: labels.map(name => ({ name })),
});

test('validates target runner and suites lanes and reports their config sources', () => {
  const targetConfig = ciTargetConfig({
    ZF_CI_RUNNER_PREFIX: 'target-ci',
    ZF_CI_RUNNER_USER: 'build-runner',
    ZF_CI_SUITES_LANE: 'configured-suites',
  });
  const lane = targetConfig.suitesLane;
  const runners = [
    ...Array.from({ length: 5 }, () => runner('target-ci-main')),
    runner('target-ci-postsubmit'),
    ...Array.from({ length: 3 }, () => runner(lane)),
  ];
  const workflows = [{ jobs: {
    main: { 'runs-on': ['target-ci-main'] },
    suite: { 'runs-on': [lane] },
  } }];

  const result = validateRunnerLanes(runners, workflows, '', targetConfig);

  assert.deepEqual(result, [
    { job: 'main', lane: 'target-ci-main', minimum: 5, online: 5, source: 'CI_RUNNER_PREFIX' },
    { job: 'suite', lane, minimum: 3, online: 3, source: 'CI_SUITES_LANE' },
  ]);
});

test('parses scalar and block selectors and includes their jobs in lane counts', () => {
  const targetConfig = ciTargetConfig({
    ZF_CI_RUNNER_PREFIX: 'target-ci',
    ZF_CI_RUNNER_USER: 'build-runner',
    ZF_CI_SUITES_LANE: 'configured-suites',
  });
  const workflow = workflowSelectors([
    'jobs:',
    '# runner jobs',
    '  scalar:',
    '    runs-on: target-ci-main # scalar selector',
    '  block:',
    '    runs-on:',
    '      - self-hosted # required host label',
    '      - target-ci-main # configured runner lane',
    '  inline:',
    '    runs-on: [self-hosted, target-ci-main] # inline selector',
  ].join('\n'));
  const runners = [
    ...Array.from({ length: 5 }, () => runner('self-hosted', 'target-ci-main')),
    runner('target-ci-postsubmit'),
  ];

  assert.deepEqual(workflow.jobs.block, workflow.jobs.inline);
  assert.deepEqual(workflow.jobs.scalar, { 'runs-on': ['target-ci-main'] });
  assert.deepEqual(validateRunnerLanes(runners, [workflow], '', targetConfig), [
    { job: 'scalar', lane: 'target-ci-main', minimum: 5, online: 5, source: 'CI_RUNNER_PREFIX' },
    { job: 'block', lane: 'target-ci-main', minimum: 5, online: 5, source: 'CI_RUNNER_PREFIX' },
    { job: 'inline', lane: 'target-ci-main', minimum: 5, online: 5, source: 'CI_RUNNER_PREFIX' },
  ]);
});

test('fails closed with the job name for an unresolved dynamic selector', () => {
  const targetConfig = ciTargetConfig({
    ZF_CI_RUNNER_PREFIX: 'target-ci',
    ZF_CI_RUNNER_USER: 'build-runner',
    ZF_CI_SUITES_LANE: 'configured-suites',
  });
  const workflow = workflowSelectors([
    'jobs:',
    '  matrix-runner:',
    '    runs-on: ${{ matrix.runner }}',
  ].join('\n'));
  const runners = [
    ...Array.from({ length: 5 }, () => runner('target-ci-main')),
    runner('target-ci-postsubmit'),
  ];

  assert.throws(
    () => validateRunnerLanes(runners, [workflow], '', targetConfig),
    /matrix-runner: unresolved runs-on/,
  );
});
