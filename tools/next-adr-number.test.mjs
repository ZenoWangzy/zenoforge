import assert from 'node:assert/strict';
import test from 'node:test';

import { nextAdrNumber } from './next-adr-number.mjs';

test('allocates after numbered ADRs on main and in every open PR', () => {
  assert.equal(nextAdrNumber({
    mainFiles: ['docs/adr/0065-main-decision.md'],
    openPullRequests: [
      { files: [{ path: 'docs/adr/0066-first-open-decision.md', changeType: 'ADDED' }] },
      { files: [{ path: 'docs/adr/0067-second-open-decision.md', changeType: 'ADDED' }] },
    ],
  }), '0068');
});
