#!/usr/bin/env node
import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const run = promisify(execFile);
const WORKFLOWS = new Set(['engine-tests', 'clean-host-install', 'cli-tests']);
const RUN_SAMPLE = 100;
const PR_SAMPLE = 40;
const MAX_BUFFER = 256 << 20;

export function percentile(values, p) {
  if (values.length === 0) return null;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.max(0, Math.ceil(p * sorted.length) - 1)];
}

const minutes = (ms) => (ms == null ? 'NA' : (ms / 60000).toFixed(1));
const at = (iso) => Date.parse(iso);

export function summarize({ time, runs, jobsByRun, prs }) {
  const done = runs.filter((r) => r.status === 'completed');
  const queue = done.flatMap((r) => {
    const starts = (jobsByRun[r.id] ?? []).map((j) => j.started_at).filter(Boolean).map(at);
    return starts.length ? [Math.min(...starts) - at(r.created_at)] : [];
  });
  const runTime = done.map((r) => at(r.updated_at) - at(r.run_started_at));
  const merge = prs.filter((p) => p.mergedAt).map((p) => at(p.mergedAt) - at(p.createdAt));
  return [
    time, done.length,
    minutes(percentile(queue, 0.5)), minutes(percentile(queue, 0.9)),
    minutes(percentile(runTime, 0.5)), minutes(percentile(runTime, 0.9)),
    minutes(percentile(merge, 0.5)),
  ].join('\t');
}

const gh = async (args) => (await run('gh', args, { maxBuffer: MAX_BUFFER })).stdout;

async function collect(repo) {
  const runsText = await gh(['api', '--paginate', `repos/${repo}/actions/runs?event=pull_request&per_page=100`, '--jq', '.workflow_runs[]']);
  const runs = runsText.split('\n').filter(Boolean).map((l) => JSON.parse(l))
    .filter((r) => WORKFLOWS.has(r.name))
    .sort((a, b) => b.created_at.localeCompare(a.created_at))
    .slice(0, RUN_SAMPLE);
  const jobsByRun = {};
  for (let i = 0; i < runs.length; i += 8) {
    await Promise.all(runs.slice(i, i + 8).map(async (r) => {
      const text = await gh(['api', `repos/${repo}/actions/runs/${r.id}/jobs`, '--jq', '.jobs[]']);
      jobsByRun[r.id] = text.split('\n').filter(Boolean).map((l) => JSON.parse(l));
    }));
  }
  const prs = JSON.parse(await gh(['pr', 'list', '-R', repo, '--state', 'merged', '--limit', String(PR_SAMPLE), '--json', 'number,createdAt,mergedAt']));
  return { runs, jobsByRun, prs };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const repo = process.argv[2] ?? 'ZenoWangzy/zenoforge';
  const data = await collect(repo);
  process.stdout.write(summarize({ time: new Date().toISOString(), ...data }) + '\n');
}
