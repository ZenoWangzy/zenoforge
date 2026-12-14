import { appendFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const pageSize = 100;
const timeout = 12000;
const shaPattern = /^[0-9a-f]{40}$/i;
const runNormally = Object.freeze({ batchSquash: false, skipSuites: false });
const runBatchSuites = Object.freeze({ batchSquash: true, skipSuites: false });
const skipBatchSuites = Object.freeze({ batchSquash: true, skipSuites: true });
const title = (process.env.HEAD_COMMIT_MESSAGE ?? '').split(/\r?\n/, 1)[0];
const isBatchPush =
  process.env.GITHUB_EVENT_NAME === 'push' &&
  process.env.GITHUB_REF === 'refs/heads/main' &&
  title.startsWith('batch: land');

const writeDecision = ({ batchSquash, skipSuites }) => {
  const output = `batch_squash=${batchSquash}\nskip_suites=${skipSuites}\n`;
  if (process.env.GITHUB_OUTPUT) appendFileSync(process.env.GITHUB_OUTPUT, output);
  else process.stdout.write(output);
};

const writeSummary = (number, headSha, treeSha, suiteCount) => {
  if (!process.env.GITHUB_STEP_SUMMARY) return;
  appendFileSync(
    process.env.GITHUB_STEP_SUMMARY,
    `## Suites skipped\n\nMain batch squash matches PR #${number} head \`${headSha.slice(0, 12)}\` tree \`${treeSha}\`; all ${suiteCount} suites check-runs succeeded.\n`,
  );
};

const api = (endpoint, paginate) => {
  const args = ['api'];
  if (paginate) args.push('--paginate', '--slurp');
  args.push(endpoint);
  const result = spawnSync('gh', args, { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024, timeout });
  if (result.error || result.status !== 0) return null;
  try {
    return JSON.parse(result.stdout);
  } catch {
    return null;
  }
};

const pages = (value) => (Array.isArray(value) ? value : null);

const decide = () => {
  if (!isBatchPush) return runNormally;

  const repository = process.env.GITHUB_REPOSITORY;
  const commitSha = process.env.GITHUB_SHA;
  if (!repository || !commitSha || !shaPattern.test(commitSha)) return runBatchSuites;

  const associatedPages = pages(api(`repos/${repository}/commits/${commitSha}/pulls?per_page=${pageSize}`, true));
  if (!associatedPages) return runBatchSuites;
  const associatedPulls = associatedPages.flatMap((page) => (Array.isArray(page) ? page : []));
  const batchPulls = associatedPulls.filter(
    (pull) =>
      typeof pull.title === 'string' &&
      pull.title.startsWith('batch: land') &&
      pull.merge_commit_sha === commitSha &&
      typeof pull.head?.ref === 'string' &&
      pull.head.ref.startsWith('batch/') &&
      typeof pull.head.sha === 'string' &&
      shaPattern.test(pull.head.sha),
  );
  if (batchPulls.length !== 1) return runBatchSuites;

  const pull = batchPulls[0];
  const headSha = pull.head.sha;
  const headCommit = api(`repos/${repository}/commits/${headSha}`, false);
  const headTree = headCommit?.commit?.tree?.sha;
  if (typeof headTree !== 'string' || !shaPattern.test(headTree)) return runBatchSuites;

  const currentTreeResult = spawnSync('git', ['rev-parse', '--verify', `${commitSha}^{tree}`], {
    encoding: 'utf8',
    maxBuffer: 1024 * 1024,
    timeout,
  });
  const currentTree = currentTreeResult.status === 0 ? currentTreeResult.stdout.trim() : '';
  if (!shaPattern.test(currentTree) || currentTree !== headTree) return runBatchSuites;

  const checkPages = pages(api(`repos/${repository}/commits/${headSha}/check-runs?per_page=${pageSize}`, true));
  if (!checkPages) return runBatchSuites;
  const checkRuns = checkPages.flatMap((page) => (Array.isArray(page?.check_runs) ? page.check_runs : []));
  const totalCount = checkPages[0]?.total_count;
  if (!Number.isInteger(totalCount) || totalCount !== checkRuns.length) return runBatchSuites;
  const suiteRuns = checkRuns.filter(
    (run) => run.app?.slug === 'github-actions' && /^suites(?: \(.+\))?$/.test(run.name ?? ''),
  );
  if (suiteRuns.length === 0 || suiteRuns.some((run) => run.status !== 'completed' || run.conclusion !== 'success')) {
    return runBatchSuites;
  }

  writeSummary(pull.number, headSha, headTree, suiteRuns.length);
  return skipBatchSuites;
};

let decision;
try {
  decision = decide();
} catch {
  decision = isBatchPush ? runBatchSuites : runNormally;
}
writeDecision(decision);
