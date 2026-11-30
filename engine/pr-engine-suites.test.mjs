import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const workflow = readFileSync(new URL('../.github/workflows/engine-tests.yml', import.meta.url), 'utf8');
const selector = new URL('./pr-suite-selection.mjs', import.meta.url).pathname;

function select(count) {
  const input = Array.from({ length: count }, (_, i) => `engine/suite-${i}.test.sh`);
  const output = execFileSync(process.execPath, [selector], { input: input.join('\n'), encoding: 'utf8' }).trim().split('\n');
  return { input, suites: JSON.parse(output[0]), count: Number(output[1]), shards: JSON.parse(output[2]) };
}

test('PR selections retain every suite and start at most two suite jobs', () => {
  assert.match(workflow, /node engine\/pr-suite-selection\.mjs/);
  assert.match(workflow, /git show .*:engine\/pr-suite-selection\.mjs/);
  for (const [size, expectedShards] of [[0, 1], [1, 1], [12, 1], [13, 2], [24, 2], [100, 2]]) {
    const result = select(size);
    assert.deepEqual(result.suites, result.input);
    assert.equal(result.count, expectedShards);
    assert.deepEqual(result.shards, Array.from({ length: expectedShards }, (_, i) => i));
  }
});

test('PR suites require a successful nonempty selection and macOS jobs run on main', () => {
  const suites = workflow.match(/\n  suites:\n([\s\S]*?)(?=\n  [\w-]+:\n|\s*$)/)?.[1];
  assert.match(suites, /github\.event_name != 'pull_request'.*needs\.select\.result == 'success'/);
  assert.match(suites, /needs\.select\.outputs\.suites != '\[\]'/);
  const macos = readFileSync(new URL('../.github/workflows/engine-tests-macos.yml', import.meta.url), 'utf8');
  const jobBody = (job) => macos.match(new RegExp(`\\n  ${job}:\\n([\\s\\S]*?)(?=\\n  [\\w-]+:\\n|\\s*$)`))?.[1];
  assert.match(macos, /\n  push:\n    branches: \[main\]/);
  assert.match(macos, /\n  pull_request:\n    paths:\n(?:      - .*\n)*      - engine\/portable-shim\/\*\*\n/);
  assert.match(jobBody('unitgen-load-macos'), /^    if: github\.event_name != 'pull_request'$/m);
  assert.doesNotMatch(jobBody('portable-shim-contract-macos'), /^    if:/m);
});

test('workflow dispatch on a branch runs the full suite matrix', () => {
  const selection = workflow.match(/\n  select:\n([\s\S]*?)(?=\n  [\w-]+:\n|\s*$)/)?.[1];
  const suites = workflow.match(/\n  suites:\n([\s\S]*?)(?=\n  [\w-]+:\n|\s*$)/)?.[1];
  assert.match(selection, /if: github\.event_name == 'pull_request'/);
  assert.match(suites, /needs: select/);
  const condition = suites.match(/^\s*if: \$\{\{ (.*?) \}\}$/m)?.[1];
  const matrix = suites.match(/^\s*shard: \$\{\{ (.*?) \}\}$/m)?.[1];
  assert.ok(condition);
  assert.ok(matrix);
  const github = { event_name: 'workflow_dispatch', ref: 'refs/heads/feature' };
  const needs = { select: { result: 'skipped', outputs: {} } };
  const runSuites = new Function('github', 'needs', 'cancelled', `return (${condition})`);
  const getShards = new Function('github', 'needs', 'fromJSON', `return (${matrix})`);
  assert.equal(runSuites(github, needs, () => false), true);
  assert.deepEqual(getShards(github, needs, JSON.parse), [0, 1, 2, 3, 4, 5, 6, 7]);
  assert.equal(runSuites({ ...github, ref: 'refs/tags/v1' }, needs, () => false), true);
  assert.equal(runSuites(github, needs, () => true), false);
  const pullRequest = { event_name: 'pull_request', ref: 'refs/pull/1/merge' };
  const selected = { select: { result: 'success', outputs: { suites: '["engine/suite.test.sh"]', shards: '[0]' } } };
  assert.equal(runSuites(pullRequest, selected, () => false), true);
  assert.deepEqual(getShards(pullRequest, selected, JSON.parse), [0]);
  selected.select.outputs.suites = '[]';
  assert.equal(runSuites(pullRequest, selected, () => false), false);
  selected.select.result = 'failure';
  selected.select.outputs.suites = '["engine/suite.test.sh"]';
  assert.equal(runSuites(pullRequest, selected, () => false), false);
});