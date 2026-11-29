import assert from 'node:assert/strict';
import test from 'node:test';

import { findAdrNumberCollisions } from './check-pr-adr-numbers.mjs';

const addedPr = (number, filename) => ({ number, files: [{ filename, status: 'added' }] });

test('new ADR numbers avoid main and earlier open PRs while edits and fresh numbers pass', () => {
  assert.deepEqual(findAdrNumberCollisions({
    addedFiles: ['docs/adr/0013-new-decision.md'],
    mainFiles: ['docs/adr/0013-existing-decision.md'],
    openPullRequests: [],
    currentPullRequestNumber: 1842,
  }), [
    'ADR number 0013 is already used by docs/adr/0013-existing-decision.md on origin/main',
  ]);

  assert.deepEqual(findAdrNumberCollisions({
    addedFiles: ['docs/adr/0014-new-decision.md'],
    mainFiles: [],
    openPullRequests: [addedPr(1806, 'docs/adr/0014-earlier-decision.md')],
    currentPullRequestNumber: 1842,
  }), [
    'ADR number 0014 is already added by open PR #1806 (docs/adr/0014-earlier-decision.md)',
  ]);

  assert.deepEqual(findAdrNumberCollisions({
    addedFiles: ['docs/adr/0014-earlier-decision.md'],
    mainFiles: [],
    openPullRequests: [addedPr(1842, 'docs/adr/0014-later-decision.md')],
    currentPullRequestNumber: 1806,
  }), []);

  assert.deepEqual(findAdrNumberCollisions({
    addedFiles: ['docs/adr/0015-fresh-decision.md'],
    mainFiles: ['docs/adr/0013-existing-decision.md'],
    openPullRequests: [addedPr(1806, 'docs/adr/0014-earlier-decision.md')],
    currentPullRequestNumber: 1842,
  }), []);

  assert.deepEqual(findAdrNumberCollisions({
    addedFiles: [],
    mainFiles: ['docs/adr/0013-existing-decision.md'],
    openPullRequests: [addedPr(1806, 'docs/adr/0013-earlier-edit.md')],
    currentPullRequestNumber: 1842,
  }), []);
});
