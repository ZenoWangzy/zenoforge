import { existsSync, readFileSync } from 'node:fs';
import { randomUUID } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { homedir } from 'node:os';
import { dirname, extname, isAbsolute, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { reviewFindingsBlock } from './graders.mjs';
import { loadEvalCaseSet } from './run-eval.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const repo = resolve(here, '../..');
const evalHome = resolve(repo, process.env.AGENT_HOME || process.env.ZF_HOME || join(homedir(), '.zenoforge'), 'eval');
const reviewCases = loadEvalCaseSet('review')?.cases ?? [];

function splitMetrics(rows, cases, split) {
  const byId = new Map(cases.map((item) => [item.id, item]));
  const selected = rows.filter((row) => row.stage === 'review' && byId.get(row.caseId)?.split === split);
  const defects = selected.filter((row) => byId.get(row.caseId).kind === 'defect');
  const clean = selected.filter((row) => byId.get(row.caseId).kind === 'clean');
  const caught = defects.filter((row) => row.outcome === 'caught').length;
  const falseBlocks = clean.filter((row) => row.outcome === 'false-block').length;
  return {
    caught,
    defectRuns: defects.length,
    recall: defects.length ? caught / defects.length : null,
    falseBlocks,
    cleanRuns: clean.length,
    falseBlockRate: clean.length ? falseBlocks / clean.length : null,
    unparseable: selected.filter((row) => row.outcome === 'unparseable').length,
  };
}

export function compareReviewPromptResults(baselineRows, candidateRows, cases) {
  const splits = Object.fromEntries(['train', 'holdout'].map((split) => [split, {
    baseline: splitMetrics(baselineRows, cases, split),
    candidate: splitMetrics(candidateRows, cases, split),
  }]));
  const before = splits.holdout.baseline;
  const after = splits.holdout.candidate;
  let reason = 'candidate improves holdout recall without increasing false-block rate';
  if (before.recall === null || after.recall === null || before.falseBlockRate === null || after.falseBlockRate === null) {
    reason = 'holdout results are incomplete';
  } else if (after.recall <= before.recall) {
    reason = 'holdout recall did not gain';
  } else if (after.falseBlockRate > before.falseBlockRate) {
    reason = 'holdout false-block rate rose';
  }
  return { splits, better: reason === 'candidate improves holdout recall without increasing false-block rate', reason };
}

function blocker(finding) {
  return (finding.severity === 'P0' || finding.severity === 'P1')
    && finding.status !== 'resolved' && finding.introduced_by === 'candidate'
    && String(finding.rerun_command ?? '').trim() && String(finding.rerun_output ?? '').trim();
}

function fileKind(file) {
  if (!file) return 'unknown';
  return extname(String(file)).slice(1) || 'extensionless';
}

function addCluster(groups, outcome, findingClass, kind, caseId) {
  const key = `${outcome}\0${findingClass}\0${kind}`;
  if (!groups.has(key)) groups.set(key, { outcome, findingClass, fileKind: kind, caseIds: new Set() });
  groups.get(key).caseIds.add(caseId);
}

export function clusterTrainFailures(rows, cases) {
  const byId = new Map(cases.map((item) => [item.id, item]));
  const groups = new Map();
  for (const row of rows) {
    const item = byId.get(row.caseId);
    if (row.stage !== 'review' || item?.split !== 'train' || !['missed', 'false-block'].includes(row.outcome)) continue;
    const artifactDir = row.artifacts && isAbsolute(row.artifacts) ? row.artifacts : resolve(repo, row.artifacts ?? '');
    const reportPath = join(artifactDir, '1-review', 'report.md');
    const report = existsSync(reportPath) ? readFileSync(reportPath, 'utf8') : '';
    const parsed = reviewFindingsBlock(report);
    const findings = parsed.error || parsed.legacy ? [] : parsed.findings;
    const blockers = findings.filter(blocker);
    if (row.outcome === 'missed') {
      const defects = item.expected.defects ?? [];
      const missed = defects.filter((defect) => !blockers.some((finding) => finding.file === defect.file && finding.class === defect.class));
      for (const defect of missed.length ? missed : defects) addCluster(groups, row.outcome, defect.class, fileKind(defect.file), row.caseId);
    } else {
      const falseBlocks = blockers.length ? blockers : [{ class: 'unclassified', file: '' }];
      for (const finding of falseBlocks) addCluster(groups, row.outcome, finding.class ?? 'unclassified', fileKind(finding.file), row.caseId);
    }
  }
  return [...groups.values()].map((cluster) => ({ ...cluster, caseIds: [...cluster.caseIds].sort(), count: cluster.caseIds.size }))
    .sort((a, b) => b.count - a.count || a.outcome.localeCompare(b.outcome)
      || a.findingClass.localeCompare(b.findingClass) || a.fileKind.localeCompare(b.fileKind));
}

function readResults(label) {
  const results = JSON.parse(readFileSync(join(evalHome, label, 'results.json'), 'utf8'));
  if (results.label !== label || !Array.isArray(results.results)) throw new Error(`invalid eval results for ${label}`);
  return results.results;
}

function runVersion(promptFile, label) {
  const run = spawnSync(process.execPath, [join(here, 'run-eval.mjs'), '--stage', 'review', '--label', label, '--concurrency', '3'], {
    cwd: repo,
    env: { ...process.env, ZF_REVIEW_PROMPT_FILE: promptFile },
    stdio: 'inherit',
  });
  if (run.error) throw run.error;
  if (run.status !== 0) throw new Error(`review eval ${label} failed (${run.status ?? run.signal})`);
  return readResults(label);
}

function percent(value) {
  return value === null ? 'n/a' : `${(value * 100).toFixed(1)}%`;
}

function printMetrics(comparison) {
  for (const split of ['train', 'holdout']) {
    for (const version of ['baseline', 'candidate']) {
      const metric = comparison.splits[split][version];
      console.log(`${split} ${version}: recall ${metric.caught}/${metric.defectRuns} (${percent(metric.recall)}), false-block ${metric.falseBlocks}/${metric.cleanRuns} (${percent(metric.falseBlockRate)}), unparseable ${metric.unparseable}`);
    }
  }
}

function printClusters(clusters) {
  console.log('candidate train misses and false blocks (largest first):');
  if (!clusters.length) {
    console.log('  none');
    return;
  }
  for (const cluster of clusters) {
    console.log(`  ${cluster.outcome} | ${cluster.findingClass} | ${cluster.fileKind} | ${cluster.count}: ${cluster.caseIds.join(', ')}`);
  }
}

export function main(args = process.argv.slice(2)) {
  if (args.length !== 2) throw new Error('usage: node engine/eval/compare-review-prompts.mjs <base-prompt.md> <candidate-prompt.md>');
  const [baselinePrompt, candidatePrompt] = args.map((file) => resolve(file));
  for (const file of [baselinePrompt, candidatePrompt]) {
    if (!existsSync(file) || !readFileSync(file, 'utf8').trim()) throw new Error(`prompt file is missing or empty: ${file}`);
  }
  if (!reviewCases.length) throw new Error('review eval case set is empty');
  const label = `review-prompt-${randomUUID()}`;
  const baselineRows = runVersion(baselinePrompt, `${label}-base`);
  const candidateRows = runVersion(candidatePrompt, `${label}-candidate`);
  const comparison = compareReviewPromptResults(baselineRows, candidateRows, reviewCases);
  printMetrics(comparison);
  printClusters(clusterTrainFailures(candidateRows, reviewCases));
  console.log(`better: ${comparison.better ? 'yes' : 'no'} (${comparison.reason})`);
  console.log(`results: ${label}-base, ${label}-candidate`);
  if (!comparison.better) process.exitCode = 1;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { main(); } catch (error) { console.error(error.message); process.exitCode = 1; }
}
