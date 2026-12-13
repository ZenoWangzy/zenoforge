import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';
import { lintWorkflowDirectory, workflowPrSkipProblems } from './workflow-pr-skip-lint.mjs';

const root = fileURLToPath(new URL('..', import.meta.url));
const lintScript = join(root, 'engine/workflow-pr-skip-lint.mjs');

const fixture = (reason) => `name: fixture
on:
  push:
    branches: [main]
  pull_request:
jobs:
  build:
    runs-on: ubuntu-24.04
    steps:
      - run: true
  guard:
    if: \${{ github.event_name == 'push' && github.ref == 'refs/heads/main' }}
${reason}    runs-on: ubuntu-24.04
    steps:
      - run: true
`;

test('workflow lint fails on a fixture with a main-only job and no reason', (t) => {
  const problems = workflowPrSkipProblems(fixture(''), 'fixture.yml');
  assert.equal(problems.length, 1);
  assert.match(problems[0], /job guard runs on push to main but is skipped on pull_request/);

  const directory = mkdtempSync(join(tmpdir(), 'zf-pr-skip-'));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  writeFileSync(join(directory, 'fixture.yml'), fixture(''));
  const result = spawnSync(process.execPath, [lintScript, directory], { encoding: 'utf8' });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /job guard/);
});

test('workflow lint accepts a main-only job with a written reason or a PR-side check job', () => {
  assert.deepEqual(workflowPrSkipProblems(fixture('    # pr-skip: main-only publish step\n'), 'fixture.yml'), []);
  assert.deepEqual(workflowPrSkipProblems(fixture('    # pr-check: build\n'), 'fixture.yml'), []);
  assert.equal(workflowPrSkipProblems(fixture('    # pr-check: missing\n'), 'fixture.yml').length, 1);
  assert.equal(workflowPrSkipProblems(fixture('    # pr-skip:\n'), 'fixture.yml').length, 1);
});

test('workflow lint ignores workflows without a push trigger and jobs that run on both events', () => {
  const pullRequestOnly = fixture('').replace('  push:\n    branches: [main]\n', '');
  assert.deepEqual(workflowPrSkipProblems(pullRequestOnly, 'fixture.yml'), []);
  const both = fixture('').replace("if: \${{ github.event_name == 'push' && github.ref == 'refs/heads/main' }}", "if: \${{ github.event_name != 'workflow_dispatch' }}");
  assert.deepEqual(workflowPrSkipProblems(both, 'fixture.yml'), []);
});

test('every real workflow main-only job names a PR-side check or a reason', () => {
  assert.deepEqual(lintWorkflowDirectory(join(root, '.github/workflows')), []);
});

test('PR ratchet check runs in suites shard 0 and the main-only tighten job installs TypeScript from npm ci', () => {
  const source = readFileSync(join(root, '.github/workflows/engine-tests.yml'), 'utf8');
  const suites = source.slice(source.indexOf('\n  suites:\n'), source.indexOf('\n  tighten-ratchet-baselines:\n'));
  const tighten = source.slice(source.indexOf('\n  tighten-ratchet-baselines:\n'));
  assert.match(suites, /- if: \$\{\{ github\.event_name == 'pull_request' && matrix\.shard == 0 \}\}\n\s+name: Tighten ratchet baselines\n/);
  assert.match(suites, /node tools\/comment-ratchet\.mjs --tighten/);
  assert.match(tighten, /^      - run: npm ci$/m);
  assert.match(tighten, /^    # pr-check: suites$/m);
  assert.doesNotMatch(source, /npm install -g typescript/);
});
