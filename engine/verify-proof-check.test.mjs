import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

import { checkProof } from './verify-proof-check.mjs';

const HEAD = 'a'.repeat(40);
const plan = { matched_features: ['login', 'chat'] };
const row = (feature_id, status = 'PASS') => ({ feature_id, status });
const proof = (over = {}) => JSON.stringify({ source_sha: HEAD, features: [row('login'), row('chat')], ...over });
const performance = (over = {}) => ({
  first_paint_ms: 100,
  largest_contentful_paint_ms: 400,
  js_heap_used_mb: 80,
  long_task_count: 0,
  run_count: 5,
  error_count: 0,
  work_count: 3,
  ...over,
});
const performanceProof = (over = {}) => JSON.stringify({
  source_sha: HEAD,
  features: [
    { ...row('login'), performance: performance(over.login) },
    { ...row('chat'), performance: performance(over.chat) },
  ],
});
const budgetEntry = (over = {}) => ({
  basis: 'Measured fixture values across five completed runs.',
  first_paint_ms: 200,
  largest_contentful_paint_ms: 600,
  js_heap_used_mb: 100,
  long_task_count: 1,
  ...over,
});
const performanceBudgets = (over = {}) => JSON.stringify({ default: budgetEntry(), ...over });

test('no matched feature is not-required whatever the proof holds', () => {
  for (const text of [null, '', 'not json', proof()]) {
    assert.equal(checkProof({ matched_features: [] }, text, HEAD).status, 'not-required');
  }
});

test('absent or empty proof is missing', () => {
  assert.equal(checkProof(plan, null, HEAD).status, 'missing');
  assert.equal(checkProof(plan, '  \n', HEAD).status, 'missing');
});

test('malformed or shapeless proof is invalid and names the field', () => {
  assert.equal(checkProof(plan, '{oops', HEAD).status, 'invalid');
  assert.equal(checkProof(plan, '[]', HEAD).status, 'invalid');
  const noFeatures = checkProof(plan, JSON.stringify({ source_sha: HEAD }), HEAD);
  assert.equal(noFeatures.status, 'invalid');
  assert.match(noFeatures.reasons[0], /proof\.features/);
  const noSha = checkProof(plan, JSON.stringify({ features: [row('login')] }), HEAD);
  assert.equal(noSha.status, 'invalid');
  assert.match(noSha.reasons[0], /source_sha/);
});

test('proof for another sha is stale', () => {
  const out = checkProof(plan, proof({ source_sha: 'b'.repeat(40) }), HEAD);
  assert.equal(out.status, 'stale');
  assert.match(out.reasons[0], /source_sha/);
  assert.equal(checkProof(plan, proof({ source_sha: 'unknown' }), HEAD).status, 'stale');
});

test('abbreviated sha of at least 7 chars matches, shorter does not', () => {
  assert.equal(checkProof(plan, proof({ source_sha: HEAD.slice(0, 12) }), HEAD).status, 'ok');
  assert.equal(checkProof(plan, proof({ source_sha: HEAD.slice(0, 4) }), HEAD).status, 'stale');
});

test('a matched feature without a result is missing and named', () => {
  const out = checkProof(plan, proof({ features: [row('login')] }), HEAD);
  assert.equal(out.status, 'missing');
  assert.deepEqual(out.features, { login: 'ok', chat: 'missing' });
  assert.match(out.reasons[0], /chat/);
});

test('duplicate result rows are invalid before performance budget evaluation', () => {
  const duplicateProof = JSON.stringify({
    source_sha: HEAD,
    features: [row('login'), row('login'), row('chat')],
  });
  const out = checkProof(plan, duplicateProof, HEAD, '{oops');
  assert.equal(out.status, 'invalid');
  assert.deepEqual(out.features, { login: 'failed', chat: 'ok' });
  assert.match(out.reasons.join(' '), /feature login.*duplicate/);
  assert.doesNotMatch(out.reasons.join(' '), /performance budget/);
  assert.equal(out.performance, undefined);
});

test('a failed or held feature is invalid and named', () => {
  for (const status of ['FAIL', 'HOLD']) {
    const out = checkProof(plan, proof({ features: [row('login'), row('chat', status)] }), HEAD);
    assert.equal(out.status, 'invalid');
    assert.deepEqual(out.features, { login: 'ok', chat: 'failed' });
    assert.match(out.reasons[0], new RegExp(`chat.*${status}`));
  }
});

test('every matched feature passing is ok, extra results ignored', () => {
  const out = checkProof(plan, proof({ features: [row('login'), row('chat'), row('other', 'FAIL')] }), HEAD);
  assert.deepEqual(out, { status: 'ok', features: { login: 'ok', chat: 'ok' }, reasons: [], performance: 'unconfigured' });
});

test('passing performance budgets report performance as ok', () => {
  const out = checkProof(plan, performanceProof(), HEAD, performanceBudgets());
  assert.deepEqual(out, { status: 'ok', features: { login: 'ok', chat: 'ok' }, reasons: [], performance: 'ok' });
});

test('a performance metric over budget names its feature, measurement and limit', () => {
  const out = checkProof(plan, performanceProof({ login: { largest_contentful_paint_ms: 700 } }), HEAD, performanceBudgets());
  assert.equal(out.status, 'over-budget');
  assert.deepEqual(out.features, { login: 'over-budget', chat: 'ok' });
  assert.match(out.reasons.join(' '), /login.*largest_contentful_paint_ms.*700.*600/);
});

test('too few runs, errors or no completed work make performance invalid', () => {
  for (const [field, value] of [['run_count', 4], ['error_count', 1], ['work_count', 0]]) {
    const out = checkProof(plan, performanceProof({ login: { [field]: value } }), HEAD, performanceBudgets());
    assert.equal(out.status, 'invalid');
    assert.match(out.reasons.join(' '), new RegExp('login.*' + field));
  }
});

test('a budget entry without a basis is rejected', () => {
  const out = checkProof(plan, performanceProof(), HEAD, performanceBudgets({ login: { first_paint_ms: 180 } }));
  assert.equal(out.status, 'invalid');
  assert.match(out.reasons.join(' '), /login.*basis/);
});

test('without a budget the result reports performance as unconfigured', () => {
  const out = checkProof(plan, proof(), HEAD);
  assert.deepEqual(out, { status: 'ok', features: { login: 'ok', chat: 'ok' }, reasons: [], performance: 'unconfigured' });
});

test('plan without matched_features array is rejected', () => {
  assert.throws(() => checkProof({}, proof(), HEAD), /matched_features/);
});

test('comment-only changes need no proof while a code line still does', () => {
  const dir = mkdtempSync(path.join(tmpdir(), 'zf-proof-comment-diff-'));
  const configRoot = path.join(dir, 'config');
  const planFile = path.join(dir, 'plan.json');
  const proofFile = path.join(dir, 'missing-proof.json');
  const sourceFile = path.join(dir, 'feature.mjs');
  const source = (text) => writeFileSync(sourceFile, text);
  const git = (...args) => {
    const out = spawnSync('git', args, { cwd: dir, encoding: 'utf8' });
    assert.equal(out.status, 0, out.stderr);
    return out.stdout.trim();
  };
  const env = { ...process.env, ZF_CONFIG_ROOT: configRoot };
  delete env.ZF_PACK_DIR;
  mkdirSync(configRoot, { recursive: true });
  writeFileSync(planFile, JSON.stringify(plan));
  git('init', '--quiet', '--initial-branch=main');
  git('config', 'user.name', 'Proof Gate Test');
  git('config', 'user.email', 'proof-gate-test@example.invalid');
  source('#!/usr/bin/env node\n// eslint-disable-next-line no-unused-vars\nexport function login() { return true; } // original inline note\n// original note\n');
  git('add', 'feature.mjs');
  git('commit', '--quiet', '-m', 'base');
  git('branch', 'origin/main', 'HEAD');
  const run = (head) => spawnSync(process.execPath, [
    new URL('./verify-proof-check.mjs', import.meta.url).pathname,
    '--plan', planFile,
    '--proof', proofFile,
    '--head', head,
    '--repo', dir,
  ], { cwd: process.cwd(), encoding: 'utf8', env });

  source('#!/usr/bin/env node\n// eslint-disable-next-line no-alert\nexport function login() { return true; } // edited inline note\n// edited note\n');
  git('add', 'feature.mjs');
  git('commit', '--quiet', '-m', 'edit comment');
  const commentOnly = run(git('rev-parse', 'HEAD'));
  assert.equal(commentOnly.status, 0);
  assert.equal(JSON.parse(commentOnly.stdout).status, 'not-required');

  source('#!/usr/bin/env bun\n// eslint-disable-next-line no-alert\nexport function login() { return true; } // edited inline note\n// edited note\n');
  git('add', 'feature.mjs');
  git('commit', '--quiet', '-m', 'edit shebang');
  const changedShebang = run(git('rev-parse', 'HEAD'));
  assert.equal(changedShebang.status, 0);
  assert.equal(JSON.parse(changedShebang.stdout).status, 'missing');

  source('#!/usr/bin/env node\n// eslint-disable-next-line no-alert\nexport function login() { return true; } // edited inline note\n// edited note\nexport function chat() { return true; }\n');
  git('add', 'feature.mjs');
  git('commit', '--quiet', '-m', 'add code');
  const withCode = run(git('rev-parse', 'HEAD'));
  assert.equal(withCode.status, 0);
  assert.equal(JSON.parse(withCode.stdout).status, 'missing');
});

test('cli prints one JSON line, exit 0 for every status, exit 2 for bad invocation', () => {
  const dir = mkdtempSync(path.join(tmpdir(), 'zf-proof-check-'));
  const planFile = path.join(dir, 'plan.json');
  const proofFile = path.join(dir, 'proof.json');
  const env = { ...process.env, ZF_CONFIG_ROOT: path.join(dir, 'config') };
  delete env.ZF_PACK_DIR;
  mkdirSync(env.ZF_CONFIG_ROOT, { recursive: true });
  writeFileSync(planFile, JSON.stringify(plan));
  const run = (...args) => spawnSync(process.execPath, [new URL('./verify-proof-check.mjs', import.meta.url).pathname, ...args], { encoding: 'utf8', env });

  const missing = run('--plan', planFile, '--proof', proofFile, '--head', HEAD);
  assert.equal(missing.status, 0);
  assert.equal(JSON.parse(missing.stdout).status, 'missing');
  assert.equal(missing.stderr.trim().split('\n').length, 1);
  assert.match(missing.stderr, /no performance budget file/);

  writeFileSync(proofFile, proof());
  const ok = run('--plan', planFile, '--proof', proofFile, '--head', HEAD);
  assert.equal(ok.status, 0);
  assert.equal(ok.stdout.trim().split('\n').length, 1);
  assert.equal(JSON.parse(ok.stdout).status, 'ok');
  assert.equal(ok.stderr.trim().split('\n').length, 1);
  assert.match(ok.stderr, /no performance budget file/);

  const stale = run('--plan', planFile, '--proof', proofFile, '--head', 'c'.repeat(40));
  assert.equal(stale.status, 0);
  assert.equal(JSON.parse(stale.stdout).status, 'stale');

  assert.equal(run('--plan', planFile, '--proof', proofFile).status, 2);
  assert.equal(run('--bogus', 'x').status, 2);
  assert.equal(run('--plan', path.join(dir, 'nope.json'), '--proof', proofFile, '--head', HEAD).status, 2);

  mkdirSync(path.join(env.ZF_CONFIG_ROOT, 'state'), { recursive: true });
  writeFileSync(path.join(env.ZF_CONFIG_ROOT, 'state', 'perf-budget.json'), performanceBudgets());
  writeFileSync(proofFile, performanceProof({ login: { first_paint_ms: 250 } }));
  const overBudget = run('--plan', planFile, '--proof', proofFile, '--head', HEAD);
  assert.equal(overBudget.status, 0);
  assert.equal(JSON.parse(overBudget.stdout).status, 'over-budget');
});
