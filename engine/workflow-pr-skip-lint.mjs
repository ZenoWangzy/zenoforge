import { existsSync, readFileSync, readdirSync, realpathSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const UNKNOWN = Symbol('unknown');
const PUSH_TO_MAIN = { 'github.event_name': 'push', 'github.ref': 'refs/heads/main' };
const PULL_REQUEST = { 'github.event_name': 'pull_request', 'github.ref': 'refs/pull/1/merge' };
const MARKER = /^\s*#\s*(pr-skip|pr-check):\s*(.*?)\s*$/;

function tokenize(expression) {
  const tokens = [];
  const pattern = /\s*(\(|\)|&&|\|\||==|!=|!|'[^']*'|\d+|[A-Za-z_][\w.-]*(?:\(\))?)/y;
  let at = 0;
  while (at < expression.length) {
    pattern.lastIndex = at;
    const match = pattern.exec(expression);
    if (!match) {
      if (expression.slice(at).trim() === '') break;
      throw new Error(`unsupported token in if: ${expression.slice(at).trim()}`);
    }
    tokens.push(match[1]);
    at = pattern.lastIndex;
  }
  return tokens;
}

function evaluate(expression, context) {
  const tokens = tokenize(expression);
  let at = 0;
  const peek = () => tokens[at];
  const take = (expected) => {
    const token = tokens[at];
    if (expected !== undefined && token !== expected) throw new Error(`expected ${expected} in if: ${expression}`);
    at += 1;
    return token;
  };
  const truthy = (value) => value === UNKNOWN || Boolean(value);
  const primary = () => {
    const token = take();
    if (token === undefined) throw new Error(`unexpected end of if: ${expression}`);
    if (token === '(') {
      const value = or();
      take(')');
      return value;
    }
    if (token.startsWith("'")) return token.slice(1, -1);
    if (/^\d+$/.test(token)) return Number(token);
    if (token === 'true' || token === 'false') return token === 'true';
    if (token === 'null') return null;
    if (token.endsWith('()')) return UNKNOWN;
    return Object.hasOwn(context, token) ? context[token] : UNKNOWN;
  };
  const unary = () => {
    if (peek() !== '!') return primary();
    take();
    const value = unary();
    return value === UNKNOWN ? UNKNOWN : !truthy(value);
  };
  const comparison = () => {
    const left = unary();
    if (peek() !== '==' && peek() !== '!=') return left;
    const operator = take();
    const right = unary();
    if (left === UNKNOWN || right === UNKNOWN) return UNKNOWN;
    return operator === '==' ? left === right : left !== right;
  };
  const and = () => {
    let value = comparison();
    while (peek() === '&&') {
      take();
      const right = comparison();
      value = truthy(value) && truthy(right);
    }
    return value;
  };
  function or() {
    let value = and();
    while (peek() === '||') {
      take();
      const right = and();
      value = truthy(value) || truthy(right);
    }
    return value;
  }
  const value = or();
  if (at !== tokens.length) throw new Error(`unexpected ${tokens[at]} in if: ${expression}`);
  return truthy(value);
}

export function workflowJobs(source) {
  const lines = source.split(/\r?\n/);
  const start = lines.indexOf('jobs:');
  if (start < 0) return [];
  const jobs = [];
  let job = null;
  for (const line of lines.slice(start + 1)) {
    if (/^[^\s#]/.test(line)) break;
    const header = /^  ([A-Za-z0-9_-]+):\s*$/.exec(line);
    if (header) {
      job = { name: header[1], lines: [] };
      jobs.push(job);
    } else if (job) {
      job.lines.push(line);
    }
  }
  return jobs;
}

function jobRuns(job, context) {
  const line = job.lines.find((text) => /^    if:/.test(text));
  if (!line) return true;
  const raw = line.replace(/^    if:\s*/, '').trim();
  if (raw === '') throw new Error(`job ${job.name} has a multi-line if, which this lint does not read`);
  return evaluate(raw.replace(/^\$\{\{\s*/, '').replace(/\s*\}\}$/, ''), context);
}

export function workflowPrSkipProblems(source, file = 'workflow') {
  if (!/^  push:\s*$/m.test(source)) return [];
  const jobs = workflowJobs(source);
  const byName = new Map(jobs.map((job) => [job.name, job]));
  const problems = [];
  for (const job of jobs) {
    if (!jobRuns(job, PUSH_TO_MAIN) || jobRuns(job, PULL_REQUEST)) continue;
    const markers = job.lines.map((line) => MARKER.exec(line)).filter(Boolean);
    const explained = markers.some(([, kind, value]) => kind === 'pr-skip'
      ? value !== ''
      : byName.has(value) && jobRuns(byName.get(value), PULL_REQUEST));
    if (!explained) {
      problems.push(`${file}: job ${job.name} runs on push to main but is skipped on pull_request; add "# pr-skip: <reason>" or "# pr-check: <job that runs on pull_request>" inside the job`);
    }
  }
  return problems;
}

export function lintWorkflowDirectory(directory) {
  return readdirSync(directory)
    .filter((file) => /\.ya?ml$/.test(file))
    .sort()
    .flatMap((file) => workflowPrSkipProblems(readFileSync(join(directory, file), 'utf8'), file));
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  const problems = lintWorkflowDirectory(process.argv[2] ?? '.github/workflows');
  for (const problem of problems) console.error(problem);
  if (problems.length > 0) process.exit(1);
  console.log('workflow-pr-skip-lint: every main-only job has a PR-side check or reason');
}
