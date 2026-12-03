import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const engineDir = path.dirname(fileURLToPath(import.meta.url));
const replayScript = path.join(engineDir, 'main-ci-red-replay.mjs');
const envFaultScript = path.join(engineDir, 'lib.d', 'env-fault.sh');
const locksScript = path.join(engineDir, 'lib.d', 'locks.sh');
const windowSeconds = 7 * 24 * 60 * 60;
const fixedNow = 1_800_000_000;

const makeFixture = (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'main-ci-red-replay-'));
  const agentHome = path.join(root, 'agent');
  const faultDir = path.join(agentHome, 'env-faults');
  fs.mkdirSync(faultDir, { recursive: true });
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  return { root, agentHome, faultDir, faultFile: path.join(faultDir, 'env:main-ci-red.log') };
};

const runReplay = (script, agentHome, extraEnv = {}) => {
  const result = spawnSync(process.execPath, [replayScript, ...script], {
    encoding: 'utf8',
    env: { ...process.env, AGENT_HOME: agentHome, ZF_TEST_MAIN_CI_RED_REPLAY_NOW: String(fixedNow), ...extraEnv },
  });
  assert.equal(result.status, 0, result.stderr);
  return result.stdout;
};

const faultRow = (timestamp, issue, signature = 'env:main-ci-red', detail = 'detail') =>
  `${timestamp}\timplement\t${issue}\t${signature}\t${detail}`;

test('pruning removes only expired legacy main-red rows and leaves replay unchanged', (t) => {
  const { agentHome, faultFile } = makeFixture(t);
  const expired = faultRow(fixedNow - windowSeconds - 1, 991001);
  const cutoff = faultRow(fixedNow - windowSeconds, 991002);
  const recent = faultRow(fixedNow - 1, 991003);
  const future = faultRow(fixedNow + 1, 991004);
  const malformedTime = faultRow('not-an-epoch', 991005);
  const missingField = `${fixedNow - windowSeconds - 2}\timplement\t991006\tenv:main-ci-red`;
  const extraField = `${expired}\textra`;
  const otherSignature = faultRow(fixedNow - windowSeconds - 3, 991007, 'env:other');
  const originalRows = [expired, cutoff, recent, future, malformedTime, missingField, extraField, otherSignature];
  fs.writeFileSync(faultFile, `${originalRows.join('\n')}\n`);

  const before = runReplay([], agentHome);
  runReplay(['--prune'], agentHome);
  const after = runReplay([], agentHome);

  assert.equal(after, before);
  assert.equal(fs.readFileSync(faultFile, 'utf8'), `${[cutoff, recent, future, malformedTime, missingField, extraField, otherSignature].join('\n')}\n`);
});

test('a main-red append waiting during prune remains in the fault log', async (t) => {
  const { agentHome, faultDir, faultFile } = makeFixture(t);
  const lockFile = path.join(agentHome, 'locks', 'main-ci-red.lock');
  const marker = path.join(agentHome, 'lock-held');
  const oldRow = faultRow(fixedNow - windowSeconds - 1, 991008);
  fs.writeFileSync(faultFile, `${oldRow}\n`);
  fs.mkdirSync(path.dirname(lockFile), { recursive: true });

  const holder = spawn('flock', ['-x', lockFile, 'sh', '-c', 'printf held > "$1"; sleep 1', 'sh', marker], { stdio: 'ignore' });
  t.after(() => holder.kill());
  const holderExit = new Promise((resolve, reject) => {
    holder.once('error', reject);
    holder.once('exit', (code) => resolve(code ?? 1));
  });
  const deadline = Date.now() + 3000;
  while (!fs.existsSync(marker) && Date.now() < deadline) await new Promise((resolve) => setTimeout(resolve, 10));
  assert.equal(fs.existsSync(marker), true);

  const writer = spawn('bash', ['-c', `
    set -euo pipefail
    source "$1"
    source "$2"
    agent_pipeline_write_guard() { return 0; }
    quarantine_scope() { printf '%s' "$1"; }
    AGENT_HOME="$3"
    ENV_FAULT_DIR="$4"
    DRY_RUN=0
    record_env_fault env:main-ci-red implement 991009 'main push failed' '' "$5" 0
  `, '_', envFaultScript, locksScript, agentHome, faultDir, String(fixedNow)], { stdio: 'ignore' });
  const pruner = spawn(process.execPath, [replayScript, '--prune'], {
    stdio: 'ignore',
    env: { ...process.env, AGENT_HOME: agentHome, ZF_TEST_MAIN_CI_RED_REPLAY_NOW: String(fixedNow) },
  });
  t.after(() => writer.kill());
  t.after(() => pruner.kill());
  const writerExit = new Promise((resolve, reject) => {
    writer.once('error', reject);
    writer.once('exit', (code) => resolve(code ?? 1));
  });
  const prunerExit = new Promise((resolve, reject) => {
    pruner.once('error', reject);
    pruner.once('exit', (code) => resolve(code ?? 1));
  });
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.equal(writer.exitCode, null);
  assert.equal(pruner.exitCode, null);
  assert.equal(await holderExit, 0);
  assert.equal(await writerExit, 0);
  assert.equal(await prunerExit, 0);
  assert.equal(fs.readFileSync(faultFile, 'utf8'), `${faultRow(fixedNow, 991009, 'env:main-ci-red', 'main push failed')}\n`);
});
