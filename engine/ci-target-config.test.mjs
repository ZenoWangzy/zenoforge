import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

import { ciTargetConfig } from './ci-target-config.mjs';

const configScript = fileURLToPath(new URL('./ci-target-config.mjs', import.meta.url));

test('resolves CI identity from target config environment aliases', (t) => {
  const configRoot = mkdtempSync(join(tmpdir(), 'zf-ci-target-config-'));
  t.after(() => rmSync(configRoot, { recursive: true, force: true }));
  writeFileSync(join(configRoot, 'config.json'), JSON.stringify({ env_prefix: 'TARGET_' }));

  assert.deepEqual(ciTargetConfig({
    ZF_CONFIG_ROOT: configRoot,
    TARGET_CI_RUNNER_USER: 'build-runner',
    TARGET_CI_SUITES_LANE: 'build-suites',
  }), {
    runnerUser: 'build-runner',
    suitesLane: 'build-suites',
  });
});

test('uses the shipped CI identity defaults without target overrides', () => {
  assert.deepEqual(ciTargetConfig({}), {
    runnerUser: 'vecta-ci',
    suitesLane: 'vecta-suites',
  });
});

test('CLI gets target values and rejects unknown keys', (t) => {
  const configRoot = mkdtempSync(join(tmpdir(), 'zf-ci-target-cli-'));
  t.after(() => rmSync(configRoot, { recursive: true, force: true }));
  writeFileSync(join(configRoot, 'config.json'), '{}');
  const env = { PATH: process.env.PATH, ZF_CONFIG_ROOT: configRoot };
  const run = (key, environment = env) => spawnSync(process.execPath, [configScript, '--get', key], {
    encoding: 'utf8',
    env: environment,
  });

  const configured = run('suitesLane', { ...env, ZF_CI_SUITES_LANE: 'lane-x' });
  assert.equal(configured.status, 0);
  assert.equal(configured.stdout, 'lane-x\n');

  const defaulted = run('suitesLane');
  assert.equal(defaulted.status, 0);
  assert.equal(defaulted.stdout, 'vecta-suites\n');

  assert.ok(run('unknown').status > 0);
});
