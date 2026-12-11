import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { test } from 'node:test';

const helper = new URL('./update-branch-reuse.mjs', import.meta.url);

function git(cwd, ...args) {
  return execFileSync('git', args, { cwd, encoding: 'utf8' }).trim();
}

function fixture() {
  const root = mkdtempSync(join(tmpdir(), 'zf-update-branch-reuse-'));
  const repo = join(root, 'repo');
  const bin = join(root, 'bin');
  mkdirSync(repo);
  mkdirSync(bin);
  git(root, 'init', '-q', '-b', 'main', repo);
  git(repo, 'config', 'user.name', 'Test');
  git(repo, 'config', 'user.email', 'test@example.invalid');
  writeFileSync(join(repo, 'base.txt'), 'base\n');
  git(repo, 'add', 'base.txt');
  git(repo, 'commit', '-q', '-m', 'base');
  git(repo, 'switch', '-q', '-c', 'pr');
  writeFileSync(join(repo, 'pr.txt'), 'pr\n');
  git(repo, 'add', 'pr.txt');
  git(repo, 'commit', '-q', '-m', 'PR change');
  const previousHead = git(repo, 'rev-parse', 'HEAD');
  git(repo, 'switch', '-q', 'main');
  writeFileSync(join(repo, 'main.txt'), 'main\n');
  git(repo, 'add', 'main.txt');
  git(repo, 'commit', '-q', '-m', 'main change');
  const mainSha = git(repo, 'rev-parse', 'HEAD');
  git(repo, 'update-ref', 'refs/remotes/origin/main', mainSha);
  git(repo, 'remote', 'add', 'origin', 'https://github.com/example/zenoforge');
  git(repo, 'switch', '-q', 'pr');
  git(repo, 'merge', '-q', '--no-ff', 'main', '-m', 'Merge main into PR');
  const headSha = git(repo, 'rev-parse', 'HEAD');
  const prRuns = join(root, 'pr-runs.json');
  const mainRuns = join(root, 'main-runs.json');
  const prJobs = join(root, 'pr-jobs.json');
  const mainJobs = join(root, 'main-jobs.json');
  const gh = join(bin, 'gh');
  writeFileSync(gh, `#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    *"/runs/$GH_TEST_PR_RUN_ID/jobs?"*) cat "$GH_TEST_PR_JOBS"; exit $? ;;
    *"/runs/$GH_TEST_MAIN_RUN_ID/jobs?"*) cat "$GH_TEST_MAIN_JOBS"; exit $? ;;
    *"head_sha=$GH_TEST_PR_SHA"*) cat "$GH_TEST_PR_RUNS"; exit $? ;;
    *"head_sha=$GH_TEST_MAIN_SHA"*) cat "$GH_TEST_MAIN_RUNS"; exit $? ;;
  esac
done
exit 1
`);
  chmodSync(gh, 0o755);
  const run = (head, conclusion, id, event, extra = {}) => ({
    id,
    head_sha: head,
    event,
    path: '.github/workflows/engine-tests.yml',
    status: 'completed',
    conclusion,
    pull_requests: event === 'pull_request' ? [{ number: 17 }] : [],
    ...(event === 'push' ? { head_branch: 'main' } : {}),
    ...extra,
  });
  writeFileSync(prRuns, JSON.stringify({ workflow_runs: [run(previousHead, 'success', 101, 'pull_request')] }));
  writeFileSync(mainRuns, JSON.stringify({ workflow_runs: [run(mainSha, 'success', 202, 'push')] }));
  const jobs = (head, runId, names) => ({
    total_count: names.length + 1,
    jobs: [
      { id: runId * 10, run_id: runId, run_attempt: 1, head_sha: head, name: 'select', status: 'completed', conclusion: 'success' },
      ...names.map((name, index) => ({
        id: runId * 10 + index + 1,
        run_id: runId,
        run_attempt: 1,
        head_sha: head,
        name,
        status: 'completed',
        conclusion: 'success',
      })),
    ],
  });
  writeFileSync(prJobs, JSON.stringify(jobs(previousHead, 101, ['suites (0)'])));
  writeFileSync(mainJobs, JSON.stringify(jobs(mainSha, 202, ['suites (0)'])));
  return { root, repo, bin, previousHead, mainSha, headSha, prRuns, mainRuns, prJobs, mainJobs };
}

function inspect(f, head = f.headSha) {
  return spawnSync(process.execPath, [helper.pathname, '17', head], {
    cwd: f.repo,
    encoding: 'utf8',
    env: {
      ...process.env,
      PATH: `${f.bin}${delimiter}${process.env.PATH}`,
      GITHUB_REPOSITORY: 'example/zenoforge',
      GH_TEST_PR_SHA: f.previousHead,
      GH_TEST_MAIN_SHA: f.mainSha,
      GH_TEST_PR_RUNS: f.prRuns,
      GH_TEST_MAIN_RUNS: f.mainRuns,
      GH_TEST_PR_RUN_ID: '101',
      GH_TEST_MAIN_RUN_ID: '202',
      GH_TEST_PR_JOBS: f.prJobs,
      GH_TEST_MAIN_JOBS: f.mainJobs,
    },
  });
}

test('pure update-branch head reuses successful PR and main runs', () => {
  const f = fixture();
  try {
    const result = inspect(f);
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(JSON.parse(result.stdout), {
      previousHead: f.previousHead,
      mainSha: f.mainSha,
      prRunId: 101,
      mainRunId: 202,
    });
  } finally {
    rmSync(f.root, { recursive: true, force: true });
  }
});

test('head with one extra file change does not reuse the old runs', () => {
  const f = fixture();
  try {
    writeFileSync(join(f.repo, 'extra.txt'), 'extra\n');
    git(f.repo, 'add', 'extra.txt');
    git(f.repo, 'commit', '-q', '-m', 'extra PR change');
    const result = inspect(f, git(f.repo, 'rev-parse', 'HEAD'));
    assert.equal(result.status, 1);
    assert.equal(result.stdout, '');
  } finally {
    rmSync(f.root, { recursive: true, force: true });
  }
});

test('merge head with an extra file in the merge tree does not reuse the old runs', () => {
  const f = fixture();
  try {
    git(f.repo, 'reset', '--hard', f.previousHead);
    const merge = spawnSync('git', ['merge', '--no-commit', '--no-ff', 'main'], {
      cwd: f.repo,
      encoding: 'utf8',
    });
    assert.equal(merge.status, 0, merge.stderr);
    writeFileSync(join(f.repo, 'extra.txt'), 'extra in merge tree\n');
    git(f.repo, 'add', 'extra.txt');
    git(f.repo, 'commit', '-q', '-m', 'Merge main with an extra file change');
    const head = git(f.repo, 'rev-parse', 'HEAD');
    assert.equal(git(f.repo, 'show', '-s', '--format=%P', head).split(' ').length, 2);
    const result = inspect(f, head);
    assert.equal(result.status, 1);
    assert.equal(result.stdout, '');
  } finally {
    rmSync(f.root, { recursive: true, force: true });
  }
});

test('a previous update-branch reuse run falls back to full CI as the next base', () => {
  const f = fixture();
  try {
    writeFileSync(f.prJobs, JSON.stringify({
      total_count: 2,
      jobs: [
        {
          id: 1010,
          run_id: 101,
          run_attempt: 1,
          head_sha: f.previousHead,
          name: 'select',
          status: 'completed',
          conclusion: 'success',
          steps: [{
            name: 'Confirm update-branch reuse marker',
            status: 'completed',
            conclusion: 'success',
          }],
        },
        {
          id: 1011,
          run_id: 101,
          run_attempt: 1,
          head_sha: f.previousHead,
          name: 'suites',
          status: 'completed',
          conclusion: 'skipped',
        },
      ],
    }));
    const result = inspect(f);
    assert.equal(result.status, 1);
    assert.equal(result.stdout, '');
  } finally {
    rmSync(f.root, { recursive: true, force: true });
  }
});

test('missing green main run does not qualify for reuse', () => {
  const f = fixture();
  try {
    writeFileSync(f.mainRuns, JSON.stringify({ workflow_runs: [{
      id: 202,
      head_sha: f.mainSha,
      event: 'push',
      path: '.github/workflows/engine-tests.yml',
      status: 'completed',
      conclusion: 'failure',
      head_branch: 'main',
    }] }));
    const result = inspect(f);
    assert.equal(result.status, 1);
    assert.equal(result.stdout, '');
  } finally {
    rmSync(f.root, { recursive: true, force: true });
  }
});

test('PR run without matching PR identity does not qualify for reuse', () => {
  const f = fixture();
  try {
    writeFileSync(f.prRuns, JSON.stringify({ workflow_runs: [{
      id: 101,
      head_sha: f.previousHead,
      event: 'pull_request',
      path: '.github/workflows/engine-tests.yml',
      status: 'completed',
      conclusion: 'success',
      pull_requests: [],
    }] }));
    const result = inspect(f);
    assert.equal(result.status, 1);
    assert.equal(result.stdout, '');
  } finally {
    rmSync(f.root, { recursive: true, force: true });
  }
});
