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
    TARGET_CI_RUNNER_PREFIX: 'build-ci',
    TARGET_CI_RUNNER_USER: 'build-runner',
    TARGET_CI_SUITES_LANE: 'build-suites',
  }), {
    runnerPrefix: 'build-ci',
    runnerUser: 'build-runner',
    suitesLane: 'build-suites',
  });
});

test('uses configured values for the default target', () => {
  assert.deepEqual(ciTargetConfig({
    ZF_CI_RUNNER_PREFIX: 'cihost-ci',
    ZF_CI_RUNNER_USER: 'build-runner',
    ZF_CI_SUITES_LANE: 'vecta-suites',
  }), {
    runnerPrefix: 'cihost-ci',
    runnerUser: 'build-runner',
    suitesLane: 'vecta-suites',
  });
});

test('requires target lane configuration instead of product lane defaults', () => {
  assert.throws(() => ciTargetConfig({
    ZF_CI_RUNNER_PREFIX: 'build-ci',
    ZF_CI_RUNNER_USER: 'build-runner',
  }), error => error instanceof Error && /CI_SUITES_LANE/.test(error.message) && !/vecta-suites/.test(error.message));

  assert.throws(() => ciTargetConfig({
    ZF_CI_SUITES_LANE: 'build-suites',
    ZF_CI_RUNNER_USER: 'build-runner',
  }), error => error instanceof Error && /CI_RUNNER_PREFIX/.test(error.message) && !/cihost-ci/.test(error.message));
});

test('uses the legacy runner user default when target configuration omits it', () => {
  assert.deepEqual(ciTargetConfig({
    ZF_CI_RUNNER_PREFIX: 'build-ci',
    ZF_CI_SUITES_LANE: 'build-suites',
  }), {
    runnerPrefix: 'build-ci',
    runnerUser: 'vecta-ci',
    suitesLane: 'build-suites',
  });
});

test('CLI gets target values and rejects unknown keys', (t) => {
  const configRoot = mkdtempSync(join(tmpdir(), 'zf-ci-target-cli-'));
  t.after(() => rmSync(configRoot, { recursive: true, force: true }));
  writeFileSync(join(configRoot, 'config.json'), '{}');
  const env = {
    PATH: process.env.PATH,
    ZF_CONFIG_ROOT: configRoot,
    ZF_CI_RUNNER_PREFIX: 'cihost-ci',
    ZF_CI_RUNNER_USER: 'build-runner',
    ZF_CI_SUITES_LANE: 'vecta-suites',
  };
  const run = (key, environment = env) => spawnSync(process.execPath, [configScript, '--get', key], {
    encoding: 'utf8',
    env: environment,
  });

  const configured = run('suitesLane', { ...env, ZF_CI_SUITES_LANE: 'lane-x' });
  assert.equal(configured.status, 0);
  assert.equal(configured.stdout, 'lane-x\n');

  const configuredRunnerUser = run('runnerUser', { ...env, ZF_CI_RUNNER_USER: 'configured-runner' });
  assert.equal(configuredRunnerUser.status, 0);
  assert.equal(configuredRunnerUser.stdout, 'configured-runner\n');
  assert.equal(configuredRunnerUser.stderr, '');

  const defaulted = run('suitesLane');
  assert.equal(defaulted.status, 0);
  assert.equal(defaulted.stdout, 'vecta-suites\n');

  const { ZF_CI_SUITES_LANE, ...withoutSuitesLane } = env;
  const missing = run('suitesLane', withoutSuitesLane);
  assert.ok(missing.status > 0);
  assert.match(missing.stderr, /CI_SUITES_LANE/);

  const { ZF_CI_RUNNER_PREFIX, ...withoutRunnerPrefix } = env;
  const missingRunner = run('runnerPrefix', withoutRunnerPrefix);
  assert.ok(missingRunner.status > 0);
  assert.match(missingRunner.stderr, /CI_RUNNER_PREFIX/);

  const { ZF_CI_RUNNER_USER, ...withoutRunnerUser } = env;
  const missingRunnerUser = run('runnerUser', withoutRunnerUser);
  assert.equal(missingRunnerUser.status, 0);
  assert.equal(missingRunnerUser.stdout, 'vecta-ci\n');
  assert.equal(missingRunnerUser.stderr, 'Warning: CI_RUNNER_USER is missing from target configuration; using the legacy default.\n');

  assert.ok(run('unknown').status > 0);
});

test('CLI reports every missing required target value', (t) => {
  const configRoot = mkdtempSync(join(tmpdir(), 'zf-ci-target-required-'));
  t.after(() => rmSync(configRoot, { recursive: true, force: true }));
  writeFileSync(join(configRoot, 'config.json'), '{}');
  const env = {
    PATH: process.env.PATH,
    ZF_CONFIG_ROOT: configRoot,
    ZF_CI_RUNNER_PREFIX: 'cihost-ci',
    ZF_CI_RUNNER_USER: 'build-runner',
    ZF_CI_SUITES_LANE: 'vecta-suites',
  };
  const run = environment => spawnSync(process.execPath, [configScript, '--check-required'], {
    encoding: 'utf8',
    env: environment,
  });

  const configured = run(env);
  assert.equal(configured.status, 0);
  assert.equal(configured.stderr, '');
  const { ZF_CI_RUNNER_USER, ...withoutRunnerUser } = env;
  const fallback = run(withoutRunnerUser);
  assert.equal(fallback.status, 0);
  assert.equal(fallback.stdout, 'Required target configuration is present\n');
  assert.equal(fallback.stderr, 'Warning: CI_RUNNER_USER is missing from target configuration; using the legacy default.\n');

  const missing = run({ ...env, ZF_CI_RUNNER_PREFIX: '', ZF_CI_SUITES_LANE: '' });
  assert.equal(missing.status, 1);
  assert.equal(missing.stderr, 'Missing target configuration: CI_RUNNER_PREFIX, CI_SUITES_LANE\n');
});

test('CLI resolves required target values from ordered files and the process environment', (t) => {
  const configRoot = mkdtempSync(join(tmpdir(), 'zf-ci-target-unit-env-'));
  t.after(() => rmSync(configRoot, { recursive: true, force: true }));
  const unitEnvironmentFile = join(configRoot, 'engine.env');
  const deployEnvironmentFile = join(configRoot, 'deploy.env');
  writeFileSync(join(configRoot, 'config.json'), JSON.stringify({ env_prefix: 'TARGET_' }));
  const env = {
    PATH: process.env.PATH,
    ZF_CONFIG_ROOT: configRoot,
    TARGET_CI_RUNNER_PREFIX: 'caller-ci',
    TARGET_CI_RUNNER_USER: 'caller-runner',
    TARGET_CI_SUITES_LANE: 'caller-suites',
  };
  const run = (files, environment = env) => spawnSync(process.execPath, [configScript, '--check-required', ...files], {
    encoding: 'utf8',
    env: environment,
  });

  writeFileSync(unitEnvironmentFile, 'TARGET_CI_RUNNER_PREFIX="unit-ci"\nTARGET_CI_RUNNER_USER="unit-runner"\n');
  assert.equal(run([unitEnvironmentFile]).status, 0);

  writeFileSync(unitEnvironmentFile, 'TARGET_CI_RUNNER_PREFIX="unit-ci"\nTARGET_CI_RUNNER_USER="unit-runner"\n');
  writeFileSync(deployEnvironmentFile, 'export TARGET_CI_SUITES_LANE="deploy-suites"\n');
  const withoutProcessValues = { PATH: process.env.PATH, ZF_CONFIG_ROOT: configRoot };
  assert.equal(run([unitEnvironmentFile, deployEnvironmentFile], withoutProcessValues).status, 0);

  writeFileSync(unitEnvironmentFile, 'TARGET_CI_RUNNER_PREFIX=unit-ci\nTARGET_CI_RUNNER_USER=unit-runner\nTARGET_CI_SUITES_LANE=unit-suites\n');
  writeFileSync(deployEnvironmentFile, 'export TARGET_CI_SUITES_LANE=""\n');
  const laterMissing = run([unitEnvironmentFile, deployEnvironmentFile], withoutProcessValues);
  assert.equal(laterMissing.status, 1);
  assert.equal(laterMissing.stderr, 'Missing target configuration: CI_SUITES_LANE\n');
  assert.equal(run([deployEnvironmentFile, unitEnvironmentFile], withoutProcessValues).status, 0);
});
