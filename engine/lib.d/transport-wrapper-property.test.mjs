import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

const root = process.cwd();
const transportReverts = ['5f33deb94', 'c32ddb5ae'];

function sourceFor(path) {
  const probe = process.env.ZF_REVERT_PROBE_COMMIT ?? '';
  return transportReverts.some((prefix) => probe.startsWith(prefix))
    ? execFileSync('git', ['show', `${probe}^:${path}`], { encoding: 'utf8' })
    : readFileSync(join(root, path), 'utf8');
}

function generatedArguments() {
  let seed = 1633;
  const next = () => {
    seed = (Math.imul(seed, 1103515245) + 12345) >>> 0;
    return seed;
  };
  return Array.from({ length: 48 }, (_, index) => [
    'api',
    `repos/owner-${index % 7}/repo-${index}/issues/${next() % 5000}`,
    '--jq',
    `.[0].title == 'generated ${index} value ${next()}'`,
    `argument with spaces and $(value-${next()})`,
  ]);
}

function parseCalls(path) {
  const fields = readFileSync(path).toString('utf8').split('\0');
  const calls = [];
  let offset = 0;
  while (offset < fields.length - 1) {
    const count = Number(fields[offset++]);
    calls.push(fields.slice(offset, offset + count));
    offset += count;
  }
  return calls;
}

test('property: sourcing the GitHub transport wrapper preserves caller-provided gh stubs', () => {
  const fixture = join(tmpdir(), `transport-wrapper-property-${process.pid}-${Date.now()}`);
  const lib = join(fixture, 'engine', 'lib.d');
  const bin = join(fixture, 'bin');
  mkdirSync(lib, { recursive: true });
  mkdirSync(bin, { recursive: true });
  try {
    writeFileSync(join(lib, 'transport.sh'), sourceFor('engine/lib.d/transport.sh'));
    for (const path of ['issue-rest.sh', 'gh-tick-cache.sh', 'gh-budget.sh']) {
      writeFileSync(join(lib, path), readFileSync(join(root, 'engine/lib.d', path)));
    }
    writeFileSync(join(bin, 'gh'), '#!/usr/bin/env bash\nexit 0\n', { mode: 0o755 });

    const script = `
set -uo pipefail
GH_PROPERTY_LOG="$2"
PATH="$3:$PATH"
export GH_PROPERTY_LOG PATH
gh() {
  printf '%s\\0' "$#" >> "$GH_PROPERTY_LOG"
  printf '%s\\0' "$@" >> "$GH_PROPERTY_LOG"
}
source "$1"
shift 3
gh "$@"
`;
    const cases = generatedArguments();
    for (const [index, args] of cases.entries()) {
      const log = join(fixture, `call-${index}`);
      writeFileSync(log, '');
      const env = {
        ...process.env,
        ZF_AGENT_TEST_MODE: '1',
        AGENT_HOME: fixture,
        GH_CALL_TIMEOUT_SEC: '1',
        ZF_GH_RETRY_MAX_ATTEMPTS: '1',
      };
      const result = spawnSync('bash', ['-c', script, 'bash', join(lib, 'transport.sh'), log, bin, ...args], {
        cwd: root,
        encoding: 'utf8',
        env,
      });
      assert.equal(result.status, 0, result.stderr || result.stdout);
      assert.deepEqual(parseCalls(log), [args]);
    }
  } finally {
    rmSync(fixture, { recursive: true, force: true });
  }
});
