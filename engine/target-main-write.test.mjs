import assert from 'node:assert/strict';
import { readdir, readFile, stat } from 'node:fs/promises';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const humanMainWrite = new Map([
  ['tools/quick-land.sh', ['git push --porcelain origin HEAD:main']],
]);

async function sourceFiles(directory) {
  const entries = await readdir(path.join(root, directory), { withFileTypes: true });
  const paths = await Promise.all(entries.map(async (entry) => {
    const relative = path.posix.join(directory, entry.name);
    if (entry.isDirectory()) return sourceFiles(relative);
    if (!entry.isFile() || /\.test\./.test(entry.name)) return [];
    const file = path.join(root, relative);
    const executableScript = Boolean((await stat(file)).mode & 0o111) && (await readFile(file, 'utf8')).startsWith('#!');
    const promptText = /\.(?:md|json)$/.test(entry.name) && !relative.startsWith('engine/vendor/');
    return /\.(?:sh|bash|mjs|cjs|js|ts|tsx|jsx|py)$/.test(entry.name) || promptText || executableScript ? [relative] : [];
  }));
  return paths.flat();
}

function writesMain(line, mainDefaultVariables) {
  if (/^\s*#/.test(line)) return false;
  return line.split(/\s*(?:\|\|?|&&|;|\bthen\b|\bdo\b)\s*/)
    .some((command) => writesMainCommand(command, mainDefaultVariables));
}

function writesMainCommand(command, mainDefaultVariables) {
  const git = command.match(/\bgit(?=\s)/);
  if (!git) return false;
  const words = command.slice(git.index).replace(/\s+(?:\d?>|&>|\|).*$/, '')
    .match(/(?:[^\s"'\x60]+|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')+/g) ?? [];
  let index = 1;
  const globalOptionValues = new Set(['-C', '-c', '--git-dir', '--work-tree', '--namespace', '--config-env']);
  while (words[index]?.startsWith('-')) {
    const option = words[index++];
    if (globalOptionValues.has(option)) index += 1;
  }
  if (words[index] !== 'push') return false;
  const args = words.slice(index + 1).map((word) => word.replace(/(['"])(.*?)\1/g, '$2'));
  if (args.includes('--all') || args.includes('--mirror')) return true;
  const optionValues = new Set(['-o', '--push-option', '--receive-pack', '--exec', '--repo']);
  const positionals = [];
  for (let arg = 0; arg < args.length; arg += 1) {
    if (optionValues.has(args[arg])) arg += 1;
    else if (!args[arg].startsWith('-')) positionals.push(args[arg]);
  }
  const refspecs = args.some((arg) => arg === '--repo' || arg.startsWith('--repo=')) ? positionals : positionals.slice(1);
  if (refspecs.some((refspec) => {
    const destination = refspec.replace(/^\+/, '').replace(/^.*:(?![^{}]*\})/, '');
    return /^(?:refs\/heads\/)?main(?=$|[\s"'\x60.,;)}\]])/.test(destination)
      || /\$\{[^}]*:-\s*["']?(?:refs\/heads\/)?main(?:["']?\}|\b)/.test(destination)
      || [...mainDefaultVariables].some((variable) => new RegExp(`^(?:refs/heads/)?\\$\\{?${variable}(?:\\[@\\])?(?:\\}|\\b)`).test(destination));
  })) return true;
  if (refspecs.length || args.includes('--tags')) return false;
  return /(?:^|[({\[=,:])\s*(?:(?:if|elif|!|command|exec|time)\s+|[A-Za-z_]\w*=(?:"[^"]*"|'[^']*'|[^\s]+)\s+)*['"\x60]?\s*$/.test(command.slice(0, git.index));
}

function mainDefaultVariables(content) {
  const variables = new Set();
  for (const match of content.matchAll(/(?:^|\n)\s*(?:(?:local|export)\s+(?:-[A-Za-z]+\s+)?|declare\s+-[A-Za-z]+\s+|typeset\s+-[A-Za-z]+\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\+?=\s*(?:\(([^)]*)\)|([^\n]*))/g)) {
    const value = (match[2] ?? match[3] ?? '').trim().replace(/^(['"])(.*)\1$/, '$2');
    if (/(?:^|[\s:=/])(?:refs\/heads\/)?main(?=$|[\s"'/:}])/.test(value)
      || /:-\s*["']?(?:refs\/heads\/)?main(?:["']?\}|\b)/.test(value)) variables.add(match[1]);
  }
  return variables;
}

function pushLines(content) {
  const lines = content.replace(/\\\r?\n/g, ' ').split('\n');
  return lines.flatMap((line, index) => /\bgit\b.*\bpush\b/.test(line)
    ? [{ line, context: [lines[index - 1] ?? '', line, lines[index + 1] ?? ''].join(' ') }]
    : []);
}

function unexpectedMainWrites(file, content) {
  const allowed = humanMainWrite.get(file) ?? [];
  const normalized = content.replace(/\\\r?\n/g, ' ');
  const variables = mainDefaultVariables(normalized);
  const promptText = /\.(?:md|json)$/.test(file);
  return pushLines(normalized).filter(({ line, context }) => {
    if (promptText && /\bgit\s+push[^\n"']*\*/.test(line)) return false;
    if (promptText && /\b(?:cannot|can't|must not|do not|don't|never|prohibited|forbidden)\b.{0,180}\bgit\s+push\b/i.test(context)) return false;
    if (!writesMain(line, variables)) return false;
    const command = line.match(/\bgit\s+push\b.*?(?=\s+(?:\d?>|&>|&&|\|\||;)|\)|$)/)?.[0]?.trim();
    return !command || !allowed.includes(command);
  }).map(({ line }) => line);
}

test('factory target writes publish through PR branches or the merge queue', async () => {
  for (const line of ['git push', 'git push origin', 'git push -q origin', 'git status; git push origin']) {
    assert.ok(writesMain(line, new Set()), `implicit push was not treated as a target-main write: ${line}`);
  }
  assert.equal(writesMain('git push -u origin "$topic_branch"', new Set()), false);

  for (const line of [
    'git -C "$repo" push origin HEAD:main',
    'git push origin +refs/heads/main',
    'git push origin +main',
    'git push origin HEAD:refs/heads/"main"',
    'git push origin HEAD:refs/heads/m"ai"n',
    'git -c core.sshCommand="ssh -i key" push origin main',
    'git push origin "${branch:-main}"',
    'SAFE=1 git push origin',
    'git push origin | cat',
    'git status | git push origin main',
  ]) assert.ok(writesMain(line, new Set()), line);
  assert.ok(writesMain('git push origin HEAD:"$branch"', new Set(['branch'])));
  assert.ok(writesMain('git push origin HEAD:refs/heads/"$branch"', new Set(['branch'])));
  for (const line of [
    'git -C "$repo" show "origin/main:pre-push-guard.sh"',
    'git -C "$repo" stash push -u',
    'printf "%s" "${err:-git push failed}"',
    'git merge --no-edit origin/main then push',
    'git push origin "$head:$rescue_ref"',
    'git push origin refs/heads/main:refs/heads/topic',
    'git push origin +refs/heads/main:refs/heads/topic',
    'git push origin HEAD:refs/heads/"main-topic"',
    'git push --tags origin',
  ]) assert.equal(writesMain(line, new Set(['head'])), false, line);


  const files = [...await sourceFiles('engine'), ...await sourceFiles('tools')];
  assert.ok(files.includes('engine/factory/common.md'));
  assert.ok(unexpectedMainWrites('engine/factory/common.md', 'Use `git push origin main`').length > 0);
  assert.deepEqual(unexpectedMainWrites('engine/prompts/triage.md', 'You cannot run `git push`'), []);
  assert.deepEqual(unexpectedMainWrites('engine/prompts/agent-settings.json', '"Bash(git push*)"'), []);
  const violations = [];

  for (const file of files) {
    const content = await readFile(path.join(root, file), 'utf8');
    violations.push(...unexpectedMainWrites(file, content).map((line) => `${file}: ${line.trim()}`));
  }

  assert.deepEqual(violations, []);
});
