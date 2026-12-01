import { execFileSync, spawnSync } from 'node:child_process';
import path from 'node:path';
import { escapeTestCommand } from './mac-autopilot/scheduler.d/escape-suite-runner.mjs';

export const reLandLint = {
  classTag: 'relanded-change-has-catching-test',
  mode: 'enforce',
  alternative: 'A re-land must change one registered escape test and run the original revert through measure-revert-catchability.sh; the replay must print caught and name that test.',
};

const reLandPattern = /\bre[\s-]?(?:land(?:ed|ing|s)?|appl(?:y|ied|ies|ying))\b/i;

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

function escapeTestFromBody(body) {
  const matches = [...String(body ?? '').matchAll(/^[ \t]*(?:[-*][ \t]+)?escape-test:[ \t]*(\S+)[ \t]*$/gm)];
  return matches.length === 1 ? matches[0][1] : '';
}

function shellQuote(value) {
  return "'" + String(value).replace(/'/g, "'\\''") + "'";
}

export function reLandCheckFailure({
  title = '',
  body = '',
  paths = [],
  head = '',
  revertCommit = '',
  escapeTestRegistered = false,
  replayResult = null,
} = {}) {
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
  return JSON.parse(execFileSync('gh', ['pr', 'view', String(pr), '--json', 'title,body'], {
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

function runReLandReplay(repo, revertCommit, head, escapeTest) {
  return spawnSync('bash', [
    path.join(repo, 'tools/measure-revert-catchability.sh'),
    revertCommit,
    '--head', head,
    '--test', escapeTest,
  ], {
    cwd: repo,
    encoding: 'utf8',
    timeout: 900_000,
    maxBuffer: 8 * 1024 * 1024,
  });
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
  if (!candidate.candidate) return { failed: false, deferred: false, verdict: '' };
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
    ? runReLandReplay(repo, revertCommit, resolvedHead, escapeTest)
    : null;
  const failure = reLandCheckFailure({
    ...info,
    paths,
    head: resolvedHead,
    revertCommit,
    escapeTestRegistered,
    replayResult,
  });
  log(failure
    ? `lesson-lint: lesson=none incident_class=${reLandLint.classTag} verdict=fail ${formatRefusal(reLandLint.alternative, failure)}`
    : `lesson-lint: lesson=none incident_class=${reLandLint.classTag} verdict=pass`);
  return { failed: Boolean(failure), deferred: false, verdict: failure ? 'fail' : 'pass' };
}
