import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const workflow = readFileSync(new URL('../.github/workflows/engine-tests.yml', import.meta.url), 'utf8');
const macosWorkflow = readFileSync(new URL('../.github/workflows/engine-tests-macos.yml', import.meta.url), 'utf8');
const selector = new URL('./pr-suite-selection.mjs', import.meta.url).pathname;
const macosJobBody = (job) => {
  const match = macosWorkflow.match(new RegExp(`\\n  ${job}:\\n([\\s\\S]*?)(?=\\n  [\\w-]+:\\n|\\s*$)`));
  return match?.[1];
};

function select(count, maxShards) {
  const input = Array.from({ length: count }, (_, i) => `engine/suite-${i}.test.sh`);
  const args = [selector];
  if (maxShards !== undefined) args.push('--max-shards', String(maxShards));
  const output = execFileSync(process.execPath, args, { input: input.join('\n'), encoding: 'utf8' }).trim().split('\n');
  return { input, suites: JSON.parse(output[0]), count: Number(output[1]), shards: JSON.parse(output[2]) };
}

test('PR selections retain every suite and start at most two suite jobs', () => {
  assert.match(workflow, /node engine\/pr-suite-selection\.mjs/);
  assert.match(workflow, /git show .*:engine\/pr-suite-selection\.mjs/);
  for (const [size, expectedShards] of [[0, 1], [1, 1], [12, 1], [13, 2], [24, 2], [100, 2]]) {
    const result = select(size);
    assert.deepEqual(result.suites, result.input);
    assert.equal(result.count, expectedShards);
    assert.deepEqual(result.shards, Array.from({ length: expectedShards }, (_, i) => i));
  }
});

test('batch selections scale to eight shards at twelve suites per shard', () => {
  for (const [size, expectedShards] of [[0, 1], [1, 1], [12, 1], [13, 2], [24, 2], [25, 3], [96, 8], [200, 8]]) {
    const result = select(size, 8);
    assert.deepEqual(result.suites, result.input);
    assert.equal(result.count, expectedShards);
    assert.deepEqual(result.shards, Array.from({ length: expectedShards }, (_, i) => i));
  }
});

test('batch pull requests pass the eight-shard cap to the selector', () => {
  const script = workflow.match(/      - id: select\n[\s\S]*?        run: \|\n([\s\S]*?)(?=\n      - if: always\(\))/)?.[1];
  assert.match(script, /max_shards=2\n\s+if \[\[ "\$EVENT_NAME" == pull_request && "\$HEAD_REF" == batch\/\* \]\]; then max_shards=8; fi/);
  assert.match(script, /node engine\/pr-suite-selection\.mjs --max-shards "\$max_shards" <<< "\$suite_list"/);
  assert.match(script, /node "\$RUNNER_TEMP\/pr-suite-selection\.mjs" --max-shards "\$max_shards" <<< "\$suite_list"/);
});

test('main pushes select from the last verified head and run all shards when selection inputs change', () => {
  const selection = workflow.match(/\n  select:\n([\s\S]*?)(?=\n  [\w-]+:\n|\s*$)/)?.[1];
  assert.match(selection, /github\.event_name == 'pull_request'.*github\.event_name == 'push'/);
  assert.match(selection, /ref: \$\{\{ github\.event\.pull_request\.head\.sha \|\| github\.sha \}\}/);
  assert.match(selection, /- if: github\.event_name == 'pull_request'\n        name: Check ADR number collisions/);
  const relatedTests = JSON.parse(readFileSync(new URL('./related-tests.d/pr-engine-suites.json', import.meta.url), 'utf8'));
  assert.ok(relatedTests['.github/workflows/engine-tests.yml'].includes('tools/main-red-revert.test.sh'));
  const script = selection.match(/      - id: select\n[\s\S]*?        run: \|\n([\s\S]*?)(?=\n      - if: always\(\))/)?.[1];
  assert.match(script, /actions\/workflows\/engine-tests\.yml\/runs\?branch=main&event=push&status=completed/);
  assert.match(script, /node engine\/main-ci-selection-base\.mjs "\$HEAD_SHA"/);
  assert.match(script, /git diff --name-only --no-renames "\$base_sha\.\.\$HEAD_SHA"/);
  const selectorGuard = script.indexOf('case "$path"');
  const selectionRun = script.indexOf('node engine/focused-test-paths.mjs --range "$base_sha" "$HEAD_SHA"');
  assert.ok(
    script.indexOf('main-ci-selection-base.mjs') < selectorGuard && selectorGuard < selectionRun,
    'selection base and input changes must resolve before choosing shards',
  );
  assert.match(selection, /full_suite: \$\{\{ steps\.select\.outputs\.full_suite \}\}/);
  for (const input of [
    '.github/workflows/engine-tests.yml',
    'engine/main-ci-selection-base.mjs',
    'engine/focused-test-paths.mjs',
    'engine/pr-suite-selection.mjs',
    'engine/pack-dir.mjs',
    'engine/related-tests-dir.mjs',
    'engine/repo-wide-audit-tests.json',
    'engine/related-tests.d/*.json',
    '.zenoforge/state/focused-test-map.json',
    'tools/quarantine.txt',
    'tools/run-engine-tests.sh',
  ]) {
    assert.ok(script.includes(input), `main selection changes must force full shards for ${input}`);
  }
  assert.match(script, /full_suite=true/);
  assert.match(script, /\[0,1,2,3,4,5,6,7\]/);
});

test('main push runs use exact-SHA groups so a newer push cannot replace a pending run', () => {
  const concurrency = workflow.match(/\nconcurrency:\n([\s\S]*?)(?=\njobs:)/)?.[1];
  assert.match(concurrency, /github\.event_name }}-\$\{\{ github\.event\.pull_request\.number \|\| github\.sha/);
  assert.doesNotMatch(concurrency, /github\.ref/);
  assert.match(concurrency, /github\.event\.pull_request\.number/);
  assert.match(concurrency, /github\.sha/);
  assert.match(concurrency, /cancel-in-progress: \$\{\{ github\.event_name == 'pull_request' \}\}/);
  assert.match(workflow, /permissions:\n      actions: read/);
});

test('PR suites require a successful nonempty selection and macOS jobs run on main', () => {
  const suites = workflow.match(/\n  suites:\n([\s\S]*?)(?=\n  [\w-]+:\n|\s*$)/)?.[1];
  assert.match(suites, /github\.event_name == 'workflow_dispatch'.*needs\.select\.result == 'success'/);
  assert.match(suites, /needs\.select\.outputs\.suites != '\[\]'/);
  assert.match(macosWorkflow, /\n  push:\n    branches: \[main\]/);
  assert.doesNotMatch(macosWorkflow, /\n  pull_request:/);
  assert.match(macosJobBody('unitgen-load-macos'), /^    if: github\.event_name != 'pull_request'$/m);
  assert.doesNotMatch(macosJobBody('portable-shim-contract-macos'), /^    if:/m);
});

test('macOS dependency cache restores installed kegs and links warm runs', () => {
  const job = macosJobBody('portable-shim-contract-macos');
  assert.ok(job, 'portable-shim contract job exists');
  const dependencyStep = job.match(/      - name: Resolve Homebrew keg paths\n([\s\S]*?)(?=\n      - name:|$)/)?.[1];
  const restoreStep = job.match(/      - name: Restore Homebrew kegs\n([\s\S]*?)(?=\n      - name:|$)/)?.[1];
  const installStep = job.match(/      - name: Install macOS test dependencies\n([\s\S]*?)(?=\n      - name:|$)/)?.[1];
  const saveStep = job.match(/      - name: Save Homebrew kegs\n([\s\S]*?)(?=\n      - name:|$)/)?.[1];
  assert.ok(dependencyStep);
  assert.ok(restoreStep);
  assert.ok(installStep);
  assert.ok(saveStep);
  assert.match(job, /^    timeout-minutes: 50$/m);
  assert.match(job, /^      HOMEBREW_NO_AUTO_UPDATE: "1"$/m);
  assert.match(job, /^      HOMEBREW_NO_INSTALL_CLEANUP: "1"$/m);
  assert.match(dependencyStep, /brew deps --include-build --union bash coreutils flock/);
  assert.match(dependencyStep, /brew --cellar/);
  assert.match(dependencyStep, /brew --prefix/);
  assert.match(dependencyStep, /%s\/opt\/%s/);
  assert.match(dependencyStep, /dependency-hash=/);
  assert.match(dependencyStep, /paths<<EOF/);
  assert.match(restoreStep, /id: homebrew-cache-restore/);
  assert.match(restoreStep, /uses: actions\/cache\/restore@v4/);
  assert.match(restoreStep, /path: \$\{\{ steps\.homebrew-kegs\.outputs\.paths \}\}/);
  assert.match(restoreStep, /steps\.homebrew-kegs\.outputs\.dependency-hash/);
  assert.match(restoreStep, /^          key: .*runner\.os.*matrix\.os.*hashFiles\('engine\/Brewfile\.macos-tests'\)/m);
  assert.match(installStep, /HOMEBREW_CACHE_HIT: \$\{\{ steps\.homebrew-cache-restore\.outputs\.cache-hit \}\}/);
  assert.match(installStep, /if \[\[ "\$HOMEBREW_CACHE_HIT" == true \]\]; then\s+brew link --overwrite bash coreutils flock\s+else\s+brew bundle --no-upgrade --file=engine\/Brewfile\.macos-tests/);
  assert.match(saveStep, /uses: actions\/cache\/save@v4/);
  assert.match(saveStep, /^        if: success\(\) && steps\.homebrew-cache-restore\.outputs\.cache-hit != 'true'$/m);
  assert.match(saveStep, /path: \$\{\{ steps\.homebrew-kegs\.outputs\.paths \}\}/);
  assert.match(saveStep, /key: \$\{\{ steps\.homebrew-cache-restore\.outputs\.cache-primary-key \}\}/);
  assert.ok(job.indexOf('Resolve Homebrew keg paths') < job.indexOf('Restore Homebrew kegs'));
  assert.ok(job.indexOf('Restore Homebrew kegs') < job.indexOf('Install macOS test dependencies'));
  assert.ok(job.indexOf('Install macOS test dependencies') < job.indexOf('Save Homebrew kegs'));
  assert.match(installStep, /^        timeout-minutes: 35$/m);
  assert.doesNotMatch(job, /Library\/Caches\/Homebrew/);
  const testBrewfile = readFileSync(new URL('./Brewfile.macos-tests', import.meta.url), 'utf8');
  assert.deepEqual(
    [...testBrewfile.matchAll(/^brew "([^"]+)"$/gm)].map((match) => match[1]),
    ['bash', 'coreutils', 'flock', 'jq', 'git'],
  );
  assert.doesNotMatch(testBrewfile, /findutils|grep|gnu-sed|gawk|gnu-tar|util-linux|gh|node@22/);
  for (const step of [
    'Run portable-shim contract test',
    'Run hostinfo tests',
    'Run execution admission tests',
  ]) {
    const body = job.match(new RegExp(`      - name: ${step}\\n([\\s\\S]*?)(?=\\n      - name:|$)`))?.[1];
    assert.match(body, /^        timeout-minutes: 7$/m, `${step} keeps the seven-minute bound`);
  }
  const relatedTests = JSON.parse(readFileSync(new URL('./related-tests.d/pr-engine-suites.json', import.meta.url), 'utf8'));
  assert.ok(relatedTests['.github/workflows/engine-tests-macos.yml'].includes('engine/pr-engine-suites.test.mjs'));
});

test('workflow dispatch uses the full suite matrix and empty main-push selections retain one suite job', () => {
  const selection = workflow.match(/\n  select:\n([\s\S]*?)(?=\n  [\w-]+:\n|\s*$)/)?.[1];
  const suites = workflow.match(/\n  suites:\n([\s\S]*?)(?=\n  [\w-]+:\n|\s*$)/)?.[1];
  assert.match(selection, /if: github\.event_name == 'pull_request' \|\| \(github\.event_name == 'push'/);
  assert.match(suites, /FULL_SUITE_RUN: \$\{\{ needs\.select\.outputs\.full_suite \}\}/);
  assert.match(suites, /if \[\[ "\$EVENT_NAME" != workflow_dispatch && "\$FULL_SUITE_RUN" != true \]\]/);
  assert.match(suites, /needs: select/);
  const condition = suites.match(/^\s*if: \$\{\{ (.*?) \}\}$/m)?.[1];
  const matrix = suites.match(/^\s*shard: \$\{\{ (.*?) \}\}$/m)?.[1];
  assert.ok(condition);
  assert.ok(matrix);
  const github = { event_name: 'workflow_dispatch', ref: 'refs/heads/feature' };
  const needs = { select: { result: 'skipped', outputs: {} } };
  const runSuites = new Function('github', 'needs', 'cancelled', `return (${condition})`);
  const getShards = new Function('github', 'needs', 'fromJSON', `return (${matrix})`);
  assert.equal(runSuites(github, needs, () => false), true);
  assert.deepEqual(getShards(github, needs, JSON.parse), [0, 1, 2, 3, 4, 5, 6, 7]);
  const candidate = { event_name: 'workflow_dispatch', ref: 'refs/heads/zf-verdict/abc123' };
  assert.equal(runSuites(candidate, needs, () => false), true);
  assert.deepEqual(getShards(candidate, needs, JSON.parse), [0, 1, 2, 3, 4, 5, 6, 7]);
  assert.equal(runSuites({ ...github, ref: 'refs/tags/v1' }, needs, () => false), true);
  assert.equal(runSuites(github, needs, () => true), false);
  const pullRequest = { event_name: 'pull_request', ref: 'refs/pull/1/merge', event: { pull_request: { draft: false } } };
  const selected = { select: { result: 'success', outputs: { suites: '["engine/suite.test.sh"]', shards: '[0]' } } };
  assert.equal(runSuites(pullRequest, selected, () => false), true);
  assert.equal(runSuites({ ...pullRequest, event: { pull_request: { draft: true } } }, selected, () => false), false);
  assert.deepEqual(getShards(pullRequest, selected, JSON.parse), [0]);
  const mainPush = { event_name: 'push', ref: 'refs/heads/main' };
  assert.equal(runSuites(mainPush, selected, () => false), true);
  assert.deepEqual(getShards(mainPush, selected, JSON.parse), [0]);
  selected.select.outputs.suites = '[]';
  assert.equal(runSuites(pullRequest, selected, () => false), false);
  assert.equal(runSuites(mainPush, selected, () => false), true);
  assert.deepEqual(getShards(mainPush, selected, JSON.parse), [0]);
  selected.select.result = 'failure';
  selected.select.outputs.suites = '["engine/suite.test.sh"]';
  assert.equal(runSuites(pullRequest, selected, () => false), false);
});

test('heavy Linux jobs follow vars.ZF_LINUX_RUNNER, fork PRs always stay on the hosted runner', () => {
  const read = name => readFileSync(new URL(`../.github/workflows/${name}.yml`, import.meta.url), 'utf8');
  const jobRunsOn = (text, job) => text.match(new RegExp(`\\n  ${job}:\\n[\\s\\S]*?\\n    runs-on: \\\$\\{\\{ (.*?) \\}\\}\\n`))?.[1];
  const engine = read('engine-tests');
  const jobs = [
    [jobRunsOn(engine, 'select'), 'engine-tests select'],
    [jobRunsOn(engine, 'suites'), 'engine-tests suites'],
    [jobRunsOn(read('cli-tests'), 'cli'), 'cli-tests cli'],
    [jobRunsOn(read('clean-host-install'), 'clean-host-install'), 'clean-host-install'],
  ];
  const self = ['self-hosted', 'linux', 'mypc'];
  const evaluate = (expression, github, vars, os = 'ubuntu-latest') =>
    new Function('github', 'vars', 'matrix', 'fromJSON', `return (${expression})`)(github, vars, { os }, JSON.parse);
  const push = { event_name: 'push', repository: 'o/r', event: {} };
  const pr = head => ({ event_name: 'pull_request', repository: 'o/r', event: { pull_request: { head: { repo: { full_name: head } } } } });
  const set = { ZF_LINUX_RUNNER: JSON.stringify(self) };
  for (const [expression, name] of jobs) {
    assert.ok(expression, `${name} must read its runner from an expression`);
    assert.equal(evaluate(expression, push, {}), 'ubuntu-24.04', `${name}: variable unset keeps the hosted runner`);
    assert.deepEqual(evaluate(expression, push, set), self, `${name}: main push follows the variable`);
    assert.deepEqual(evaluate(expression, pr('o/r'), set), self, `${name}: same-repo PR follows the variable`);
    assert.equal(evaluate(expression, pr('fork/r'), set), 'ubuntu-24.04', `${name}: fork PR must stay hosted`);
  }
  assert.equal(evaluate(jobs[3][0], push, set, 'macos-15-intel'), 'macos-15-intel');
});

test('only non-batch pull_request selections skip tests that merely mention a changed file name', () => {
  assert.match(workflow, /HEAD_REF: \$\{\{ github\.head_ref \}\}/);
  assert.match(workflow, /if \[\[ "\$EVENT_NAME" == pull_request && "\$HEAD_REF" != batch\/\* \]\]; then focus_direct=1; fi/);
  assert.match(workflow, /ZF_FOCUS_DIRECT="\$focus_direct" node engine\/focused-test-paths\.mjs --range/);
  assert.match(workflow, /focus_direct=0\n/);
});
