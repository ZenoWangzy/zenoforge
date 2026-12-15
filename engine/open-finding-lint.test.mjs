import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { formatLintRefusal, runLessonLints, lessonLintRegistry } from './lesson-lints.mjs';
import { formalDocPath, openFindingFailures, openFindingLint } from './open-finding-lint.mjs';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const readme = 'engine/formal/demo/README.md';
const openSection = '# Demo model\n\n## Finding F9 (open, product code untouched)\n\nThe lease is never freed.\n\n## Scope\n\nOne ticket.\n';

function withDir(run) {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'open-finding-'));
  try {
    return run(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function writeIn(dir, file, text) {
  mkdirSync(path.dirname(path.join(dir, file)), { recursive: true });
  writeFileSync(path.join(dir, file), text);
}

test('an open finding section without an issue number is refused with file, finding and fix; adding #<n> passes', () => withDir((dir) => {
  const read = (file) => readFileSync(path.join(dir, file), 'utf8');
  writeIn(dir, readme, openSection);
  const hits = openFindingFailures([readme], read);
  assert.equal(hits.length, 1);
  assert(hits[0].includes(readme));
  assert(hits[0].includes('Finding F9 (open'));
  const refusal = formatLintRefusal(openFindingLint.alternative, hits[0]);
  assert(refusal.includes('open an issue and cite it here, or mark the finding fixed with its PR'));

  writeIn(dir, readme, openSection.replace('(open, product code untouched)', '(open, product code untouched): #3481'));
  assert.deepEqual(openFindingFailures([readme], read), []);
  writeIn(dir, readme, openSection.replace('never freed.', 'never freed (#3481).'));
  assert.deepEqual(openFindingFailures([readme], read), []);
}));

test('only the open finding section counts: a later section, a fixed heading and other files are ignored', () => withDir((dir) => {
  const read = (file) => readFileSync(path.join(dir, file), 'utf8');
  writeIn(dir, readme, openSection.replace('One ticket.', 'See #3481.'));
  assert.equal(openFindingFailures([readme], read).length, 1);
  writeIn(dir, readme, openSection.replace('(open, product code untouched)', '(fixed, PR #3508)'));
  assert.deepEqual(openFindingFailures([readme], read), []);
  writeIn(dir, 'engine/formal/demo/notes.md', openSection);
  assert.deepEqual(openFindingFailures(['engine/formal/demo/notes.md', 'engine/formal/gone/README.md'], read), []);
  assert(formalDocPath('engine/formal/demo/SKILL.md'));
  assert(!formalDocPath('engine/formal/demo/notes.md'));
}));

test('headings inside code fences neither start nor end an open finding section', () => withDir((dir) => {
  const read = (file) => readFileSync(path.join(dir, file), 'utf8');
  const fenced = '```\n## Finding F1 (open)\n```\n';
  writeIn(dir, readme, fenced);
  assert.deepEqual(openFindingFailures([readme], read), []);
  writeIn(dir, readme, openSection.replace('The lease', '```sh\n# run it\n```\nSee #3481. The lease'));
  assert.deepEqual(openFindingFailures([readme], read), []);
  writeIn(dir, readme, openSection.replace('The lease', '```sh\n# run it\n```\nThe lease'));
  assert.equal(openFindingFailures([readme], read).length, 1);
}));

test('the registered lint fails a diff that adds an open finding without an issue number', () => withDir((dir) => {
  const git = (...args) => execFileSync('git', ['-C', dir, ...args], { stdio: 'ignore' });
  writeIn(dir, 'lessons/recurrence-ranking.json', JSON.stringify({ ranking: [] }));
  git('init', '-q');
  git('config', 'user.name', 'Finding lint test');
  git('config', 'user.email', 'finding-lint-test@example.invalid');
  git('add', '.');
  git('commit', '-qm', 'base');
  const base = execFileSync('git', ['-C', dir, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
  writeIn(dir, readme, openSection);
  git('add', '.');
  git('commit', '-qm', 'head');
  const lines = [];
  assert(lessonLintRegistry.includes(openFindingLint));
  runLessonLints({ repo: dir, base, head: 'HEAD', allShellFiles: false, log: (line) => lines.push(line) });
  const hits = lines.filter((line) => line.includes(`incident_class=${openFindingLint.classTag} verdict=fail`));
  assert.equal(hits.length, 1);
  assert(hits[0].includes(readme));
}));

test('every open finding section in the engine formal docs cites an issue', () => {
  const files = readdirSync(path.join(repoRoot, 'engine/formal'), { recursive: true }).map((file) => `engine/formal/${file}`);
  assert(files.some(formalDocPath));
  assert.deepEqual(openFindingFailures(files, (file) => readFileSync(path.join(repoRoot, file), 'utf8')), []);
});
