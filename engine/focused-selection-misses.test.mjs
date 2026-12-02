import assert from 'node:assert/strict';
import test from 'node:test';

import { focusedSelectionMissReport, recordFocusedSelection } from './focused-selection-misses.mjs';

const sha = 'a'.repeat(40);
const mainSha = 'b'.repeat(40);
const selection = recordFocusedSelection({
  sha,
  pr: 2228,
  changedPaths: ['engine/source.sh'],
  selectedTests: ['engine/selected.test.sh'],
});
const base = {
  last_green_at: '2026-11-30T00:00:00Z',
  merged_prs: [{ number: 2228, head_sha: sha, merged_at: '2026-12-01T00:00:00Z' }],
  selections: [selection],
  related_tests: { 'engine/source.sh': ['engine/selected.test.sh'] },
};

test('a confirmed failure outside the selection is one miss with a related-tests line', () => {
  const report = focusedSelectionMissReport({
    ...base,
    failures: [{ pr: 2228, main_sha: mainSha, test: 'engine/failing.test.sh', rerun_conclusion: 'failure' }],
  });
  assert.equal(report.miss_count, 1);
  assert.equal(report.per_pr[0].miss_rate, 1);
  assert.equal(report.misses[0].suggested_mapping_line,
    '  "engine/source.sh": ["engine/selected.test.sh", "engine/failing.test.sh"]');
});

test('a selection containing the failed test has no miss', () => {
  const report = focusedSelectionMissReport({
    ...base,
    selections: [recordFocusedSelection({ ...selection, selectedTests: ['engine/failing.test.sh'] })],
    failures: [{ pr: 2228, main_sha: mainSha, test: 'engine/failing.test.sh', rerun_conclusion: 'failure' }],
  });
  assert.equal(report.miss_count, 0);
  assert.equal(report.per_pr[0].miss_rate, 0);
});

test('a failure that passes on rerun is excluded', () => {
  const report = focusedSelectionMissReport({
    ...base,
    failures: [{ pr: 2228, main_sha: mainSha, test: 'engine/failing.test.sh', rerun_conclusion: 'success' }],
  });
  assert.equal(report.failure_count, 0);
  assert.equal(report.miss_count, 0);
  assert.equal(report.per_pr[0].miss_rate, 0);
});
