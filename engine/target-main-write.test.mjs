import assert from 'node:assert/strict';
import { readdir, readFile, stat } from 'node:fs/promises';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const humanMainWrite = new Map([
  ['tools/quick-land.sh', ['git push -q origin HEAD:main']],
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
  return line.split(/\s*(?:\|\||&&|;|\bthen\b|\bdo\b)\s*/)
    .some((command) => writesMainCommand(command, mainDefaultVariables));
}

function writesMainCommand(command, mainDefaultVariables) {
  if (!/\bgit\b.*\bpush\b/.test(command)) return false;
  if (/HEAD:(?:main|refs\/heads\/main)|refs\/heads\/main(?::|\b)/.test(command)) return true;
  if (/(?:^|[\s"'])main(?=[:\s"'\x60.,;)}\]]|$)/.test(command)) return true;
  if (/(?:^|\s)--(?:all|mirror)(?:\s|$)/.test(command)) return true;
  if ([...mainDefaultVariables].some((variable) => new RegExp(`(?:HEAD:|refs/heads/)?\\$\\{?${variable}(?:\\[@\\])?(?:\\}|\\b)`).test(command))) return true;

  const push = command.match(/\bgit\b.*?\bpush\b/);
  const argsText = command.slice(push.index + push[0].length).replace(/\s+(?:\d?>|&>).*$/, '');
  const args = argsText.match(/"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\S+/g) ?? [];
  const optionValues = new Set(['-o', '--push-option', '--receive-pack', '--exec', '--repo']);
  const positionals = [];
  for (let index = 0; index < args.length; index += 1) {
    if (optionValues.has(args[index])) {
      index += 1;
    } else if (!args[index].startsWith('-')) {
      positionals.push(args[index]);
    }
  }
  return positionals.length < 2;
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
    const command = line.match(/\bgit\s+push\b.*?(?=\s+(?:\d?>|&>|&&|\|\||;)|$)/)?.[0]?.trim();
    return !command || !allowed.includes(command);
  }).map(({ line }) => line);
}

test('factory target writes publish through PR branches or the merge queue', async () => {
  for (const line of ['git push', 'git push origin', 'git push -q origin', 'git status; git push origin']) {
    assert.ok(writesMain(line, new Set()), `implicit push was not treated as a target-main write: ${line}`);
  }
  assert.equal(writesMain('git push -u origin "$topic_branch"', new Set()), false);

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
