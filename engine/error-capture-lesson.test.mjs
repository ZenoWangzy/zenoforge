import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync, spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { capturedErrorFailures, runLessonLints } from './lesson-lints.mjs';

const scan = (source) => capturedErrorFailures(['engine/fixture.sh'], () => source);

const badCapture = [
  'if ! detail="$(command 2>&1)"; then',
  '  say "failed"',
  'fi',
].join('\n');

const goodCapture = [
  'if ! detail="$(command 2>&1)"; then',
  '  say "failed: $detail"',
  'fi',
].join('\n');

function shellLintRepo() {
  const repo = mkdtempSync(path.join(os.tmpdir(), 'captured-error-scope-'));
  const git = (...args) => execFileSync('git', ['-C', repo, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  const write = (file, contents) => {
    mkdirSync(path.dirname(path.join(repo, file)), { recursive: true });
    writeFileSync(path.join(repo, file), contents);
  };
  write('lessons/recurrence-ranking.json', '{"ranking":[]}');
  write('engine/captured-error-baseline.txt', '');
  write('engine/changed.sh', goodCapture);
  write('engine/unchanged.sh', 'if ! detail="$(other-command 2>&1)"; then\n  say "failed"\nfi\n');
  git('init', '-q');
  git('config', 'user.name', 'Lesson lint test');
  git('config', 'user.email', 'lesson-lint-test@example.invalid');
  git('add', '.');
  git('commit', '-qm', 'base');
  const base = git('rev-parse', 'HEAD').trim();
  write('engine/changed.sh', badCapture);
  git('add', 'engine/changed.sh');
  git('commit', '-qm', 'change one shell file');
  return { repo, base, cleanup: () => rmSync(repo, { recursive: true, force: true }) };
}

function fakeShfmt(root) {
  const bin = path.join(root, 'bin');
  const counter = path.join(root, 'shfmt-count');
  mkdirSync(bin, { recursive: true });
  const executable = path.join(bin, 'shfmt');
  writeFileSync(executable, '#!/bin/sh\nprintf x >> "$SHFMT_COUNT"\nprintf \'{"Stmts":[]}\\n\'\n');
  chmodSync(executable, 0o755);
  return { bin, counter };
}

function shfmtCount(counter) {
  try {
    return readFileSync(counter, 'utf8').length;
  } catch (error) {
    if (error.code === 'ENOENT') return 0;
    throw error;
  }
}

function runLessonLintCli(fixture, shfmt, cacheDir, allShellFiles) {
  const args = [
    fileURLToPath(new URL('./lesson-lints.mjs', import.meta.url)),
    '--repo', fixture.repo,
    '--base', fixture.base,
    '--head', 'HEAD',
  ];
  if (allShellFiles) args.push('--all-shell-files');
  return spawnSync(process.execPath, args, {
    encoding: 'utf8',
    env: {
      ...process.env,
      PATH: `${shfmt.bin}${path.delimiter}${process.env.PATH ?? ''}`,
      SHFMT_COUNT: shfmt.counter,
      ZF_CAPTURED_ERROR_CACHE_DIR: cacheDir,
    },
  });
}

test('captured command errors reach an unconditional log on the failure path', () => {
  assert.deepEqual(scan(badCapture), ['engine/fixture.sh:1']);
  assert.deepEqual(scan(goodCapture), []);
  assert.deepEqual(scan([
    'if detail="$(command 2>&1)"; then',
    '  say "$detail"',
    'else',
    '  say "failed"',
    'fi',
  ].join('\n')), ['engine/fixture.sh:1']);
  assert.deepEqual(scan([
    'if ! detail="$(command 2>&1)"; then',
    '  [[ "$detail" == *budget* ]] && say "$detail"',
    '  say "failed"',
    'fi',
  ].join('\n')), ['engine/fixture.sh:1']);
  assert.deepEqual(scan([
    'if ! detail="$(command 2>&1)"; then',
    '  printf "%s\\n" "${detail}"',
    'fi',
  ].join('\n')), []);
  assert.deepEqual(scan([
    'if ! detail="$(command 2>&1)"; then',
    '  if condition; then return 1; fi',
    '  say "$detail"',
    'fi',
  ].join('\n')), ['engine/fixture.sh:1']);
  assert.deepEqual(scan('detail="$(command 2>&1)"\nsay "done"\n'), []);
  assert.deepEqual(scan([
    'if detail="$(command 2>&1)"; then return 0; fi',
    'say "failed"',
    'return 1',
  ].join('\n')), ['engine/fixture.sh:1']);
});

test('the reason for deliberately dropping an error must be explicit and nonempty', () => {
  assert.deepEqual(scan([
    'if ! detail="$(command 2>&1)"; then',
    '  # error-dropped: the caller already records the error',
    '  say "failed"',
    'fi',
  ].join('\n')), []);
  assert.deepEqual(scan([
    'if ! detail="$(command 2>&1)"; then',
    '  # error-dropped:',
    '  say "failed"',
    'fi',
  ].join('\n')), ['engine/fixture.sh:1']);
  assert.deepEqual(scan([
    'if ! detail="$(command 2>&1)"; then',
    '  say "failed"',
    '  # error-dropped: the caller already records the error',
    'fi',
  ].join('\n')), []);
});

test('failure blocks can log a redirected error or handle a failed assignment', () => {
  assert.deepEqual(scan([
    'if command 2>"$error_file"; then',
    '  say "done"',
    'else',
    '  detail="$(<"$error_file")"',
    '  say "failed: $detail"',
    'fi',
  ].join('\n')), []);
  assert.deepEqual(scan([
    'detail="$(command 2>&1)" || {',
    '  say "failed: $detail"',
    '}',
  ].join('\n')), []);
  assert.deepEqual(scan([
    'detail="$(command 2>&1)" || {',
    '  say "failed"',
    '}',
  ].join('\n')), ['engine/fixture.sh:1']);
  assert.deepEqual(scan([
    'detail="$(command 2>&1)" || status=$?',
    'if (( status != 0 )); then say "failed: $detail"; fi',
  ].join('\n')), []);
  assert.deepEqual(scan([
    'if ! command 2>"$error_file"; then',
    '  detail="$(cat "$error_file")"',
    '  say "failed"',
    'fi',
  ].join('\n')), ['engine/fixture.sh:2']);
});

test('a captured stderr file must reach the failure log even when another condition logs it', () => {
  const source = [
    'if command >"$error_file" 2>&1; then status=0; else status=$?; fi',
    'detail="$(<"$error_file")"',
    'if (( status == 0 )); then',
    '  say "done"',
    'else',
    '  [[ "$detail" == *budget* ]] && say "$detail"',
    '  say "failed"',
    'fi',
  ].join('\n');
  assert.deepEqual(scan(source), ['engine/fixture.sh:2']);
  assert.deepEqual(scan(source.replace('  say "failed"', '  say "failed: $detail"')), []);
});

test('the changed-file baseline observes only hits above the recorded count', () => {
  const repo = mkdtempSync(path.join(os.tmpdir(), 'captured-error-lint-'));
  const git = (...args) => execFileSync('git', ['-C', repo, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  const write = (file, contents) => {
    mkdirSync(path.dirname(path.join(repo, file)), { recursive: true });
    writeFileSync(path.join(repo, file), contents);
  };
  try {
    write('lessons/recurrence-ranking.json', '{"ranking":[]}');
    write('engine/captured-error-baseline.txt', '1\tengine/old.sh\n');
    write('engine/old.sh', badCapture);
    write('engine/new.sh', goodCapture);
    git('init', '-q');
    git('config', 'user.name', 'Lesson lint test');
    git('config', 'user.email', 'lesson-lint-test@example.invalid');
    git('add', '.');
    git('commit', '-qm', 'base');
    const base = git('rev-parse', 'HEAD').trim();
    write('engine/old.sh', `${badCapture}\nprintf 'changed\\n'\n`);
    write('engine/new.sh', badCapture);
    git('add', '.');
    git('commit', '-qm', 'head');
    const lines = [];
    assert.equal(runLessonLints({ repo, base, allShellFiles: false, log: (line) => lines.push(line) }), 0);
    assert(lines.some((line) => line.includes('captured-command-error') && line.includes('verdict=would-fail') && line.includes('engine/new.sh:1')));
    assert(!lines.some((line) => line.includes('captured-command-error') && line.includes('engine/old.sh:1')));
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});

test('changed shell scope and content cache avoid repeated shfmt parses', () => {
  const fixture = shellLintRepo();
  const root = mkdtempSync(path.join(os.tmpdir(), 'captured-error-cache-'));
  const shfmt = fakeShfmt(root);
  const cacheDir = path.join(root, 'cache');
  try {
    const firstRun = runLessonLintCli(fixture, shfmt, cacheDir, false);
    assert.equal(firstRun.status, 0, firstRun.stderr);
    assert.equal(shfmtCount(shfmt.counter), 1, 'only the changed shell file is parsed');
    const secondRun = runLessonLintCli(fixture, shfmt, cacheDir, false);
    assert.equal(secondRun.status, 0, secondRun.stderr);
    assert.equal(shfmtCount(shfmt.counter), 1, 'the second run reuses the content parse');
  } finally {
    fixture.cleanup();
    rmSync(root, { recursive: true, force: true });
  }
});

test('the explicit all-shell flag scans the complete engine tree', () => {
  const fixture = shellLintRepo();
  const root = mkdtempSync(path.join(os.tmpdir(), 'captured-error-all-shells-'));
  const shfmt = fakeShfmt(root);
  try {
    const result = runLessonLintCli(fixture, shfmt, path.join(root, 'cache'), true);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(shfmtCount(shfmt.counter), 2, 'the all-shell flag parses changed and unchanged shell files');
  } finally {
    fixture.cleanup();
    rmSync(root, { recursive: true, force: true });
  }
});

test('direct lesson-lint calls require an explicit shell scan scope', () => {
  assert.throws(
    () => runLessonLints({ repo: process.cwd(), base: 'HEAD', log: () => {} }),
    /allShellFiles must be a boolean/,
  );
});
