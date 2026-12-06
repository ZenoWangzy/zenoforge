import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { currentVersion, flipCurrent, installEngine, installSkills, pickName, previousVersion, pruneEngines, rollback, SHIM_DIR, SHIM_NAMES, SHIM_TARGET } from './engine.mjs';
import { Actions } from './util.mjs';

const realEngine = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'engine');
const tmp = () => fs.mkdtempSync(path.join(os.tmpdir(), 'zf-engine-'));

function fakeEngine(root) {
  fs.mkdirSync(path.join(root, 'systemd'), { recursive: true });
  fs.mkdirSync(path.join(root, SHIM_DIR), { recursive: true });
  fs.mkdirSync(path.join(root, 'worker-search-scope'), { recursive: true });
  fs.writeFileSync(path.join(root, 'run-tick.sh'), '#!/bin/sh\n', { mode: 0o755 });
  fs.writeFileSync(path.join(root, 'systemd', 'a.service'), 'shipped\n');
  fs.writeFileSync(path.join(root, SHIM_DIR, SHIM_TARGET), '#!/bin/sh\n', { mode: 0o755 });
  fs.writeFileSync(path.join(root, 'worker-search-scope', 'guard.py'), '#!/usr/bin/env python3\n', { mode: 0o755 });
}
const quiet = () => new Actions({ log: () => {} });
const install = (act, o) => installEngine(act, { overlay: { 'systemd/a.service': 'rendered\n' }, ...o });

test('install copies, applies the overlay, restores shim links and flips current', () => {
  const src = tmp(); const root = path.join(tmp(), 'engine'); fakeEngine(src);
  const name = install(quiet(), { srcEngine: src, engineRoot: root, version: '0.1.0', settings: { a: 1 } });
  assert.equal(name, '0.1.0');
  assert.equal(currentVersion(root), '0.1.0');
  assert.equal(fs.readFileSync(path.join(root, 'current', 'systemd', 'a.service'), 'utf8'), 'rendered\n');
  assert.equal(fs.readFileSync(path.join(src, 'systemd', 'a.service'), 'utf8'), 'shipped\n', 'package copy untouched');
  for (const n of SHIM_NAMES) assert.equal(fs.readlinkSync(path.join(root, 'current', SHIM_DIR, n)), SHIM_TARGET);
  for (const n of ['rg', 'find', 'grep']) assert.equal(fs.readlinkSync(path.join(root, 'current', 'worker-search-scope', n)), 'guard.py');
  assert.ok(fs.statSync(path.join(root, 'current', 'run-tick.sh')).mode & 0o111, 'exec bit kept');
  assert.deepEqual(fs.readdirSync(root).filter((e) => e.includes('stage')), [], 'no staging dir left behind');
});

test('installed pnpm shim forwards installs to pnpm on PATH', () => {
  const src = tmp(); const root = path.join(tmp(), 'engine'); const bin = tmp(); const log = path.join(tmp(), 'pnpm.log');
  fakeEngine(src);
  fs.copyFileSync(path.join(realEngine, SHIM_DIR, SHIM_TARGET), path.join(src, SHIM_DIR, SHIM_TARGET));
  fs.writeFileSync(path.join(bin, 'pnpm'), '#!/bin/sh\nprintf \'%s\\n\' "$@" > "$ZF_PNPM_LOG"\n', { mode: 0o755 });
  install(quiet(), { srcEngine: src, engineRoot: root, version: '0.1.0', settings: {} });

  const pnpm = path.join(root, 'current', SHIM_DIR, 'pnpm');
  const result = spawnSync(pnpm, ['install', '--frozen-lockfile'], {
    encoding: 'utf8',
    env: { ...process.env, PATH: `${bin}${path.delimiter}${process.env.PATH}`, ZF_PNPM_LOG: log },
  });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(fs.readFileSync(log, 'utf8'), 'install\n--frozen-lockfile\n');
});

test('install stages declared runtime dependencies beside the copied engine', () => {
  const src = tmp(); const root = path.join(tmp(), 'engine'); const sdk = tmp(); fakeEngine(src);
  fs.writeFileSync(path.join(sdk, 'package.json'), '{"name":"@typesafe-ai/sdk"}\n');
  fs.writeFileSync(path.join(sdk, 'index.js'), 'export {};\n');
  install(quiet(), {
    srcEngine: src,
    engineRoot: root,
    version: '0.1.0',
    settings: {},
    runtimeDependencies: [{ name: '@typesafe-ai/sdk', source: sdk }],
  });
  const installedSdk = path.join(root, '0.1.0', 'node_modules', '@typesafe-ai', 'sdk');
  assert.equal(fs.readFileSync(path.join(installedSdk, 'package.json'), 'utf8'), '{"name":"@typesafe-ai/sdk"}\n');
  assert.equal(fs.readFileSync(path.join(installedSdk, 'index.js'), 'utf8'), 'export {};\n');
});

test('installSkills fills missing files, keeps existing skills, and is idempotent', () => {
  const srcSkills = tmp(); const checkout = tmp();
  fs.mkdirSync(path.join(srcSkills, 'ask-matt'), { recursive: true });
  fs.writeFileSync(path.join(srcSkills, 'ask-matt/SKILL.md'), 'bundled\n');
  fs.mkdirSync(path.join(srcSkills, 'tdd'), { recursive: true });
  fs.writeFileSync(path.join(srcSkills, 'tdd/SKILL.md'), 'tdd\n');
  fs.mkdirSync(path.join(checkout, '.agents/skills/ask-matt'), { recursive: true });
  fs.writeFileSync(path.join(checkout, '.agents/skills/ask-matt/SKILL.md'), 'repo-owned\n');

  installSkills(quiet(), { srcSkills, checkout });
  const installedTdd = path.join(checkout, '.agents/skills/tdd/SKILL.md');
  const installedTddMtime = fs.statSync(installedTdd).mtimeMs;
  assert.equal(fs.readFileSync(path.join(checkout, '.agents/skills/ask-matt/SKILL.md'), 'utf8'), 'repo-owned\n');
  assert.equal(fs.readFileSync(installedTdd, 'utf8'), 'tdd\n');

  installSkills(quiet(), { srcSkills, checkout });
  assert.equal(fs.statSync(installedTdd).mtimeMs, installedTddMtime);
  assert.equal(fs.readFileSync(installedTdd, 'utf8'), 'tdd\n');
});

test('same settings reuse the version dir; changed settings get a +N dir', () => {
  const src = tmp(); const root = path.join(tmp(), 'engine'); fakeEngine(src);
  install(quiet(), { srcEngine: src, engineRoot: root, version: '0.1.0', settings: { a: 1 } });
  assert.deepEqual(pickName(root, '0.1.0', { a: 1 }), { name: '0.1.0', reuse: true });
  assert.equal(install(quiet(), { srcEngine: src, engineRoot: root, version: '0.1.0', settings: { a: 1 } }), '0.1.0');
  assert.equal(install(quiet(), { srcEngine: src, engineRoot: root, version: '0.1.0', settings: { a: 2 } }), '0.1.0+2');
  assert.equal(currentVersion(root), '0.1.0+2');
  assert.equal(previousVersion(root), '0.1.0');
});

test('flip, rollback and prune keep exactly current and previous', () => {
  const src = tmp(); const root = path.join(tmp(), 'engine'); fakeEngine(src);
  const act = quiet();
  for (const v of ['0.1.0', '0.2.0', '0.3.0']) install(act, { srcEngine: src, engineRoot: root, version: v, settings: { v } });
  assert.equal(currentVersion(root), '0.3.0');
  assert.equal(previousVersion(root), '0.2.0');
  assert.deepEqual(pruneEngines(act, root), ['0.1.0']);
  assert.equal(rollback(act, root), '0.2.0');
  assert.equal(currentVersion(root), '0.2.0');
  assert.equal(previousVersion(root), '0.3.0');
  flipCurrent(act, root, '0.2.0'); // flipping to what is already current changes nothing
  assert.equal(previousVersion(root), '0.3.0');
});

test('rollback with no previous version reports it', () => {
  const src = tmp(); const root = path.join(tmp(), 'engine'); fakeEngine(src);
  install(quiet(), { srcEngine: src, engineRoot: root, version: '0.1.0', settings: {} });
  assert.equal(rollback(quiet(), root), null);
});

test('dry run touches nothing', () => {
  const src = tmp(); const root = path.join(tmp(), 'engine'); fakeEngine(src);
  const lines = [];
  install(new Actions({ dryRun: true, log: (l) => lines.push(l) }), { srcEngine: src, engineRoot: root, version: '0.1.0', settings: {} });
  assert.equal(fs.existsSync(root), false);
  assert.ok(lines.some((l) => l.includes('COPY')) && lines.some((l) => l.includes('LINK') && l.includes('current')));
});

test('every symlink in the packaged engine is one the installer restores (npm pack drops symlinks)', () => {
  const found = [];
  const walk = (dir) => {
    for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
      const p = path.join(dir, e.name);
      if (e.isSymbolicLink()) found.push(path.relative(realEngine, p));
      else if (e.isDirectory()) walk(p);
    }
  };
  walk(realEngine);
  assert.deepEqual(found.sort(), [
    ...SHIM_NAMES.map((n) => path.join(SHIM_DIR, n)),
    ...['rg', 'find', 'grep'].map((n) => path.join('worker-search-scope', n)),
    ...['cp', 'install', 'mv', 'sh', 'tee'].map((n) => path.join('worker-write-guard', 'bin', n)),
  ].sort());
});
