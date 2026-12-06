import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import {
  chmodSync,
  existsSync,
  mkdtempSync,
  mkdirSync,
  readlinkSync,
  rmSync,
  symlinkSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

import {
  ARCHIVE_CONTRACT,
  ARCHIVE_PATHS,
  focusedTestPaths,
  remoteScript,
  runDeterministicRegressionGate,
} from './ci-toolchain-preflight.mjs';

test('publishes the archive contract for the mirrored fixture runner', () => {
  assert.deepEqual(ARCHIVE_CONTRACT, {
    executable: '.agents/skills/git-guardrails-claude-code/scripts/block-dangerous-git.sh',
    symlink: '.claude/skills/ask-zeno',
    symlinkTarget: '../../.agents/skills/ask-zeno',
    workflow: '.github/workflows/engine-tests.yml',
    agent: '.agents/skills/ask-zeno/SKILL.md',
  });
  assert.deepEqual(ARCHIVE_PATHS, [
    'engine',
    'scripts',
    '.agents',
    '.claude',
    'docs/agents',
    'lessons',
    '.github/workflows',
    'CLAUDE.md',
    'CONTRIBUTING.md',
  ]);
});

test('the archive fixture preserves executable mode, symlink target, and hidden paths', () => {
  const fixture = mkdtempSync(join(tmpdir(), 'zf-archive-fixture-'));
  const extracted = mkdtempSync(join(tmpdir(), 'zf-archive-extracted-'));
  try {
    mkdirSync(join(fixture, 'engine'), { recursive: true });
    mkdirSync(join(fixture, 'scripts'), { recursive: true });
    mkdirSync(join(fixture, '.agents/skills/git-guardrails-claude-code/scripts'), { recursive: true });
    mkdirSync(join(fixture, '.agents/skills/ask-zeno'), { recursive: true });
    mkdirSync(join(fixture, '.claude/skills'), { recursive: true });
    mkdirSync(join(fixture, 'docs/agents'), { recursive: true });
    mkdirSync(join(fixture, 'lessons'), { recursive: true });
    mkdirSync(join(fixture, '.github/workflows'), { recursive: true });
    writeFileSync(join(fixture, 'engine/fixture.mjs'), 'export {}\n');
    writeFileSync(join(fixture, 'scripts/fixture.mjs'), 'export {}\n');
    const executable = join(fixture, ARCHIVE_CONTRACT.executable);
    writeFileSync(executable, '#!/usr/bin/env bash\n');
    chmodSync(executable, 0o755);
    writeFileSync(join(fixture, ARCHIVE_CONTRACT.agent), 'fixture\n');
    writeFileSync(join(fixture, ARCHIVE_CONTRACT.workflow), 'fixture\n');
    symlinkSync(ARCHIVE_CONTRACT.symlinkTarget, join(fixture, ARCHIVE_CONTRACT.symlink));
    writeFileSync(join(fixture, 'docs/agents/fixture.md'), 'fixture\n');
    writeFileSync(join(fixture, 'lessons/fixture.md'), 'fixture\n');
    writeFileSync(join(fixture, 'CLAUDE.md'), 'fixture\n');
    writeFileSync(join(fixture, 'CONTRIBUTING.md'), 'fixture\n');

    const init = spawnSync('git', ['init', '-q'], { cwd: fixture, encoding: 'utf8' });
    assert.equal(init.status, 0, init.stderr);
    const add = spawnSync('git', ['add', '--all'], { cwd: fixture, encoding: 'utf8' });
    assert.equal(add.status, 0, add.stderr);
    const commit = spawnSync('git', [
      '-c', 'user.name=CI toolchain fixture',
      '-c', 'user.email=ci-toolchain@example.invalid',
      'commit', '-qm', 'archive fixture',
    ], { cwd: fixture, encoding: 'utf8' });
    assert.equal(commit.status, 0, commit.stderr);
    const archive = spawnSync('git', ['archive', '--format=tar', 'HEAD', '--', ...ARCHIVE_PATHS], {
      cwd: fixture,
      encoding: null,
    });
    assert.equal(archive.status, 0, archive.stderr?.toString());
    const extract = spawnSync('tar', ['-xpf', '-', '-C', extracted], {
      input: archive.stdout,
      encoding: 'utf8',
    });
    assert.equal(extract.status, 0, extract.stderr);

    assert.equal(statSync(join(extracted, ARCHIVE_CONTRACT.executable)).mode & 0o111, 0o111);
    assert.equal(readlinkSync(join(extracted, ARCHIVE_CONTRACT.symlink)), ARCHIVE_CONTRACT.symlinkTarget);
    assert.ok(existsSync(join(extracted, ARCHIVE_CONTRACT.workflow)));
    assert.ok(existsSync(join(extracted, ARCHIVE_CONTRACT.agent)));
  } finally {
    rmSync(fixture, { recursive: true, force: true });
    rmSync(extracted, { recursive: true, force: true });
  }
});

test('the mirrored runner rejects an incomplete archive before running checks', () => {
  const script = remoteScript([], [], 'build-runner');

  assert.match(script, /tar -xpf - -C "\$work"/);
  assert.match(script, /CI toolchain preflight archive extraction failed/);
  assert.match(script, /CI toolchain preflight archive validation failed: broken symlink/);
  assert.match(script, /test -x "\$WORK_DIR\/\.agents\/skills\/git-guardrails-claude-code\/scripts\/block-dangerous-git\.sh"/);
  assert.match(script, /test -L "\$WORK_DIR\/\.claude\/skills\/ask-zeno"/);
  assert.match(script, /readlink "\$WORK_DIR\/\.claude\/skills\/ask-zeno"/);
  assert.match(script, /\.github\/workflows\/engine-tests\.yml/);
  assert.match(script, /\.agents\/skills\/ask-zeno\/SKILL\.md/);
});

test('the mirrored runner creates a writable Git index before tests that inspect tracked modes', () => {
  const script = remoteScript(
    ['engine/lib.sh'],
    ['engine/lib.test.sh'],
    'build-runner',
  );
  const init = script.indexOf('git init -q');
  const add = script.indexOf('git add --all');
  const commit = script.indexOf('toolchain preflight snapshot');
  const test = script.indexOf('engine/lib.test.sh');

  assert.ok(init >= 0);
  assert.ok(add > init);
  assert.ok(commit > add);
  assert.ok(test > commit);
});

test('uses the configured runner identity in the mirrored script', () => {
  const script = remoteScript(['engine/lib.sh'], ['engine/lib.test.sh'], 'build-runner');

  assert.match(script, /chown -R 'build-runner:build-runner'/);
  assert.match(script, /runuser -u 'build-runner'/);
});

test('refuses to build the mirrored runner script without CI_RUNNER_USER', (t) => {
  const configRoot = mkdtempSync(join(tmpdir(), 'zf-ci-runner-user-required-'));
  writeFileSync(join(configRoot, 'config.json'), '{}');
  const names = ['ZF_CONFIG_ROOT', 'ZF_CI_RUNNER_USER', 'TARGET_CI_RUNNER_USER'];
  const previous = Object.fromEntries(names.map(name => [name, process.env[name]]));
  t.after(() => {
    rmSync(configRoot, { recursive: true, force: true });
    for (const name of names) {
      if (previous[name] === undefined) delete process.env[name];
      else process.env[name] = previous[name];
    }
  });
  process.env.ZF_CONFIG_ROOT = configRoot;
  delete process.env.ZF_CI_RUNNER_USER;
  delete process.env.TARGET_CI_RUNNER_USER;

  assert.throws(() => remoteScript([], []), /Missing target configuration: CI_RUNNER_USER/);
});

test('selects changed pipeline script tests, including non-sibling test owners', () => {
  const tracked = new Set([
    'engine/dispatch-load-guard.test.sh',
    'engine/night/night.test.sh',
    'engine/ci-toolchain-preflight.test.mjs',
  ]);
  assert.deepEqual(focusedTestPaths([
    'engine/dispatch-load-guard.sh',
    'engine/night/dispatch.sh',
    'engine/night/node-health.sh',
    'engine/night/node-health-rules.sh',
    'engine/ci-toolchain-preflight.mjs',
    'engine/ci-toolchain-preflight.test.mjs',
  ], tracked), [
    'engine/ci-toolchain-preflight.test.mjs',
    'engine/dispatch-load-guard.test.sh',
    'engine/night/night.test.sh',
  ]);
});

test('selects the GitNexus wrapper test for its installer', () => {
  assert.deepEqual(focusedTestPaths([
    'engine/install-gitnexus-wrapper.sh',
  ], new Set(['engine/gitnexus-wrapper.test.sh'])), [
    'engine/gitnexus-wrapper.test.sh',
  ]);
});

test('selects policy tests for delivery preflight changes', () => {
  assert.deepEqual(focusedTestPaths([
    'scripts/branch-delivery-preflight.mjs',
  ], new Set(['scripts/branch-delivery-preflight.test.mjs'])), [
    'scripts/branch-delivery-preflight.test.mjs',
  ]);
});

test('runs available incident tests when mapped suite did not exist at target revision', () => {
  // The tracked suite that still names the script lives in a fixture, so deleting wording
  // checks from the real suite (f69db91ee) cannot remove the coverage this case relies on.
  const fixture = mkdtempSync(join(tmpdir(), 'zf-focused-unmapped-'));
  try {
    mkdirSync(join(fixture, 'engine'), { recursive: true });
    writeFileSync(join(fixture, 'engine/dispatch-load-guard.test.sh'), 'bash "$SCRIPT_DIR/night/dispatch.sh" --check\n');
    assert.deepEqual(focusedTestPaths([
      'engine/night/dispatch.sh',
      'engine/dispatch-load-guard.sh',
    ], new Set(['engine/dispatch-load-guard.test.sh']), { cwd: fixture }), [
      'engine/dispatch-load-guard.test.sh',
    ]);
  } finally {
    rmSync(fixture, { recursive: true, force: true });
  }
});

test('fails closed when changed pipeline script has no focused test', () => {
  assert.throws(() => focusedTestPaths([
    'engine/new-guard.sh',
  ], new Set()), /No focused test exists/);
});
