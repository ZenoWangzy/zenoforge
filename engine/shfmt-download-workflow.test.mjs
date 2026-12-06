import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

const root = fileURLToPath(new URL('..', import.meta.url));
const workflowDirectory = join(root, '.github/workflows');
const workflowFiles = readdirSync(workflowDirectory)
  .filter((file) => /\.ya?ml$/.test(file))
  .sort()
  .map((file) => ({ file, source: readFileSync(join(workflowDirectory, file), 'utf8') }));

test('workflow shfmt installs use the shared retry and checksum path', () => {
  const installs = workflowFiles
    .map(({ file, source }) => [file, source.match(/bash tools\/install-shfmt\.sh "\$RUNNER_TEMP"/g)?.length ?? 0])
    .filter(([, count]) => count > 0);

  assert.deepEqual(installs, [
    ['comment-ratchet.yml', 1],
    ['engine-tests.yml', 3],
  ]);

  for (const { file, source } of workflowFiles) {
    const shellLines = source.replace(/\\\r?\n[ \t]*/g, ' ').split(/\r?\n/);
    const inlineDownloads = shellLines.filter((line) => /\b(?:curl|wget)\b/.test(line) && /(?:shfmt|mvdan\/sh)/.test(line));
    assert.deepEqual(inlineDownloads, [], `${file} must use the shared shfmt installer`);
    assert.doesNotMatch(source, /mvdan\/sh\/releases\/download\//, `${file} must not download shfmt directly`);
  }

  const installer = readFileSync(join(root, 'tools/install-shfmt.sh'), 'utf8');
  assert.match(installer, /curl -fsSL --retry 5 --retry-all-errors --retry-delay 3/);
  assert.match(installer, /sha256sum --check --status/);
  assert.match(installer, /76e77641faa025814b77f153b29796b8e6fa2fca03e0c76a691608b86c7ea7bf/);
});
