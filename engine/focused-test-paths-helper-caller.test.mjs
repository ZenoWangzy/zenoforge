import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import test from 'node:test';

process.env.ZF_PACK_DIR = '';
process.env.ZF_CONFIG_ROOT = mkdtempSync(join(tmpdir(), 'focused-helper-config-'));
process.on('exit', () => rmSync(process.env.ZF_CONFIG_ROOT, { recursive: true, force: true }));
const { focusedTestPaths } = await import('./focused-test-paths.mjs');

test('keeps explicit related suites when helper caller coverage exists', () => {
  const root = mkdtempSync(join(tmpdir(), 'focused-helper-related-'));
  const git = (...args) => execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim();
  const files = {
    'engine/mac-autopilot/scheduler.d/health-release.sh': 'run_release_train() { printf old; }\n',
    'engine/mac-autopilot/scheduler.sh': 'source "$HERE/scheduler.d/health-release.sh"\nrun_release_train\n',
    'engine/mac-autopilot/scheduler.test.sh': '',
    'engine/mac-autopilot/release-lane-acquire-wait.test.sh': '',
    'engine/coord.test.sh': '',
  };
  try {
    for (const [path, content] of Object.entries(files)) {
      mkdirSync(dirname(join(root, path)), { recursive: true });
      writeFileSync(join(root, path), content);
    }
    git('init', '-q', '-b', 'main');
    git('config', 'user.name', 'fixture');
    git('config', 'user.email', 'fixture@example.invalid');
    git('add', '.');
    git('commit', '-qm', 'base');
    const baseRef = git('rev-parse', 'HEAD');
    writeFileSync(join(root, 'engine/mac-autopilot/scheduler.d/health-release.sh'), 'run_release_train() { printf new; }\n');
    git('add', '.');
    git('commit', '-qm', 'change release runner');

    assert.deepEqual(focusedTestPaths(
      ['engine/mac-autopilot/scheduler.d/health-release.sh'],
      new Set(git('ls-tree', '-r', '--name-only', 'HEAD').split('\n')),
      { baseRef, headRef: 'HEAD', cwd: root },
    ), [
      'engine/coord.test.sh',
      'engine/mac-autopilot/release-lane-acquire-wait.test.sh',
      'engine/mac-autopilot/scheduler.test.sh',
    ]);
  } finally { rmSync(root, { recursive: true, force: true }); }
});
