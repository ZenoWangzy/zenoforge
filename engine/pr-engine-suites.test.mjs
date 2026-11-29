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

test('full and macOS suite jobs run only on main outside pull requests', () => {
  const suites = workflow.match(/\n  suites:\n([\s\S]*?)(?=\n  [\w-]+:\n)/)?.[1];
  assert.match(suites, /github\.ref == 'refs\/heads\/main'/);
  assert.match(suites, /github\.event_name == 'pull_request'.*needs\.select\.result == 'success'/);
  assert.match(suites, /needs\.select\.outputs\.suites != '\[\]'/);
  for (const job of ['unitgen-load-macos', 'portable-shim-contract-macos']) {
    const body = workflow.match(new RegExp(`\\n  ${job}:\\n([\\s\\S]*?)(?=\\n  [\\w-]+:\\n|$)`))?.[1];
    assert.match(body, /github\.event_name != 'pull_request' && github\.ref == 'refs\/heads\/main'/);
  }
});
