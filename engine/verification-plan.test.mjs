import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

import { buildVerificationPlan, DEFAULT_MAP, DEFAULT_ROOT, loadFeatureMap, validateFeatureMap } from './verification-plan.mjs';

function fixture() {
  const root = mkdtempSync(path.join(tmpdir(), 'zf-verification-plan-'));
  for (const ref of [
    'src/login.ts',
    'tests/login.test.ts',
    'ci.yml',
    'release.mjs',
    'src/chat/index.ts',
    'tests/chat.test.ts',
  ]) {
    mkdirSync(path.dirname(path.join(root, ref)), { recursive: true });
    writeFileSync(path.join(root, ref), '');
  }
  const map = {
    version: 1,
    features: [
      {
        id: 'login',
        title: 'Login',
        surfaces: ['Admin Console'],
        path_prefixes: ['src/login.ts'],
        entrypoints: ['src/login.ts'],
        invariants: ['session stays authenticated'],
        proofs: {
          owner: ['tests/login.test.ts'],
          wrapper: ['tests/login.test.ts'],
          ci: ['ci.yml'],
          review: ['review session semantics'],
          release: ['release.mjs'],
        },
      },
      {
        id: 'chat',
        title: 'Chat',
        surfaces: ['Web /chat/'],
        path_prefixes: ['src/chat'],
        entrypoints: ['src/chat/index.ts'],
        invariants: ['response is observable'],
        proofs: {
          owner: ['tests/chat.test.ts'],
          wrapper: ['tests/chat.test.ts'],
          ci: ['ci.yml'],
          review: ['review turn semantics'],
          release: ['release.mjs'],
        },
      },
    ],
  };
  return { root, map };
}

function writeCatalog(root, mapPath, features) {
  const file = path.join(root, mapPath);
  mkdirSync(path.dirname(file), { recursive: true });
  writeFileSync(file, JSON.stringify({ features }));
}

function runPlan(root, configRoot, changedPath) {
  const result = spawnSync(process.execPath, [
    fileURLToPath(new URL('./verification-plan.mjs', import.meta.url)),
    '--root', root,
    '--changed-path', changedPath,
  ], {
    encoding: 'utf8',
    env: {
      ...process.env,
      ZF_CONFIG_ROOT: configRoot,
      ZF_PACK_DIR: path.join(root, 'pack'),
      ZF_REPO_DIR: root,
    },
  });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
}

test('maps changed paths and proof ownership without hiding unmapped paths', () => {
  const { root, map } = fixture();
  const plan = buildVerificationPlan(map, {
    root,
    changedPaths: ['src/login.ts', 'src/unknown.ts'],
  });
  assert.deepEqual(plan.matched_features, ['login']);
  assert.deepEqual(plan.owner_proofs, ['tests/login.test.ts']);
  assert.ok(plan.review_invariants.includes('session stays authenticated'));
  assert.deepEqual(plan.unmapped_paths, ['src/unknown.ts']);
});

test('reads code surfaces and proofs from the catalog entries themselves', () => {
  const { root } = fixture();
  mkdirSync(path.dirname(path.join(root, DEFAULT_MAP)), { recursive: true });
  writeFileSync(path.join(root, DEFAULT_MAP), JSON.stringify({ features: [
    { id: 'login', name: 'Login', verification: { paths: ['src/login.ts'], owner: ['tests/login.test.ts'] } },
    { id: 'plain', name: 'Plain' },
  ] }));
  const plan = buildVerificationPlan(loadFeatureMap(root), { root, changedPaths: ['src/login.ts', 'src/chat/index.ts'] });
  assert.deepEqual(plan.matched_features, ['login']);
  assert.deepEqual(plan.owner_proofs, ['tests/login.test.ts']);
  assert.deepEqual(plan.unmapped_paths, ['src/chat/index.ts']);
});

test('uses configured proof catalog and producer, with defaults when config is absent', () => {
  const configuredRoot = mkdtempSync(path.join(tmpdir(), 'zf-verification-plan-configured-proof-'));
  const catalogPath = 'custom/proof/catalog.json';
  for (const ref of ['src/configured.ts', 'tests/configured.test.ts']) {
    mkdirSync(path.dirname(path.join(configuredRoot, ref)), { recursive: true });
    writeFileSync(path.join(configuredRoot, ref), '');
  }
  writeCatalog(configuredRoot, catalogPath, [{
    id: 'configured',
    name: 'Configured',
    verification: { paths: ['src/configured.ts'], owner: ['tests/configured.test.ts'] },
  }]);
  const configRoot = path.join(configuredRoot, '.zenoforge');
  mkdirSync(configRoot, { recursive: true });
  writeFileSync(path.join(configRoot, 'night.json'), JSON.stringify({
    proof: { catalog: catalogPath },
  }));
  const configuredPlan = runPlan(configuredRoot, configRoot, 'src/configured.ts');
  assert.deepEqual(configuredPlan.matched_features, ['configured']);
  assert.equal(configuredPlan.producer, 'custom/proof/verify-feature.mjs');
  writeFileSync(path.join(configRoot, 'night.json'), JSON.stringify({
    proof: { catalog: catalogPath, producer: 'custom/proof/run.mjs' },
  }));
  assert.equal(runPlan(configuredRoot, configRoot, 'src/configured.ts').producer, 'custom/proof/run.mjs');

  const defaultRoot = mkdtempSync(path.join(tmpdir(), 'zf-verification-plan-default-proof-'));
  mkdirSync(path.dirname(path.join(defaultRoot, DEFAULT_MAP)), { recursive: true });
  writeCatalog(defaultRoot, DEFAULT_MAP, [{
    id: 'default',
    name: 'Default',
    verification: { paths: ['src/default.ts'] },
  }]);
  mkdirSync(path.join(defaultRoot, 'src'), { recursive: true });
  writeFileSync(path.join(defaultRoot, 'src/default.ts'), '');
  const defaultConfigRoot = path.join(defaultRoot, '.zenoforge');
  mkdirSync(defaultConfigRoot, { recursive: true });
  const defaultPlan = runPlan(defaultRoot, defaultConfigRoot, 'src/default.ts');
  assert.deepEqual(defaultPlan.matched_features, ['default']);
  assert.equal(defaultPlan.producer, path.join(path.dirname(DEFAULT_MAP), 'verify-feature.mjs'));
});

test('uses expected paths and entry surface as advisory intent evidence', () => {
  const { root, map } = fixture();
  const plan = buildVerificationPlan(map, {
    root,
    expectedPaths: ['src/chat/index.ts'],
    entrySurface: 'Web /chat/',
  });
  assert.deepEqual(plan.matched_features, ['chat']);
  assert.deepEqual(plan.matched_by.chat.expected_paths, ['src/chat/index.ts']);
  assert.equal(plan.matched_by.chat.entry_surface, 'Web /chat/');
});

test('rejects duplicate feature ids', () => {
  const { root, map } = fixture();
  map.features.push(structuredClone(map.features[0]));
  assert.throws(() => validateFeatureMap(map, root), /duplicate feature id: login/);
});

test('rejects broken proof references', () => {
  const { root, map } = fixture();
  map.features[0].proofs.owner = ['tests/missing.test.ts'];
  assert.throws(() => validateFeatureMap(map, root), /does not exist/);
});

test('rejects malformed maps', () => {
  const { root } = fixture();
  assert.throws(() => validateFeatureMap({ version: 2, features: [] }, root), /version 1/);
});

test('the config root feature map wins over a retained pack copy', () => {
  const root = mkdtempSync(path.join(tmpdir(), 'zf-verification-plan-config-'));
  const put = (ref) => {
    mkdirSync(path.dirname(path.join(root, ref)), { recursive: true });
    writeFileSync(path.join(root, ref), '');
  };
  for (const ref of ['src/login.ts', 'tests/login.test.ts', 'release.mjs', 'tests/owner-config.ts', 'tests/owner-pack.ts']) put(ref);
  put('scripts/e2e/yangfeng-regression/catalog.json');
  writeFileSync(path.join(root, 'scripts/e2e/yangfeng-regression/catalog.json'), JSON.stringify({
    features: [{
      id: 'login',
      name: 'Login',
      verification: {
        surfaces: ['Admin Console'],
        paths: ['src/login.ts'],
        owner: ['tests/login.test.ts'],
        release: ['release.mjs'],
      },
    }],
  }));
  const configRoot = path.join(root, '.zenoforge');
  const packDir = path.join(root, 'pack');
  mkdirSync(path.join(configRoot, 'state'), { recursive: true });
  mkdirSync(path.join(packDir, 'state'), { recursive: true });
  writeFileSync(path.join(configRoot, 'state/feature-map.json'), JSON.stringify({
    features: { login: { owner: ['tests/owner-config.ts'] } },
  }));
  writeFileSync(path.join(packDir, 'state/feature-map.json'), JSON.stringify({
    features: { login: { owner: ['tests/owner-pack.ts'] } },
  }));
  const code = `import(${JSON.stringify(new URL('./verification-plan.mjs', import.meta.url).href)})
    .then(({ loadFeatureMap, buildVerificationPlan }) => {
      const plan = buildVerificationPlan(loadFeatureMap(${JSON.stringify(root)}), {
        root: ${JSON.stringify(root)}, changedPaths: ['src/login.ts'],
      });
      console.log(JSON.stringify(plan.owner_proofs));
    })`;
  const result = spawnSync(process.execPath, ['--input-type=module', '-e', code], {
    encoding: 'utf8',
    env: { ...process.env, ZF_CONFIG_ROOT: configRoot, ZF_PACK_DIR: packDir },
  });
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(JSON.parse(result.stdout), ['tests/owner-config.ts']);
});

function gitPlanRepo() {
  const root = mkdtempSync(path.join(tmpdir(), 'zf-verification-plan-git-'));
  const git = (...args) => execFileSync('git', args, { cwd: root, stdio: 'pipe' });
  git('init', '-q');
  git('config', 'user.name', 'Plan Test');
  git('config', 'user.email', 'plan@example.invalid');
  git('config', 'commit.gpgsign', 'false');
  const empty = { proofs: { owner: [], wrapper: [], ci: [], review: [], release: [] }, surfaces: ['Web'], invariants: ['holds'] };
  const feature = (id, dir) => ({ id, title: id, path_prefixes: [dir], entrypoints: [dir], ...empty });
  writeFileSync(path.join(root, 'feature-map.json'), JSON.stringify({
    version: 1,
    features: [feature('alpha', 'src/alpha'), feature('beta', 'src/beta')],
  }));
  // keep.ts stops git from removing a mapped directory once its last file moves or is deleted.
  for (const file of ['src/alpha/a.ts', 'src/alpha/keep.ts', 'src/beta/b.ts', 'src/beta/keep.ts']) {
    mkdirSync(path.dirname(path.join(root, file)), { recursive: true });
    writeFileSync(path.join(root, file), 'base\n');
  }
  git('add', '-A');
  git('commit', '-q', '-m', 'base');
  const commit = (message) => { git('add', '-A'); git('commit', '-q', '-m', message); };
  return { root, git, commit };
}

function runPlanCli(root, args) {
  const result = spawnSync(process.execPath, [
    fileURLToPath(new URL('./verification-plan.mjs', import.meta.url)),
    '--root', root, '--map', 'feature-map.json', ...args,
  ], {
    encoding: 'utf8',
    env: { ...process.env, ZF_CONFIG_ROOT: path.join(root, '.zenoforge'), ZF_PACK_DIR: path.join(root, 'pack'), ZF_REPO_DIR: root },
  });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
}

test('a rename between mapped directories keeps both endpoints and both features once', () => {
  const { root, git, commit } = gitPlanRepo();
  git('mv', 'src/alpha/a.ts', 'src/beta/a.ts');
  commit('rename');
  const plan = runPlanCli(root, ['--base', 'HEAD~1', '--head', 'HEAD']);
  assert.deepEqual(plan.matched_features, ['alpha', 'beta']);
  assert.deepEqual(plan.matched_by.alpha.changed_paths, ['src/alpha/a.ts']);
  assert.deepEqual(plan.matched_by.beta.changed_paths, ['src/beta/a.ts']);
  assert.deepEqual([...plan.input.changed_paths].sort(), ['src/alpha/a.ts', 'src/beta/a.ts']);
});

test('committed names with spaces, tabs, newlines and non-ASCII reach the plan literally', () => {
  const { root, commit } = gitPlanRepo();
  const names = ['src/alpha/sp ace.ts', 'src/alpha/tab\tname.ts', 'src/alpha/new\nline.ts', 'src/alpha/café.ts', 'other/naïve\nx.ts'];
  for (const name of names) writeFileSync(path.join(root, name), 'x\n', { flag: 'w' });
  commit('names');
  const plan = runPlanCli(root, ['--base', 'HEAD~1', '--head', 'HEAD']);
  const alpha = names.filter((name) => name.startsWith('src/alpha/'));
  assert.deepEqual([...plan.input.changed_paths].sort(), [...names].sort());
  assert.deepEqual([...plan.matched_by.alpha.changed_paths].sort(), [...alpha].sort());
  assert.deepEqual(plan.unmapped_paths, ['other/naïve\nx.ts']);
});

test('modifications, deletions and explicit --changed-path keep their matches', () => {
  const { root, git, commit } = gitPlanRepo();
  writeFileSync(path.join(root, 'src/alpha/a.ts'), 'changed\n');
  git('rm', '-q', 'src/beta/b.ts');
  commit('modify and delete');
  const plan = runPlanCli(root, ['--base', 'HEAD~1', '--head', 'HEAD']);
  assert.deepEqual(plan.matched_features, ['alpha', 'beta']);
  const explicit = runPlanCli(root, ['--changed-path', 'src/beta/b.ts']);
  assert.deepEqual(explicit.matched_features, ['beta']);
  assert.deepEqual(explicit.input.changed_paths, ['src/beta/b.ts']);
});
