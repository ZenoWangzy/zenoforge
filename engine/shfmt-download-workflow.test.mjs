import assert from 'node:assert/strict';
import { chmodSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { delimiter, join } from 'node:path';
import { tmpdir } from 'node:os';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

const root = fileURLToPath(new URL('..', import.meta.url));
const workflowDirectory = join(root, '.github/workflows');
const workflowFiles = readdirSync(workflowDirectory)
  .filter((file) => /\.ya?ml$/.test(file))
  .sort()
  .map((file) => ({ file, source: readFileSync(join(workflowDirectory, file), 'utf8') }));

function runInstaller(t, checksumExit) {
  const sandbox = mkdtempSync(join(tmpdir(), 'zf-shfmt-'));
  t.after(() => rmSync(sandbox, { recursive: true, force: true }));
  const fakeBin = join(sandbox, 'bin');
  const destination = join(sandbox, 'runner-temp');
  const githubPath = join(sandbox, 'github-path');
  const curlArgsPath = join(sandbox, 'curl-args.json');
  const checksumArgsPath = join(sandbox, 'checksum-args.json');
  const checksumInputPath = join(sandbox, 'checksum-input.txt');
  mkdirSync(fakeBin);
  mkdirSync(destination);
  writeFileSync(githubPath, '');
  const fakeCurl = join(fakeBin, 'curl');
  const fakeChecksum = join(fakeBin, 'sha256sum');
  writeFileSync(fakeCurl, `#!/usr/bin/env node
const fs = require('node:fs');
const args = process.argv.slice(2);
fs.writeFileSync(process.env.SHFMT_CURL_ARGS, JSON.stringify(args));
fs.writeFileSync(args[args.indexOf('-o') + 1], 'shfmt fixture');
`);
  writeFileSync(fakeChecksum, `#!/usr/bin/env node
const fs = require('node:fs');
const args = process.argv.slice(2);
let input = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (chunk) => { input += chunk; });
process.stdin.on('end', () => {
  fs.writeFileSync(process.env.SHFMT_CHECKSUM_ARGS, JSON.stringify(args));
  fs.writeFileSync(process.env.SHFMT_CHECKSUM_INPUT, input);
  process.exit(Number(process.env.SHFMT_CHECKSUM_EXIT));
});
`);
  chmodSync(fakeCurl, 0o755);
  chmodSync(fakeChecksum, 0o755);
  const result = spawnSync('bash', [join(root, 'tools/install-shfmt.sh'), destination], {
    cwd: root,
    encoding: 'utf8',
    env: {
      ...process.env,
      PATH: `${fakeBin}${delimiter}${process.env.PATH ?? ''}`,
      GITHUB_PATH: githubPath,
      SHFMT_CURL_ARGS: curlArgsPath,
      SHFMT_CHECKSUM_ARGS: checksumArgsPath,
      SHFMT_CHECKSUM_INPUT: checksumInputPath,
      SHFMT_CHECKSUM_EXIT: String(checksumExit),
    },
  });
  return { result, destination, githubPath, curlArgsPath, checksumArgsPath, checksumInputPath };
}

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
});

test('installer sends curl retry options and validates the release checksum', (t) => {
  const harness = runInstaller(t, 0);
  assert.equal(harness.result.status, 0, harness.result.stderr);
  const curlArgs = JSON.parse(readFileSync(harness.curlArgsPath, 'utf8'));
  assert.deepEqual(curlArgs.slice(0, 6), ['-fsSL', '--retry', '5', '--retry-all-errors', '--retry-delay', '3']);
  assert.equal(curlArgs[6], '-o');
  assert.equal(curlArgs[7], join(harness.destination, 'shfmt'));
  assert.match(curlArgs.at(-1), /mvdan\/sh\/releases\/download\/v3\.14\.1\/shfmt_v3\.14\.1_linux_amd64$/);

  const checksumArgs = JSON.parse(readFileSync(harness.checksumArgsPath, 'utf8'));
  assert.deepEqual(checksumArgs, ['--check', '--status']);
  const [digest, binary] = readFileSync(harness.checksumInputPath, 'utf8').trimEnd().split(/  /);
  assert.match(digest, /^[a-f0-9]{64}$/);
  assert.equal(binary, join(harness.destination, 'shfmt'));
  assert.equal(readFileSync(binary, 'utf8'), 'shfmt fixture');
  assert.equal(readFileSync(harness.githubPath, 'utf8'), `${harness.destination}\n`);
});

test('installer does not add shfmt to PATH when checksum verification fails', (t) => {
  const harness = runInstaller(t, 1);
  assert.notEqual(harness.result.status, 0);
  assert.equal(readFileSync(harness.githubPath, 'utf8'), '');
});
