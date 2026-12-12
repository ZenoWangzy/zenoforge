import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { copyFileSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { escapeTestCommand } from './mac-autopilot/scheduler.d/escape-suite-runner.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));

function git(repo, ...args) {
  return execFileSync('git', ['-C', repo, ...args], { encoding: 'utf8' }).trim();
}

function makeFixture({ red, conflict = false, registeredTest = false, baselineFails = false }) {
  const repo = mkdtempSync(join(tmpdir(), 'revert-catchability-'));
  mkdirSync(join(repo, 'engine'));
  mkdirSync(join(repo, 'tools'));
  copyFileSync(join(root, 'tools/run-engine-tests.sh'), join(repo, 'tools/run-engine-tests.sh'));
  writeFileSync(join(repo, 'tools/quarantine.txt'), '');
  writeFileSync(join(repo, 'engine/test-bootstrap-check.sh'), 'exit 0\n');
  writeFileSync(join(repo, 'engine/focused-test-paths.mjs'), `
import { execFileSync } from 'node:child_process';
const [mode, from, to] = process.argv.slice(2);
if (mode !== '--range' || !from || !to) process.exit(64);
const changed = execFileSync('git', ['diff', '--name-only', '--no-renames', from + '..' + to], { encoding: 'utf8' }).trim();
if (changed) process.stdout.write('engine/sample.test.sh\\n');
`);
  writeFileSync(join(repo, 'engine/sample.test.sh'), baselineFails
    ? '#!/usr/bin/env bash\nexit 1\n'
    : red
      ? '#!/usr/bin/env bash\nset -euo pipefail\ntest "$(cat state.txt)" = old\n'
      : '#!/usr/bin/env bash\nexit 0\n');
  writeFileSync(join(repo, 'state.txt'), 'old\n');
  execFileSync('git', ['init', '-q', '-b', 'main', repo]);
  git(repo, 'config', 'user.name', 'Fixture');
  git(repo, 'config', 'user.email', 'fixture@example.invalid');
  git(repo, 'add', '--all');
  git(repo, 'commit', '-m', 'base');
  writeFileSync(join(repo, 'state.txt'), 'new\n');
  git(repo, 'add', '--all');
  git(repo, 'commit', '-m', 'change');
  const changed = git(repo, 'rev-parse', 'HEAD');
  git(repo, 'revert', '--no-edit', changed);
  const revert = git(repo, 'rev-parse', 'HEAD');
  if (conflict) {
    writeFileSync(join(repo, 'state.txt'), 'other\n');
    git(repo, 'add', '--all');
    git(repo, 'commit', '-m', 'main change');
  }
  git(repo, 'update-ref', 'refs/remotes/origin/main', git(repo, 'rev-parse', 'HEAD'));
  let head = git(repo, 'rev-parse', 'HEAD');
  if (registeredTest) {
    mkdirSync(join(repo, '.zenoforge/state'), { recursive: true });
    writeFileSync(join(repo, '.zenoforge/state/escape-suites.json'), JSON.stringify({
      version: 1,
      packages: { engine: [{ test: 'engine/sample.test.sh', command: ['bash', 'engine/sample.test.sh'] }] },
    }));
    git(repo, 'add', '--all');
    git(repo, 'commit', '-m', 'register candidate escape test');
    head = git(repo, 'rev-parse', 'HEAD');
  }
  return { repo, revert, head };
}

function runFixture(options) {
  const fixture = makeFixture(options);
  try {
    const result = spawnSync('bash', [join(root, 'tools/measure-revert-catchability.sh'), fixture.revert], {
      cwd: fixture.repo,
      encoding: 'utf8',
    });
    return { ...fixture, result };
  } catch (error) {
    rmSync(fixture.repo, { recursive: true, force: true });
    throw error;
  }
}

function replayHistoricalRevert(revert, head, escapeTest) {
  return new Promise((resolve, reject) => {
    const child = spawn('bash', [
      join(root, 'tools/measure-revert-catchability.sh'),
      revert,
      '--head', head,
      '--test', escapeTest,
    ], { cwd: root });
    let stdout = '';
    let stderr = '';
    child.stdout.setEncoding('utf8').on('data', (chunk) => { stdout += chunk; });
    child.stderr.setEncoding('utf8').on('data', (chunk) => { stderr += chunk; });
    child.once('error', reject);
    child.once('close', (status) => resolve({ status, stdout, stderr }));
  });
}

test('prints caught and names the test that went red after reapplication', () => {
  const { repo, result } = runFixture({ red: true });
  try {
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout, 'caught\n');
    assert.match(result.stderr, /tests went red: engine\/sample\.test\.sh rc=1/);
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});

test('prints not caught when the selected tests stay green', () => {
  const { repo, result } = runFixture({ red: false });
  try {
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout, 'not caught\n');
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});

test('prints does not apply when the change conflicts with current main', () => {
  const { repo, result } = runFixture({ red: true, conflict: true });
  try {
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout, 'does not apply\n');
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});

test('runs the registered PR escape test against the restored change', () => {
  const { repo, revert, head } = makeFixture({ red: true, registeredTest: true });
  try {
    const result = spawnSync('bash', [
      join(root, 'tools/measure-revert-catchability.sh'),
      revert,
      '--head', head,
      '--test', 'engine/sample.test.sh',
    ], { cwd: repo, encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout, 'caught\n');
    assert.match(result.stderr, /tests went red: engine\/sample\.test\.sh rc=1/);
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});

test('reports not caught when the registered PR escape test stays green', () => {
  const { repo, revert, head } = makeFixture({ red: false, registeredTest: true });
  try {
    const result = spawnSync('bash', [
      join(root, 'tools/measure-revert-catchability.sh'),
      revert,
      '--head', head,
      '--test', 'engine/sample.test.sh',
    ], { cwd: repo, encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout, 'not caught\n');
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});

test('reports not caught when the registered PR escape test already fails on current main', () => {
  const { repo, revert, head } = makeFixture({ red: true, registeredTest: true, baselineFails: true });
  try {
    const result = spawnSync('bash', [
      join(root, 'tools/measure-revert-catchability.sh'),
      revert,
      '--head', head,
      '--test', 'engine/sample.test.sh',
    ], { cwd: repo, encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout, 'not caught\n');
    assert.match(result.stderr, /Escape test fails on current origin\/main: engine\/sample\.test\.sh rc=1/);
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});

test('all six #2096 reverts are caught by their registered property tests', { timeout: 1_200_000 }, async () => {
  const head = git(root, 'rev-parse', 'HEAD');
  const fixtures = [
    ['d4183450af948909b9937729259deb8637c90012', 'engine/land-admit-cache-property.test.mjs'],
    ['aaa8a9eeab0730295227f6c653bfd1eab1e0b5e6', 'engine/land-admit-cache-property.test.mjs'],
    ['5f33deb942440f77f8ad20a0938df6c0aaaf0d8f', 'engine/lib.d/transport-wrapper-property.test.mjs'],
    ['c32ddb5ae86e6f64c97e6e60b6db7cdc79aade64', 'engine/lib.d/transport-wrapper-property.test.mjs'],
    ['d325c25d9014265e72da15620c2c326a25d41802', 'engine/mac-autopilot/scheduler.d/scheduler-scope-library-property.test.mjs'],
    ['a62e7b746134627c2930bf13bf1baa23144ffc4d', 'engine/mac-autopilot/scheduler.d/scheduler-scope-library-property.test.mjs'],
  ];
  for (const [, escapeTest] of fixtures) {
    assert.ok(escapeTestCommand(root, head, escapeTest), `registered escape test ${escapeTest}`);
  }
  const results = await Promise.all(fixtures.map(([revert, escapeTest]) => replayHistoricalRevert(revert, head, escapeTest)));
  for (let index = 0; index < fixtures.length; index += 1) {
    const [revert, escapeTest] = fixtures[index];
    const result = results[index];
    assert.equal(result.status, 0, `revert ${revert}: ${result.stderr}`);
    assert.equal(result.stdout, 'caught\n', `revert ${revert}: ${result.stderr}`);
    assert.ok(result.stderr.includes(`tests went red: ${escapeTest} rc=`), `revert ${revert}: ${result.stderr}`);
  }
});
