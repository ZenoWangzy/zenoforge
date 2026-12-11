import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { mainCiSelectionBase } from './main-ci-selection-base.mjs';

function target(root, name) {
  const directory = join(root, name);
  mkdirSync(directory, { recursive: true });
  execFileSync('git', ['init', '-q', directory]);
  execFileSync('git', ['-C', directory, 'config', 'user.name', 'test']);
  execFileSync('git', ['-C', directory, 'config', 'user.email', 'test@example.invalid']);
  return {
    directory,
    commit(file, content) {
      writeFileSync(join(directory, file), content);
      execFileSync('git', ['-C', directory, 'add', file]);
      execFileSync('git', ['-C', directory, 'commit', '-q', '-m', content]);
      return execFileSync('git', ['-C', directory, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
    },
  };
}

function run(headSha, conclusion, createdAt) {
  return {
    event: 'push',
    head_branch: 'main',
    head_sha: headSha,
    status: 'completed',
    conclusion,
    created_at: createdAt,
  };
}

test('coalesced main heads select from the last successful main head on both target histories', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'main-ci-selection-base-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const targetOne = target(root, 'target-one');
  const verifiedOne = targetOne.commit('one.txt', 'verified');
  targetOne.commit('one.txt', 'skipped one');
  const headOne = targetOne.commit('one.txt', 'current one');
  assert.equal(mainCiSelectionBase(headOne, { workflow_runs: [
    run(headOne, 'failure', '2026-12-06T00:03:00Z'),
    run(verifiedOne, 'success', '2026-12-06T00:01:00Z'),
  ] }, targetOne.directory), verifiedOne);

  const targetTwo = target(root, 'target-two');
  targetTwo.commit('two.txt', 'independent history');
  const headTwo = targetTwo.commit('two.txt', 'current two');
  assert.equal(mainCiSelectionBase(headTwo, { workflow_runs: [
    run(verifiedOne, 'success', '2026-12-06T00:02:00Z'),
  ] }, targetTwo.directory), null);
});

test('missing or malformed main history selects the full suite', () => {
  const headSha = 'a'.repeat(40);
  assert.equal(mainCiSelectionBase(headSha, undefined), null);
  assert.equal(mainCiSelectionBase(headSha, { workflow_runs: null }), null);
  assert.equal(mainCiSelectionBase(headSha, { workflow_runs: [
    run('not-a-sha', 'success', '2026-12-06T00:01:00Z'),
  ] }), null);
});

test('an unresolvable successful-main commit selects the full suite', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'main-ci-selection-base-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const repo = target(root, 'target');
  const headSha = repo.commit('head.txt', 'current head');
  assert.equal(mainCiSelectionBase(headSha, { workflow_runs: [
    run('f'.repeat(40), 'success', '2026-12-06T00:01:00Z'),
  ] }, repo.directory), null);
});
