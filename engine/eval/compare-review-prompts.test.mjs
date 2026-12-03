import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { compareReviewPromptResults, clusterTrainFailures } from './compare-review-prompts.mjs';
import { renderPrompt } from './run-eval.mjs';

const caseSet = [
  { id: 'train-defect', kind: 'defect', split: 'train', expected: { kind: 'defect', defects: [{ file: 'src/train.mjs', class: 'state-loss' }] } },
  { id: 'train-clean', kind: 'clean', split: 'train', expected: { kind: 'clean', verdict: 'READY' } },
  { id: 'holdout-defect', kind: 'defect', split: 'holdout', expected: { kind: 'defect', defects: [{ file: 'src/holdout.mjs', class: 'state-loss' }] } },
  { id: 'holdout-clean', kind: 'clean', split: 'holdout', expected: { kind: 'clean', verdict: 'READY' } },
];

const rows = (outcomes) => Object.entries(outcomes).map(([caseId, outcome]) => ({
  stage: 'review', caseId, run: 1, outcome, pass: outcome === 'caught' || outcome === 'clean',
}));

test('train gains do not offset a holdout recall drop', () => {
  const baseline = rows({ 'train-defect': 'missed', 'train-clean': 'clean', 'holdout-defect': 'caught', 'holdout-clean': 'clean' });
  const candidate = rows({ 'train-defect': 'caught', 'train-clean': 'clean', 'holdout-defect': 'missed', 'holdout-clean': 'clean' });
  const comparison = compareReviewPromptResults(baseline, candidate, caseSet, 1);
  assert.equal(comparison.splits.train.candidate.recall, 1);
  assert.equal(comparison.splits.holdout.baseline.recall, 1);
  assert.equal(comparison.splits.holdout.candidate.recall, 0);
  assert.equal(comparison.meetsHoldoutThreshold, false);
});

test('a holdout recall gain is rejected when false-block rate rises', () => {
  const baseline = rows({ 'train-defect': 'missed', 'train-clean': 'clean', 'holdout-defect': 'missed', 'holdout-clean': 'clean' });
  const candidate = rows({ 'train-defect': 'caught', 'train-clean': 'clean', 'holdout-defect': 'caught', 'holdout-clean': 'false-block' });
  const comparison = compareReviewPromptResults(baseline, candidate, caseSet, 1);
  assert.equal(comparison.splits.holdout.candidate.recall, 1);
  assert.equal(comparison.splits.holdout.candidate.falseBlockRate, 1);
  assert.equal(comparison.meetsHoldoutThreshold, false);
});

test('equal holdout metrics meet the no-regression threshold', () => {
  const result = rows({ 'train-defect': 'missed', 'train-clean': 'clean', 'holdout-defect': 'caught', 'holdout-clean': 'clean' });
  assert.equal(compareReviewPromptResults(result, result, caseSet, 1).meetsHoldoutThreshold, true);
});

test('a result without a grader outcome cannot pass the holdout gate', () => {
  const result = rows({ 'train-defect': 'caught', 'train-clean': 'clean', 'holdout-defect': 'caught', 'holdout-clean': 'clean' });
  const incomplete = result.map((row) => row.caseId === 'holdout-clean' ? { ...row, outcome: undefined } : row);
  const comparison = compareReviewPromptResults(result, incomplete, caseSet, 1);
  assert.equal(comparison.meetsHoldoutThreshold, false);
  assert.match(comparison.reason, /invalid outcome holdout-clean\/1/);
});

test('three train misses form two clusters by finding class and file kind', () => {
  const dir = mkdtempSync(join(tmpdir(), 'review-prompt-clusters-'));
  const cases = [
    { id: 'miss-a', kind: 'defect', split: 'train', expected: { defects: [{ file: 'src/a.mjs', class: 'state-loss' }] } },
    { id: 'miss-b', kind: 'defect', split: 'train', expected: { defects: [{ file: 'src/b.mjs', class: 'state-loss' }] } },
    { id: 'miss-c', kind: 'defect', split: 'train', expected: { defects: [{ file: 'src/c.mjs', class: 'bad-input' }] } },
  ];
  const review = 'VERDICT: NOT_READY\n\n```review-findings\n{"findings":[],"dispositions":[]}\n```\n';
  const results = cases.map((item) => {
    const artifacts = join(dir, item.id);
    mkdirSync(join(artifacts, '1-review'), { recursive: true });
    writeFileSync(join(artifacts, '1-review', 'report.md'), review);
    return { stage: 'review', caseId: item.id, run: 1, outcome: 'missed', artifacts };
  });
  try {
    assert.deepEqual(clusterTrainFailures(results, cases), [
      { outcome: 'missed', findingClass: 'state-loss', fileKind: 'mjs', count: 2, caseIds: ['miss-a', 'miss-b'] },
      { outcome: 'missed', findingClass: 'bad-input', fileKind: 'mjs', count: 1, caseIds: ['miss-c'] },
    ]);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('review evaluation can load a supplied full static prompt prefix', () => {
  const dir = mkdtempSync(join(tmpdir(), 'review-prompt-version-'));
  const promptFile = join(dir, 'candidate.md');
  const previous = process.env.ZF_REVIEW_PROMPT_FILE;
  const reviewContract = readFileSync(resolve('engine/prompts/review-contract.md'), 'utf8');
  try {
    writeFileSync(promptFile, 'candidate full review prompt prefix');
    process.env.ZF_REVIEW_PROMPT_FILE = promptFile;
    const rendered = renderPrompt('review', { baseSha: 'base', issue: { number: 1 } }, { worktree: 'fixture' });
    assert.ok(rendered.startsWith('candidate full review prompt prefix'));
    assert.equal(rendered.includes(reviewContract), false);
  } finally {
    if (previous === undefined) delete process.env.ZF_REVIEW_PROMPT_FILE;
    else process.env.ZF_REVIEW_PROMPT_FILE = previous;
    rmSync(dir, { recursive: true, force: true });
  }
});
