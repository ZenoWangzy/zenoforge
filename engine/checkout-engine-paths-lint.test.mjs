import assert from 'node:assert/strict';
import test from 'node:test';

import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync, mkdirSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const lintPath = path.join(repoRoot, 'engine/checkout-engine-paths-lint.mjs');

test('the engine PR selection job runs checkout-relative path lint before suite selection', () => {
  const workflow = readFileSync(path.join(repoRoot, '.github/workflows/engine-tests.yml'), 'utf8');
  const selectStart = workflow.indexOf('\n  select:\n');
  assert.notEqual(selectStart, -1, 'engine-tests.yml must define the PR selection job');
  const suitesStart = workflow.indexOf('\n  suites:\n', selectStart);
  const select = workflow.slice(selectStart, suitesStart);
  const lintStepStart = select.indexOf('- name: Check checkout-relative engine paths');
  assert.notEqual(lintStepStart, -1, 'the PR selection job must run the checkout path lint');
  const selectionStepStart = select.indexOf('- id: select', lintStepStart);
  assert.ok(selectionStepStart > lintStepStart);
  const lintStep = select.slice(lintStepStart, select.indexOf('\n      - ', lintStepStart + 1));
  assert.doesNotMatch(lintStep, /^\s+if:/m);
  assert.match(lintStep, /node engine\/checkout-engine-paths-lint\.mjs --repo/);
});

test('the engine guard rejects a checkout-relative path in an unmapped engine PR diff', () => {
  const fixturePath = 'engine/unmapped-checkout-relative-fixture.sh';
  const mapDir = path.join(repoRoot, 'engine/related-tests.d');
  const maps = readdirSync(mapDir).filter((file) => file.endsWith('.json'));
  assert.equal(
    maps.some((file) => readFileSync(path.join(mapDir, file), 'utf8').includes(fixturePath)),
    false,
  );

  const fixtureRepo = mkdtempSync(path.join(os.tmpdir(), 'checkout-engine-paths-'));
  const git = (...args) => execFileSync('git', ['-C', fixtureRepo, ...args], { stdio: 'ignore' });
  try {
    mkdirSync(path.join(fixtureRepo, 'engine'), { recursive: true });
    git('init', '-q', '-b', 'main');
    git('config', 'user.name', 'Checkout path lint test');
    git('config', 'user.email', 'checkout-path-lint@example.invalid');
    writeFileSync(path.join(fixtureRepo, 'engine/seed.sh'), 'seed\n');
    git('add', 'engine/seed.sh');
    git('commit', '-q', '-m', 'seed');
    const base = execFileSync('git', ['-C', fixtureRepo, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
    writeFileSync(path.join(fixtureRepo, fixturePath), 'source "$MAC_AUTOPILOT_ROOT/engine/x"\n');
    git('add', fixturePath);
    git('commit', '-q', '-m', 'add unmapped engine file');

    const result = spawnSync(process.execPath, [
      lintPath,
      '--repo', fixtureRepo,
      '--base', base,
      '--head', 'HEAD',
    ], { encoding: 'utf8' });
    assert.equal(result.status, 1, `${result.error ?? ''}\n${result.stdout}\n${result.stderr}`);
    assert.match(`${result.stdout}\n${result.stderr}`, /\$MAC_AUTOPILOT_ROOT\/engine\/x/);
  } finally {
    rmSync(fixtureRepo, { recursive: true, force: true });
  }
});
