import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

import { percentile, summarize } from './ci-latency.mjs';

const fixture = JSON.parse(readFileSync(new URL('./ci-latency.fixture.json', import.meta.url), 'utf8'));

test('percentile is nearest-rank and null for no samples', () => {
  assert.equal(percentile([1, 2, 3, 10], 0.5), 2);
  assert.equal(percentile([1, 2, 3, 10], 0.9), 10);
  assert.equal(percentile([], 0.5), null);
});

test('summary skips in-progress runs and open PRs, prints minutes', () => {
  assert.equal(
    summarize({ time: '2026-12-11T10:30:00Z', ...fixture }),
    '2026-12-11T10:30:00Z\t4\t2.0\t10.0\t10.0\t20.0\t60.0',
  );
});
