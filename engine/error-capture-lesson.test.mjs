import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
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
    assert.equal(runLessonLints({ repo, base, log: (line) => lines.push(line) }), 0);
    assert(lines.some((line) => line.includes('captured-command-error') && line.includes('verdict=would-fail') && line.includes('engine/new.sh:1')));
    assert(!lines.some((line) => line.includes('captured-command-error') && line.includes('engine/old.sh:1')));
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});
