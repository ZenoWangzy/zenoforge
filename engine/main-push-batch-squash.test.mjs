import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

const root = fileURLToPath(new URL('..', import.meta.url));
const script = join(root, 'tools/main-push-batch-squash.mjs');
const commitSha = spawnSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).stdout.trim();
const treeSha = spawnSync('git', ['rev-parse', 'HEAD^{tree}'], { cwd: root, encoding: 'utf8' }).stdout.trim();
const headSha = 'a'.repeat(40);

const runDecision = (t, { headTree, checkRuns }) => {
  const directory = mkdtempSync(join(tmpdir(), 'zf-main-push-batch-squash-'));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const bin = join(directory, 'bin');
  mkdirSync(bin);
  const outputPath = join(directory, 'output');
  const summaryPath = join(directory, 'summary');
  const fixturePath = join(directory, 'gh-fixtures.json');
  const ghPath = join(bin, 'gh');
  const endpoint = `repos/fixture/repo/commits/${commitSha}/pulls?per_page=100`;
  const headEndpoint = `repos/fixture/repo/commits/${headSha}`;
  const checksEndpoint = `repos/fixture/repo/commits/${headSha}/check-runs?per_page=100`;
  writeFileSync(outputPath, '');
  writeFileSync(summaryPath, '');
  const fixtures = {
    [endpoint]: [[{ number: 3820, title: 'batch: land #3764', merge_commit_sha: commitSha, head: { sha: headSha, ref: 'batch/3820' } }]],
    [headEndpoint]: { commit: { tree: { sha: headTree } } },
    [checksEndpoint]: [{ total_count: checkRuns.length, check_runs: checkRuns }],
  };
  writeFileSync(fixturePath, JSON.stringify(fixtures));
  writeFileSync(ghPath, `#!/usr/bin/env node
import { readFileSync } from 'node:fs';
const endpoint = process.argv.at(-1);
const fixtures = JSON.parse(readFileSync(process.env.GH_FIXTURE_FILE, 'utf8'));
if (!(endpoint in fixtures)) process.exit(2);
process.stdout.write(JSON.stringify(fixtures[endpoint]));
`);
  chmodSync(ghPath, 0o755);
  const result = spawnSync(process.execPath, [script], {
    cwd: root,
    encoding: 'utf8',
    env: {
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      GITHUB_EVENT_NAME: 'push',
      GITHUB_REF: 'refs/heads/main',
      GITHUB_REPOSITORY: 'fixture/repo',
      GITHUB_SHA: commitSha,
      HEAD_COMMIT_MESSAGE: 'batch: land #3764\n\nBatch body',
      GITHUB_OUTPUT: outputPath,
      GITHUB_STEP_SUMMARY: summaryPath,
      GH_FIXTURE_FILE: fixturePath,
    },
  });
  return { result, outputPath, summaryPath };
};

const successfulSuites = Array.from({ length: 8 }, (_, shard) => ({
  app: { slug: 'github-actions' },
  name: `suites (${shard})`,
  status: 'completed',
  conclusion: 'success',
}));

test('main batch squash skips suites when the PR head tree matches and every suites check-run succeeded', (t) => {
  const { result, outputPath, summaryPath } = runDecision(t, { headTree: treeSha, checkRuns: successfulSuites });
  assert.equal(result.status, 0, result.stderr);
  assert.match(readFileSync(outputPath, 'utf8'), /^batch_squash=true\n/m);
  assert.match(readFileSync(outputPath, 'utf8'), /^skip_suites=true\n/m);
  assert.match(readFileSync(summaryPath, 'utf8'), /PR #3820/);
  assert.match(readFileSync(summaryPath, 'utf8'), /8 suites check-runs succeeded/);
});

test('main batch squash runs suites when the PR head tree differs', (t) => {
  const { result, outputPath, summaryPath } = runDecision(t, { headTree: 'b'.repeat(40), checkRuns: successfulSuites });
  assert.equal(result.status, 0, result.stderr);
  assert.match(readFileSync(outputPath, 'utf8'), /^batch_squash=true\n/m);
  assert.match(readFileSync(outputPath, 'utf8'), /^skip_suites=false\n/m);
  assert.equal(readFileSync(summaryPath, 'utf8'), '');
});

test('main batch squash runs suites when any suites check-run is not successful', (t) => {
  const checkRuns = [
    ...successfulSuites.slice(0, 7),
    { app: { slug: 'github-actions' }, name: 'suites (7)', status: 'completed', conclusion: 'failure' },
  ];
  const { result, outputPath, summaryPath } = runDecision(t, { headTree: treeSha, checkRuns });
  assert.equal(result.status, 0, result.stderr);
  assert.match(readFileSync(outputPath, 'utf8'), /^batch_squash=true\n/m);
  assert.match(readFileSync(outputPath, 'utf8'), /^skip_suites=false\n/m);
  assert.equal(readFileSync(summaryPath, 'utf8'), '');
});
