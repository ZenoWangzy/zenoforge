import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

const root = process.cwd();
const schedulerReverts = ['d325c25d9', 'a62e7b746'];

function sourceFor(path) {
  const probe = process.env.ZF_REVERT_PROBE_COMMIT ?? '';
  return schedulerReverts.some((prefix) => probe.startsWith(prefix))
    ? execFileSync('git', ['show', `${probe}^:${path}`], { encoding: 'utf8' })
    : readFileSync(join(root, path), 'utf8');
}

function generatedDirectories(base) {
  let seed = 1708;
  const next = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed;
  };
  const directories = [undefined, ''];
  for (let index = 0; index < 24; index += 1) {
    const directory = join(base, `scope-${index}-${next().toString(16)}`);
    mkdirSync(directory, { recursive: true });
    writeFileSync(join(directory, 'gh-key-cache.sh'), `printf '%s' '${index}' > "$SCOPE_MARKER"\ngh_key_cache_repo() { :; }\n`);
    directories.push(directory);
  }
  return directories;
}

test('property: standalone merge-lane loads its shared library with unset, empty, or configured scope paths', () => {
  const fixture = join(tmpdir(), `scheduler-scope-property-${process.pid}-${Date.now()}`);
  const schedulerDir = join(fixture, 'engine', 'mac-autopilot', 'scheduler.d');
  const engineLib = join(fixture, 'engine', 'lib.d');
  mkdirSync(schedulerDir, { recursive: true });
  mkdirSync(engineLib, { recursive: true });
  try {
    writeFileSync(join(schedulerDir, 'merge-lane.sh'), sourceFor('engine/mac-autopilot/scheduler.d/merge-lane.sh'));
    for (const path of ['ci-stuck-unqueued.sh', 'pr-body.sh']) {
      writeFileSync(join(schedulerDir, path), readFileSync(join(root, 'engine/mac-autopilot/scheduler.d', path)));
    }
    writeFileSync(join(engineLib, 'gh-key-cache.sh'), readFileSync(join(root, 'engine/lib.d/gh-key-cache.sh')));
    const cases = generatedDirectories(join(fixture, 'generated'));
    const script = `
set -uo pipefail
source "$1"
CFG='{}'
jqf() { return 1; }
run_merge_lane_pass >/dev/null 2>&1 || :
declare -F gh_key_cache_repo >/dev/null || exit 91
if [[ -n "$2" ]]; then [[ "$(cat "$2")" == "$3" ]]; fi
`;
    for (const [index, directory] of cases.entries()) {
      const marker = directory ? join(fixture, `marker-${index}`) : '';
      const expected = directory ? String(index - 2) : '';
      const env = { ...process.env };
      delete env.SCHEDULER_SCOPE_LIB_DIR;
      if (directory !== undefined) env.SCHEDULER_SCOPE_LIB_DIR = directory;
      if (marker) env.SCOPE_MARKER = marker;
      const result = spawnSync('bash', ['-c', script, 'bash', join(schedulerDir, 'merge-lane.sh'), marker, expected], {
        cwd: fixture,
        encoding: 'utf8',
        env,
      });
      assert.equal(result.status, 0, `scope case ${index}: ${result.stderr || result.stdout}`);
      if (marker) assert.equal(readFileSync(marker, 'utf8'), expected);
    }
  } finally {
    rmSync(fixture, { recursive: true, force: true });
  }
});
