import { spawnSync } from 'node:child_process';

function parseArgs(args) {
  let repo;
  let base;
  let head;
  for (let index = 0; index < args.length; index += 1) {
    const option = args[index];
    const value = args[index + 1];
    if (!value || value.startsWith('--')) throw new Error('usage: checkout-engine-paths-lint.mjs --repo <path> --base <ref> --head <ref>');
    if (option === '--repo') repo = value;
    else if (option === '--base') base = value;
    else if (option === '--head') head = value;
    else throw new Error(`unknown option: ${option}`);
    index += 1;
  }
  if (!repo || !base || !head) throw new Error('usage: checkout-engine-paths-lint.mjs --repo <path> --base <ref> --head <ref>');
  return { repo, base, head };
}

function git(repo, args) {
  const result = spawnSync('git', ['-C', repo, ...args], { encoding: 'utf8', maxBuffer: 128 * 1024 * 1024 });
  if (result.error) throw result.error;
  if (result.status !== 0) {
    const detail = result.stderr.trim();
    throw new Error(`git ${args.join(' ')} failed (rc=${result.status})${detail ? `: ${detail}` : ''}`);
  }
  return result.stdout.trimEnd();
}

function commit(repo, ref) {
  return git(repo, ['rev-parse', '--verify', '--end-of-options', `${ref}^{commit}`]);
}

function lint({ repo, base, head }) {
  const baseCommit = commit(repo, base);
  const headCommit = commit(repo, head);
  const parents = git(repo, ['rev-list', '--parents', '-n', '1', headCommit]).split(' ').slice(1);
  const diffBase = parents.length > 1 && baseCommit !== headCommit
    ? parents[0]
    : git(repo, ['merge-base', baseCommit, headCommit]);
  const diff = git(repo, [
    'diff', '--no-ext-diff', '--unified=0', diffBase, headCommit,
    '--', 'engine', ':!**/*.test.*',
  ]);
  const checkoutRelativeEnginePath = /\$\{[A-Za-z_][A-Za-z_0-9]*[^}]*\}"?\/engine\/|\$[A-Za-z_][A-Za-z_0-9]*"?\/engine\//;
  const liveArtifactEnginePath = /(\$\{live_artifact\}|\$live_artifact)\/engine\//;
  return diff.split(/\r?\n/).filter((line) => (
    line.startsWith('+')
    && !line.startsWith('++')
    && checkoutRelativeEnginePath.test(line)
    && !liveArtifactEnginePath.test(line)
  ));
}

try {
  const violations = lint(parseArgs(process.argv.slice(2)));
  if (violations.length > 0) {
    console.error(`engine diff adds checkout-relative engine paths:\n${violations.join('\n')}`);
    process.exitCode = 1;
  }
} catch (error) {
  console.error(error.message);
  process.exitCode = 2;
}
