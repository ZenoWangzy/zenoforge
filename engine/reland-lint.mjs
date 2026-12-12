import { execFileSync, spawnSync } from 'node:child_process';
import path from 'node:path';
import { focusedTestPaths } from './focused-test-paths.mjs';
import { escapeTestCommand } from './mac-autopilot/scheduler.d/escape-suite-runner.mjs';

export const reLandLint = {
  classTag: 'relanded-change-has-catching-test',
  mode: 'enforce',
  alternative: 'A re-land or a change matching an active revert class must name a registered escape test and run the original revert through measure-revert-catchability.sh; the replay must print caught and name that test. A PR that closes an incident ticket must change the class source or its registered escape test.',
};

const incidentClassMarker = /<!-- zf-revert-incident-class:v1:([0-9a-f]{40}):([A-Za-z0-9+/=]+) -->/g;
const incidentClassSearch = 'in:comments';
const incidentCloseCorrelationMs = 10 * 60 * 1000;

const reLandPattern = /\bre[\s-]?(?:land(?:ed|ing|s)?|appl(?:y|ied|ies|ying))\b/i;

function mainCiRunHasSuiteSuccess(run) {
  const suites = Array.isArray(run?.jobs)
    ? run.jobs.filter((job) => /^suites(?: \(|$)/.test(String(job?.name ?? '')))
    : [];
  return suites.length > 0
    && suites.every((job) => job.status === 'completed' && job.conclusion === 'success');
}

export function reLandPullRequest({ title = '', body = '' } = {}) {
  const text = `${title}\n${body}`;
  const sourcePrs = new Set();
  const titleCandidate = reLandPattern.test(title);
  for (const line of text.split(/\r?\n/)) {
    const references = new Set();
    if (reLandPattern.test(line)) {
      for (const match of line.matchAll(/#([1-9][0-9]*)/g)) {
        const before = line.slice(Math.max(0, match.index - 12), match.index);
        if (!/(?:refs|closes|fixes|resolves)\s*$/i.test(before)) references.add(Number(match[1]));
      }
    }
    for (const match of line.matchAll(/\b(?:original|previous|prior|source|reverted)\s+(?:PR|pull request)\s+#([1-9][0-9]*)\b|\b(?:PR|pull request)\s+#([1-9][0-9]*)\s+(?:was|is|has been|got)\s+reverted\b|\brevert(?:ed|ing)?\s+(?:of|for|from)\s+(?:PR|pull request)\s+#([1-9][0-9]*)\b/gi)) {
      const before = line.slice(Math.max(0, match.index - 12), match.index);
      if (!/(?:refs|closes|fixes|resolves)\s*$/i.test(before)) {
        references.add(Number(match[1] ?? match[2] ?? match[3]));
      }
    }
    if (titleCandidate) {
      for (const match of line.matchAll(/#([1-9][0-9]*)\s+(?:(?:was|is|has been)\s+)?revert(?:ed|ing|s)?\b/gi)) {
        const before = line.slice(Math.max(0, match.index - 12), match.index);
        if (!/(?:refs|closes|fixes|resolves)\s*$/i.test(before)) references.add(Number(match[1]));
      }
    }
    for (const sourcePr of references) sourcePrs.add(sourcePr);
  }
  return {
    candidate: titleCandidate || sourcePrs.size > 0,
    sourcePrs: [...sourcePrs].sort((left, right) => left - right),
  };
}

function escapeTestLines(body) {
  return [...String(body ?? '').matchAll(/^[ \t]*(?:[-*][ \t]+)?escape-test:[ \t]*(\S+)[ \t]*$/gm)]
    .map((match) => match[1]);
}

function escapeTestFromBody(body) {
  const matches = escapeTestLines(body);
  return matches.length === 1 ? matches[0] : '';
}

function escapeTestsFromBody(body) {
  return [...new Set(escapeTestLines(body))];
}

function reportSectionHasContent(body, section) {
  const lines = String(body ?? '').split(/\r?\n/);
  let inside = false;
  for (const line of lines) {
    if (/^##[ \t]/.test(line)) {
      if (inside) return false;
      inside = new RegExp(`^## ${section}[ \\t]*$`).test(line);
      continue;
    }
    if (inside && line.trim()) return true;
  }
  return false;
}

function isRepoPath(value) {
  if (typeof value !== 'string' || value.length === 0 || value.includes('\0')
      || value.includes('\\') || value.startsWith('/')) return false;
  const parts = value.split('/');
  return parts.every((part) => part && part !== '.' && part !== '..') && path.posix.normalize(value) === value;
}

function closingIssueNumbers(body) {
  return new Set([...String(body ?? '').matchAll(/\b(?:fix(?:es)?|close[sd]?|resolve[sd]?)\s+#([1-9][0-9]*)\b/gi)]
    .map((match) => Number(match[1])));
}

function issueBodies(issue) {
  return [String(issue?.body ?? ''), ...(Array.isArray(issue?.comments)
    ? issue.comments.map((comment) => String(comment?.body ?? ''))
    : [])];
}

export function revertIncidentGuardShas(issue, comments = [], mergedPullRequests = []) {
  if (String(issue?.state ?? '').toUpperCase() !== 'CLOSED') return [];
  const closedAt = Date.parse(issue.closedAt ?? issue.closed_at ?? '');
  if (!Number.isFinite(closedAt)) return [];
  const nearClose = (value) => {
    const timestamp = Date.parse(value ?? '');
    return Number.isFinite(timestamp) && Math.abs(timestamp - closedAt) <= incidentCloseCorrelationMs;
  };
  const guardShas = new Set();
  for (const comment of comments) {
    if (!nearClose(comment?.created_at)) continue;
    const body = String(comment?.body ?? '');
    for (const match of body.matchAll(/^结案：land-queue ticket=[0-9]{20} sha=([0-9a-f]{40}) outcome=green$|^close Commit: ([0-9a-f]{40})$/gm)) {
      guardShas.add(match[1] ?? match[2]);
    }
  }
  for (const pullRequest of mergedPullRequests) {
    const mergeSha = pullRequest?.mergeCommit?.oid;
    if (pullRequest?.state === 'MERGED' && pullRequest.baseRefName === 'main'
        && nearClose(pullRequest.mergedAt) && /^[0-9a-f]{40}$/.test(mergeSha ?? '')) guardShas.add(mergeSha);
  }
  return [...guardShas];
}

export function parseRevertIncidentClasses(issues) {
  const classes = [];
  for (const issue of issues) {
    const number = Number(issue?.number);
    const state = String(issue?.state ?? '').toUpperCase();
    if (!Number.isSafeInteger(number) || number < 1) throw new Error('revert incident class issue has an invalid number');
    for (const body of issueBodies(issue)) {
      incidentClassMarker.lastIndex = 0;
      for (const match of body.matchAll(incidentClassMarker)) {
        let record;
        try {
          record = JSON.parse(Buffer.from(match[2], 'base64').toString('utf8'));
        } catch {
          throw new Error(`revert incident class on issue #${number} is not valid JSON`);
        }
        const sourcePaths = record?.source_paths;
        const guardShas = Array.isArray(issue.guard_shas) ? [...new Set(issue.guard_shas)] : [];
        if (record?.schema_version !== 1 || Number(record.issue) !== number
            || record.revert_sha !== match[1] || !/^[0-9a-f]{40}$/.test(record.culprit_sha ?? '')
            || !/^[0-9a-f]{40}$/.test(record.red_sha ?? '') || !/^[1-9][0-9]*$/.test(String(record.run_id ?? ''))
            || !/^[A-Za-z0-9_.-]+$/.test(record.workflow ?? '')
            || typeof record.failure_signature !== 'string' || !record.failure_signature.trim()
            || !Array.isArray(sourcePaths) || sourcePaths.length === 0 || !sourcePaths.every(isRepoPath)
            || guardShas.some((sha) => !/^[0-9a-f]{40}$/.test(sha))) {
          throw new Error(`revert incident class on issue #${number} has invalid fields`);
        }
        classes.push({
          ...record,
          issue_state: state,
          closed_at: String(issue.closedAt ?? issue.closed_at ?? ''),
          guard_shas: guardShas,
        });
      }
    }
  }
  const seen = new Map();
  for (const incident of classes) {
    const prior = seen.get(incident.revert_sha);
    if (prior && JSON.stringify(prior) !== JSON.stringify(incident)) {
      throw new Error(`revert incident class ${incident.revert_sha} appears with different records`);
    }
    seen.set(incident.revert_sha, incident);
  }
  return [...seen.values()];
}

export function revertIncidentClassResolved(incident, successfulMainRuns = []) {
  if (incident.issue_state !== 'CLOSED' || !incident.closed_at) return false;
  if (!Number.isFinite(Date.parse(incident.closed_at)) || !Array.isArray(incident.guard_shas)
      || incident.guard_shas.length === 0) return false;
  return successfulMainRuns.some((run) => {
    return incident.guard_shas.includes(run?.head_sha)
      && run.event === 'push' && run.head_branch === 'main'
      && /^[0-9a-f]{40}$/.test(run.head_sha ?? '')
      && run.status === 'completed' && run.conclusion === 'success'
      && mainCiRunHasSuiteSuccess(run);
  });
}

export function revertIncidentClassCheckFailure({
  body = '',
  paths = [],
  classes = [],
  head = '',
  testsForClass = () => [],
  replay = () => null,
} = {}) {
  const closingTickets = closingIssueNumbers(body);
  const relevant = classes.filter((incident) => incident.source_paths.some((sourcePath) => paths.includes(sourcePath))
    || closingTickets.has(incident.issue));
  if (relevant.length === 0) return null;
  const rootCausePresent = reportSectionHasContent(body, 'root-cause');
  const namedTests = escapeTestsFromBody(body);
  const failures = [];
  for (const incident of relevant) {
    const relatedTests = [...new Set(testsForClass(incident))];
    const candidates = namedTests.filter((testPath) => relatedTests.includes(testPath));
    const context = `ticket=#${incident.issue} revert=${incident.revert_sha} run=${incident.run_id} signature=${incident.failure_signature}`;
    const sourceTouched = incident.source_paths.some((sourcePath) => paths.includes(sourcePath));
    const closesTicket = closingTickets.has(incident.issue);
    if (!rootCausePresent) failures.push(`${context} missing non-empty ## root-cause`);
    if (namedTests.length === 0) {
      failures.push(`${context} missing escape-test line`);
      continue;
    }
    if (candidates.length === 0) {
      failures.push(`${context} no named registered escape-test matches its source paths`);
      continue;
    }
    if (closesTicket && !sourceTouched && !candidates.some((testPath) => paths.includes(testPath))) {
      failures.push(`${context} closing guard must change its source path or registered escape-test`);
      continue;
    }
    if (!rootCausePresent) continue;
    let caught = false;
    const attempts = [];
    for (const testPath of candidates) {
      const result = replay(incident, testPath);
      if (result?.status === 0 && result.stdout === 'caught\n'
          && String(result.stderr ?? '').includes(`tests went red: ${testPath} rc=`)) {
        caught = true;
        break;
      }
      attempts.push(`${testPath}=${String(result?.stdout ?? '').trim() || `rc=${result?.status ?? 'unavailable'}`}`);
    }
    if (!caught) {
      const testPath = candidates[0];
      const command = `bash tools/measure-revert-catchability.sh ${shellQuote(incident.revert_sha)} --head ${shellQuote(head || '<head-sha>')} --test ${shellQuote(testPath)}`;
      failures.push(`${context} replay=${attempts.join(',') || 'not caught'}; command: ${command}`);
    }
  }
  return failures.length ? failures.join('; ') : null;
}

function repositorySlug(repo) {
  const remote = git(repo, ['config', '--get', 'remote.origin.url']).trim().replace(/\.git$/, '');
  const slug = remote.split(/[:/]/).slice(-2).join('/');
  if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(slug)) throw new Error('repository origin does not identify an owner/repository');
  return slug;
}

function incidentComments(repo, slug, issue) {
  const output = execFileSync('gh', [
    'api', '--paginate', '--slurp',
    `repos/${slug}/issues/${issue.number}/comments`,
  ], { cwd: repo, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
  const comments = JSON.parse(output).flat()
    .map((comment) => ({ body: comment.body, created_at: comment.created_at }));
  const mergedPullRequests = [];
  if (String(issue.state ?? '').toUpperCase() === 'CLOSED') {
    const [owner, name] = slug.split('/');
    for (const reference of issue.closedByPullRequestsReferences ?? []) {
      if (reference?.repository?.name?.toLowerCase() !== name.toLowerCase()
          || reference?.repository?.owner?.login?.toLowerCase() !== owner.toLowerCase()
          || !Number.isSafeInteger(Number(reference.number)) || Number(reference.number) < 1) continue;
      mergedPullRequests.push(JSON.parse(execFileSync('gh', [
        'pr', 'view', String(reference.number), '--repo', slug,
        '--json', 'state,baseRefName,mergedAt,mergeCommit',
      ], { cwd: repo, encoding: 'utf8', maxBuffer: 2 * 1024 * 1024 })));
    }
  }
  const guardShas = revertIncidentGuardShas(issue, comments, mergedPullRequests);
  return { ...issue, comments, guard_shas: guardShas };
}

function loadRevertIncidentClasses(repo, paths, closingTickets = new Set()) {
  const slug = repositorySlug(repo);
  const matchingIssues = new Map();
  for (const sourcePath of new Set(paths.filter(isRepoPath))) {
    const quotedPath = sourcePath.replace(/[\\"]/g, '\\$&');
    const output = execFileSync('gh', [
      'issue', 'list', '--repo', slug, '--state', 'all',
      '--search', `"${quotedPath}" "Source path" ${incidentClassSearch}`,
      '--limit', '1000', '--json', 'number,state,closedAt,closedByPullRequestsReferences',
    ], { cwd: repo, encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 });
    for (const issue of JSON.parse(output)) matchingIssues.set(Number(issue.number), issue);
  }
  for (const number of closingTickets) {
    if (matchingIssues.has(number)) continue;
    const output = execFileSync('gh', [
      'issue', 'view', String(number), '--repo', slug,
      '--json', 'number,state,closedAt,closedByPullRequestsReferences',
    ], { cwd: repo, encoding: 'utf8', maxBuffer: 2 * 1024 * 1024 });
    const issue = JSON.parse(output);
    matchingIssues.set(Number(issue.number), issue);
  }
  return parseRevertIncidentClasses([...matchingIssues.values()].map((issue) => incidentComments(repo, slug, issue)));
}

function successfulMainRuns(repo, incidents) {
  const slug = repositorySlug(repo);
  const guardShas = new Set(incidents.flatMap((incident) => incident.guard_shas ?? []));
  const successfulRuns = [];
  for (const sha of guardShas) {
    const route = `repos/${slug}/actions/runs?head_sha=${sha}&per_page=100`;
    const output = execFileSync('gh', ['api', '--paginate', '--slurp', route], {
      cwd: repo, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
    });
    const pages = JSON.parse(output);
    if (!Array.isArray(pages)) throw new Error(`main engine-tests history for ${sha} is not a page array`);
    const runs = pages.flatMap((page) => Array.isArray(page?.workflow_runs) ? page.workflow_runs : []);
    for (const run of runs.filter((candidate) => candidate?.path === '.github/workflows/engine-tests.yml'
      && candidate.head_branch === 'main' && candidate.event === 'push'
      && candidate.status === 'completed' && candidate.conclusion === 'success'
      && candidate.head_sha === sha && Number.isSafeInteger(Number(candidate.id)) && Number(candidate.id) > 0)) {
      const jobsOutput = execFileSync('gh', [
        'api', `repos/${slug}/actions/runs/${run.id}/jobs?per_page=100&page=1`,
      ], { cwd: repo, encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 });
      const jobs = JSON.parse(jobsOutput)?.jobs;
      if (!Array.isArray(jobs)) throw new Error(`main engine-tests run ${run.id} has no jobs array`);
      const provenRun = { ...run, jobs };
      if (mainCiRunHasSuiteSuccess(provenRun)) successfulRuns.push(provenRun);
    }
  }
  return successfulRuns;
}

function runCatchabilityReplay(repo, revertCommit, head, testPath) {
  return spawnSync('bash', [
    path.join(repo, 'tools/measure-revert-catchability.sh'),
    revertCommit,
    '--head', head,
    '--test', testPath,
  ], {
    cwd: repo,
    encoding: 'utf8',
    timeout: 900_000,
    maxBuffer: 8 * 1024 * 1024,
  });
}

export function runRevertIncidentClassLint({
  repo,
  pullRequest,
  paths,
  head,
  classes = null,
  successfulMainRunsForTest = null,
  formatRefusal,
  log,
} = {}) {
  let incidents;
  try {
    incidents = classes ?? loadRevertIncidentClasses(repo, paths, closingIssueNumbers(pullRequest?.body));
  } catch (error) {
    const finding = `active revert incident classes unavailable: ${error instanceof Error ? error.message : String(error)}`;
    log(`lesson-lint: lesson=none incident_class=${reLandLint.classTag} verdict=defer reason=${JSON.stringify(finding)}`);
    return { failed: false, deferred: true, applicable: true, verdict: '' };
  }
  const closingTickets = closingIssueNumbers(pullRequest?.body);
  const relevant = incidents.filter((incident) => incident.source_paths.some((sourcePath) => paths.includes(sourcePath))
    || closingTickets.has(incident.issue));
  if (relevant.length === 0) return { failed: false, deferred: false, applicable: false, verdict: '' };

  const successfulRuns = successfulMainRunsForTest ?? new Map();
  const closedClasses = relevant.filter((incident) => incident.issue_state === 'CLOSED' && incident.closed_at
    && Array.isArray(incident.guard_shas) && incident.guard_shas.length > 0);
  if (!successfulMainRunsForTest && closedClasses.length > 0) {
    try {
      successfulRuns.set('main', successfulMainRuns(repo, closedClasses));
    } catch (error) {
      const finding = `main CI history unavailable: ${error instanceof Error ? error.message : String(error)}`;
      log(`lesson-lint: lesson=none incident_class=${reLandLint.classTag} verdict=defer reason=${JSON.stringify(finding)}`);
      return { failed: false, deferred: true, applicable: true, verdict: '' };
    }
  }
  const active = relevant.filter((incident) => !revertIncidentClassResolved(
    incident,
    successfulRuns instanceof Map ? successfulRuns.get('main') ?? [] : successfulRuns.main ?? [],
  ));
  if (active.length === 0) {
    log(`lesson-lint: lesson=none incident_class=${reLandLint.classTag} verdict=pass resolved=main-ci-green`);
    return { failed: false, deferred: false, applicable: true, verdict: 'pass' };
  }

  try {
    const resolvedHead = git(repo, ['rev-parse', '--verify', `${head}^{commit}`]).trim();
    const tracked = new Set(git(repo, ['ls-tree', '-r', '--name-only', resolvedHead]).trim().split(/\r?\n/).filter(Boolean));
    const tests = new Map(active.map((incident) => [incident.revert_sha,
      focusedTestPaths(incident.source_paths, tracked, { mappingRef: resolvedHead, cwd: repo })
        .filter((testPath) => escapeTestCommand(repo, resolvedHead, testPath) !== null)]));
    const failure = revertIncidentClassCheckFailure({
      body: pullRequest?.body ?? '',
      paths,
      classes: active,
      head: resolvedHead,
      testsForClass: (incident) => tests.get(incident.revert_sha) ?? [],
      replay: (incident, testPath) => runCatchabilityReplay(repo, incident.revert_sha, resolvedHead, testPath),
    });
    log(failure
      ? `lesson-lint: lesson=none incident_class=${reLandLint.classTag} verdict=fail ${formatRefusal(reLandLint.alternative, failure)}`
      : `lesson-lint: lesson=none incident_class=${reLandLint.classTag} verdict=pass active=${active.length}`);
    return { failed: Boolean(failure), deferred: false, applicable: true, verdict: failure ? 'fail' : 'pass' };
  } catch (error) {
    const finding = `revert incident class check unavailable: ${error instanceof Error ? error.message : String(error)}`;
    log(`lesson-lint: lesson=none incident_class=${reLandLint.classTag} verdict=defer reason=${JSON.stringify(finding)}`);
    return { failed: false, deferred: true, applicable: true, verdict: '' };
  }
}

function shellQuote(value) {
  return "'" + String(value).replace(/'/g, "'\\''") + "'";
}

export function reLandCheckFailure({
  title = '',
  body = '',
  state = 'OPEN',
  paths = [],
  head = '',
  revertCommit = '',
  escapeTestRegistered = false,
  replayResult = null,
} = {}) {
  if (String(state).toUpperCase() === 'MERGED') return null;
  const { candidate, sourcePrs } = reLandPullRequest({ title, body });
  if (!candidate) return null;
  const escapeTest = escapeTestFromBody(body);
  const command = `mypc-exec <worktree> -- bash tools/measure-revert-catchability.sh ${shellQuote(revertCommit || '<revert-commit>')} --head ${shellQuote(head || '<head-sha>')} --test ${shellQuote(escapeTest || '<package>/<test>')}`;
  let reason = '';
  if (sourcePrs.length !== 1) reason = `expected one reverted PR reference, found ${sourcePrs.length}`;
  else if (!revertCommit) reason = `revert commit for PR #${sourcePrs[0]} could not be resolved`;
  else if (!escapeTest) reason = 'missing exactly one escape-test line';
  else if (!paths.includes(escapeTest)) reason = `escape test was not changed: ${escapeTest}`;
  else if (!escapeTestRegistered) reason = `escape test is not registered: ${escapeTest}`;
  else if (replayResult?.status !== 0 || replayResult.stdout !== 'caught\n'
    || !String(replayResult.stderr ?? '').includes(`tests went red: ${escapeTest} rc=`)) {
    const replay = String(replayResult?.stdout ?? '').trim() || `rc=${replayResult?.status ?? 'unavailable'}`;
    reason = `replay=${replay}${replayResult?.stderr ? ` ${String(replayResult.stderr).trim()}` : ''}`;
  }
  if (!reason) return null;
  return `${reason}; source_pr=${sourcePrs.map((number) => `#${number}`).join(',') || 'unresolved'}; revert=${revertCommit || 'unresolved'}; command: ${command}`;
}

function git(repo, args) {
  return execFileSync('git', ['-C', repo, ...args], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
}

function pullRequestInfo(repo, pr) {
  return JSON.parse(execFileSync('gh', ['pr', 'view', String(pr), '--json', 'title,body,state'], {
    cwd: repo,
    encoding: 'utf8',
    maxBuffer: 8 * 1024 * 1024,
  }));
}

function revertCommitForPullRequest(repo, pr) {
  const entries = git(repo, ['log', 'origin/main', '--format=%H%x09%s', '--grep', `#${pr}`, '--regexp-ignore-case'])
    .split(/\r?\n/).filter(Boolean).map((line) => {
      const splitAt = line.indexOf('\t');
      return { sha: line.slice(0, splitAt), subject: line.slice(splitAt + 1) };
    });
  const byNumber = entries.find(({ subject }) => /^Revert\b/i.test(subject)
    && new RegExp(`#${pr}(?:\\D|$)`).test(subject))?.sha;
  if (byNumber) return byNumber;
  try {
    const mergeCommit = JSON.parse(execFileSync('gh', ['pr', 'view', String(pr), '--json', 'mergeCommit'], {
      cwd: repo,
      encoding: 'utf8',
      maxBuffer: 1024 * 1024,
    })).mergeCommit?.oid;
    if (!mergeCommit) return '';
    const reverted = git(repo, ['log', 'origin/main', '--format=%H%x09%s', '--grep', mergeCommit])
      .split(/\r?\n/).filter(Boolean).map((line) => {
        const splitAt = line.indexOf('\t');
        return { sha: line.slice(0, splitAt), subject: line.slice(splitAt + 1) };
      });
    return reverted.find(({ subject }) => /^Revert\b/i.test(subject))?.sha ?? '';
  } catch {
    return '';
  }
}

export function runReLandLint({ repo, pr, pullRequest = null, paths, head, formatRefusal, log }) {
  if (!pr) return { failed: false, deferred: false, verdict: '' };
  let info;
  try {
    info = pullRequest ?? pullRequestInfo(repo, pr);
  } catch (error) {
    const finding = `pull request #${pr} metadata unavailable: ${error instanceof Error ? error.message : String(error)}`;
    log(`lesson-lint: lesson=none incident_class=${reLandLint.classTag} verdict=defer reason=${JSON.stringify(finding)}`);
    return { failed: false, deferred: true, verdict: '' };
  }
  const candidate = reLandPullRequest(info);
  let reLandFailure = null;
  if (candidate.candidate) {
    const resolvedHead = git(repo, ['rev-parse', '--verify', `${head}^{commit}`]).trim();
    const revertCommit = candidate.sourcePrs.length === 1
      ? revertCommitForPullRequest(repo, candidate.sourcePrs[0])
      : '';
    const escapeTest = escapeTestFromBody(info.body);
    let escapeTestRegistered = false;
    if (escapeTest) {
      try {
        escapeTestRegistered = escapeTestCommand(repo, resolvedHead, escapeTest) !== null;
      } catch {}
    }
    const replayResult = revertCommit && escapeTest && paths.includes(escapeTest) && escapeTestRegistered
      ? runCatchabilityReplay(repo, revertCommit, resolvedHead, escapeTest)
      : null;
    reLandFailure = reLandCheckFailure({
      ...info,
      paths,
      head: resolvedHead,
      revertCommit,
      escapeTestRegistered,
      replayResult,
    });
    log(reLandFailure
      ? `lesson-lint: lesson=none incident_class=${reLandLint.classTag} verdict=fail ${formatRefusal(reLandLint.alternative, reLandFailure)}`
      : `lesson-lint: lesson=none incident_class=${reLandLint.classTag} verdict=pass`);
  }
  const classResult = runRevertIncidentClassLint({
    repo,
    pullRequest: info,
    paths,
    head,
    formatRefusal,
    log,
  });
  const failed = Boolean(reLandFailure) || classResult.failed;
  const applicable = candidate.candidate || classResult.applicable;
  if (!applicable) return { failed, deferred: classResult.deferred, verdict: failed ? 'fail' : '' };
  return { failed, deferred: classResult.deferred, verdict: failed ? 'fail' : (classResult.deferred ? '' : 'pass') };
}
