import assert from 'node:assert/strict';
import test from 'node:test';

import { ciTargetConfig } from './ci-target-config.mjs';
import { validateRunnerLanes } from './ci-runner-lanes.mjs';

const runner = (...labels) => ({
  status: 'online',
  labels: labels.map(name => ({ name })),
});

test('validates target runner and suites lanes and reports their config sources', () => {
  const targetConfig = ciTargetConfig({
    ZF_CI_RUNNER_PREFIX: 'target-ci',
    ZF_CI_RUNNER_USER: 'target-runner',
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
