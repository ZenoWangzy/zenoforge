import { execFileSync } from 'node:child_process';

const workflowPath = '.github/workflows/engine-tests.yml';

function command(file, args, cwd = process.cwd()) {
  return execFileSync(file, args, {
    cwd,
    encoding: 'utf8',
    maxBuffer: 4 * 1024 * 1024,
    stdio: ['ignore', 'pipe', 'ignore'],
  }).trim();
}

function repository(cwd) {
  if (process.env.GITHUB_REPOSITORY) return process.env.GITHUB_REPOSITORY;
  const remote = command('git', ['remote', 'get-url', 'origin'], cwd);
  const match = remote.match(/github\.com[:/]([^/\s]+\/[^/\s]+?)(?:\.git)?$/);
  if (!match) throw new Error('origin is not a GitHub repository');
  return match[1];
}

function workflowRuns(repo, headSha, event, cwd) {
  const endpoint = `repos/${repo}/actions/workflows/engine-tests.yml/runs?head_sha=${headSha}&event=${event}&per_page=100`;
  const output = command('gh', ['api', '--paginate', endpoint], cwd);
  return output.split(/\r?\n/).filter(Boolean).flatMap((page) => {
    const value = JSON.parse(page);
    if (Array.isArray(value)) return value.flatMap((item) => item.workflow_runs ?? []);
    return value.workflow_runs ?? [];
  });
}

function greenSuiteSelection(repo, run, requireSuite, cwd) {
  const endpoint = `repos/${repo}/actions/runs/${run.id}/jobs?per_page=100&filter=all`;
  const pages = command('gh', ['api', '--paginate', endpoint], cwd)
    .split(/\r?\n/).filter(Boolean).map((page) => JSON.parse(page));
  if (pages.length === 0 || pages.some((page) =>
    !page || typeof page !== 'object' || !Array.isArray(page.jobs) || !Number.isSafeInteger(page.total_count))) return false;
  const jobs = pages.flatMap((page) => page.jobs);
  if (pages.some((page) => page.total_count > jobs.length) || jobs.length === 0
    || jobs.some((job) => !job || typeof job !== 'object' || !Number.isSafeInteger(job.id)
      || job.run_id !== run.id || !Number.isSafeInteger(job.run_attempt) || job.head_sha !== run.head_sha
      || typeof job.name !== 'string' || typeof job.status !== 'string')) return false;
  const attempts = jobs.filter((job) => job.name === 'select').map((job) => job.run_attempt);
  if (attempts.length === 0) return false;
  const attempt = Math.max(...attempts);
  const selectors = jobs.filter((job) => job.name === 'select' && job.run_attempt === attempt);
  if (selectors.length !== 1 || selectors[0].status !== 'completed' || selectors[0].conclusion !== 'success') return false;
  const selection = jobs.filter((job) => job.run_attempt === attempt && job.name.startsWith('suites'));
  if (selection.length === 0) return !requireSuite;
  const names = selection.map((job) => job.name);
  if (names.some((name) => !/^suites \([0-9]+\)$/.test(name)) || new Set(names).size !== names.length) return false;
  return names.every((name) => {
    const matching = jobs.filter((job) => job.run_attempt >= attempt && job.name === name);
    const latest = matching.reduce((current, job) =>
      !current || job.run_attempt > current.run_attempt || (job.run_attempt === current.run_attempt && job.id > current.id)
        ? job : current, null);
    return latest?.status === 'completed' && latest.conclusion === 'success';
  });
}

function latestSuccessfulRun(runs, { headSha, event, prNumber, branch }) {
  const matching = runs.filter((run) =>
    run && typeof run === 'object'
    && Number.isSafeInteger(run.id)
    && run.head_sha === headSha
    && run.event === event
    && run.path === workflowPath
    && (!prNumber || (Array.isArray(run.pull_requests)
      && run.pull_requests.some((pr) => pr?.number === prNumber)))
    && (!branch || run.head_branch === branch));
  const green = matching.filter((run) => run.status === 'completed' && run.conclusion === 'success');
  if (green.length === 0) return null;
  return green.reduce((current, run) => run.id > current.id ? run : current);
}

function pureMergeParents(cwd, headSha) {
  const [parentLine, headTree] = command('git', ['show', '-s', '--format=%P%x09%T', headSha], cwd).split('\t');
  const parents = parentLine?.split(' ').filter(Boolean) ?? [];
  if (parents.length !== 2 || !/^[0-9a-f]{40}$/.test(headTree ?? '')) return null;
  const [previousHead, mainSha] = parents;
  const ancestor = command('git', ['merge-base', '--is-ancestor', mainSha, 'refs/remotes/origin/main'], cwd);
  const mergeTree = command('git', ['merge-tree', '--write-tree', previousHead, mainSha], cwd).split(/\r?\n/, 1)[0];
  if (ancestor !== '' || mergeTree !== headTree) return null;
  return { previousHead, mainSha };
}

function eligibleReuse(cwd, prNumber, headSha) {
  const parents = pureMergeParents(cwd, headSha);
  if (!parents) return null;
  const repo = repository(cwd);
  const prRun = latestSuccessfulRun(workflowRuns(repo, parents.previousHead, 'pull_request', cwd), {
    headSha: parents.previousHead,
    event: 'pull_request',
    prNumber,
  });
  if (!prRun || !greenSuiteSelection(repo, prRun, true, cwd)) return null;
  const mainRun = latestSuccessfulRun(workflowRuns(repo, parents.mainSha, 'push', cwd), {
    headSha: parents.mainSha,
    event: 'push',
    branch: 'main',
  });
  if (!mainRun || !greenSuiteSelection(repo, mainRun, false, cwd)) return null;
  return {
    previousHead: parents.previousHead,
    mainSha: parents.mainSha,
    prRunId: prRun.id,
    mainRunId: mainRun.id,
  };
}

const [prArg, headSha] = process.argv.slice(2);
const prNumber = Number(prArg);
if (!/^\d+$/.test(prArg ?? '') || !Number.isSafeInteger(prNumber) || prNumber < 1
  || !/^[0-9a-f]{40}$/.test(headSha ?? '')) process.exit(2);

try {
  const reuse = eligibleReuse(process.cwd(), prNumber, headSha);
  if (!reuse) process.exit(1);
  process.stdout.write(`${JSON.stringify(reuse)}\n`);
} catch {
  process.exit(1);
}
