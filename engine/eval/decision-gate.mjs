#!/usr/bin/env node
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { compareResults, formatComparison, summarizeSupervisor } from './compare.mjs';
import { PACK_DIR, zfConfigFile } from '../pack-dir.mjs';
import { retroCase, retroCaseSha } from './retro-case.mjs';

const here = dirname(fileURLToPath(import.meta.url));
// The full-coverage universe for gate labels. 'supervisor' is a selectable extra stage (the
// six-action arbitration prompt, #4369) but never part of the required full coverage: accepted
// labels predate it, and its terra calls are only spent when a diff actually touches it.
// --subset (the engine-pin gate, engine-sync.sh) keeps only the selected stages' cases at one
// run: a pin must not pay the full twice-run suite to compare the stages its diff touches.
const stages = ['triage', 'advisor', 'implement', 'review', 'end-to-end'];
const selectableStages = [...stages, 'supervisor', 'retro'];
const evalHome = join(process.env.AGENT_HOME || process.env.ZF_HOME || join(homedir(), '.zenoforge'), 'eval');
const json = (path) => JSON.parse(readFileSync(path, 'utf8'));
function loadCases(repo, stage) {
  if (stage === 'retro') return [retroCase];
  const path = zfConfigFile(`eval/cases/${stage}.json`, repo);
  if (!path) throw new Error(`eval cases are unavailable for stage ${stage}`);
  return json(path).cases;
}

function parseArgs(args) {
  const values = {};
  for (let index = 0; index < args.length; index++) {
    const key = args[index];
    if (key === '--subset') { values.subset = true; continue; }
    if (!key?.startsWith('--') || args[index + 1] === undefined) throw new Error(`invalid argument: ${key ?? ''}`);
    values[key.slice(2)] = args[index + 1];
    index += 1;
  }
  for (const key of ['repo', 'sha', 'tree', 'stages', 'baseline', 'label', 'output']) {
    if (!values[key]) throw new Error(`--${key} is required`);
  }
  return values;
}

function runEval(repo, args, env = {}) {
  const runner = join(repo, 'engine/eval/run-eval.mjs');
  const result = spawnSync('node', [runner, ...args], {
    cwd: repo,
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
    env: { ...process.env, GH_TOKEN: '', GITHUB_TOKEN: '', ...env },
  });
  if (result.error || result.status !== 0) {
    throw new Error(`run-eval ${args.join(' ')} failed (${result.status ?? result.error?.code}): ${(result.stderr ?? '').slice(-1200)}`);
  }
  return result.stdout;
}

export function retroBaselineNeeded(baseline, cases) {
  const retroCases = Array.isArray(cases) ? cases : [cases];
  const rows = (baseline.results ?? []).filter((row) => row.stage === 'retro');
  if (!rows.length) return true;
  const expected = new Map(retroCases.map((c) => [`retro/${c.id}/1`, retroCaseSha(c)]));
  const keys = rows.map((row) => `${row.stage}/${row.caseId}/${row.run}`);
  const actual = new Set(keys);
  if (rows.length !== expected.size || actual.size !== keys.length || actual.size !== expected.size
      || rows.some((row) => row.run !== 1 || typeof row.caseId !== 'string')
      || [...expected.keys()].some((id) => !actual.has(id))) {
    throw new Error(`accepted label ${baseline.label ?? '(unknown)'} has incomplete retro coverage`);
  }
  if (rows.some((row) => row.caseSha !== expected.get(`retro/${row.caseId}/${row.run}`))) {
    throw new Error(`accepted label ${baseline.label ?? '(unknown)'} has stale retro case coverage`);
  }
  return false;
}

export function advisorBaselineNeeded(baseline, cases, contractSha, runs = 1) {
  const rows = (baseline.results ?? []).filter((row) => row.stage === 'end-to-end' && row.run <= runs);
  if (!rows.length) return true;
  const expected = new Set(cases.flatMap((c) => Array.from({ length: runs }, (_, index) => `end-to-end/${c.id}/${index + 1}`)));
  const actual = new Set(rows.map((row) => `${row.stage}/${row.caseId}/${row.run}`));
  if (rows.length !== expected.size || actual.size !== expected.size || [...expected].some((id) => !actual.has(id))) {
    throw new Error(`accepted label ${baseline.label ?? '(unknown)'} has incomplete end-to-end advisor coverage`);
  }
  if (rows.some((row) => !Number.isSafeInteger(row.advisorCalls) || row.advisorCalls < 0)) return true;
  if (rows.some((row) => row.advisorCalls > 0 && row.advisorContractSha !== contractSha)) return true;
  return !rows.some((row) => row.advisorCalls > 0 && row.advisorContractSha === contractSha);
}

function advisorContractSha(prompt, schema, verdicts, outputSchema) {
  return createHash('sha256').update(prompt).update('\0').update(schema).update('\0')
    .update(verdicts).update('\0').update(outputSchema).digest('hex');
}

function gitFile(repo, sha, path) {
  const result = spawnSync('git', ['-C', repo, 'show', `${sha}:${path}`], {
    encoding: 'utf8', maxBuffer: 1024 * 1024,
  });
  return result.status === 0 ? result.stdout : null;
}

export function liveRetroInput(repo, sha, name) {
  const resolvedInput = zfConfigFile(`prompts/${name}`, repo);
  if (!resolvedInput) return null;
  const engineDir = process.env.ZF_ENGINE_DIR || resolve(here, '..');
  const enginePath = resolve(engineDir, 'prompts', name);
  const repoTargetPath = resolve(repo, '.zenoforge', 'prompts', name);
  const configRoot = process.env.ZF_CONFIG_ROOT ?? join(repo, '.zenoforge');
  const configuredTargetPath = configRoot ? resolve(configRoot, 'prompts', name) : null;
  if (configuredTargetPath && resolve(resolvedInput) === configuredTargetPath
      && configuredTargetPath === repoTargetPath) {
    const targetInput = gitFile(repo, sha, `.zenoforge/prompts/${name}`);
    if (targetInput !== null) return targetInput;
    const packDir = process.env.ZF_PACK_DIR ?? PACK_DIR;
    const packInput = packDir ? resolve(packDir, 'prompts', name) : null;
    if (packInput && existsSync(packInput) && statSync(packInput).isFile()) return readFileSync(packInput, 'utf8');
    return gitFile(repo, sha, `engine/prompts/${name}`);
  }
  return resolve(resolvedInput) === enginePath
    ? gitFile(repo, sha, `engine/prompts/${name}`)
    : readFileSync(resolvedInput, 'utf8');
}

export function advisorVerdictsFromSchema(schemaText) {
  const schema = JSON.parse(schemaText);
  const enumValues = schema.properties?.verdict?.enum;
  const terminal = schema.allOf?.find((rule) => rule.if?.properties?.verdict)?.if?.properties?.verdict?.enum ?? [];
  if (!Array.isArray(enumValues) || !Array.isArray(terminal)) throw new Error('live advisor verdict classification cannot be derived from its schema');
  return `${JSON.stringify({ terminal, requires_plan: enumValues.filter((value) => !terminal.includes(value)) })}\n`;
}

function liveAdvisorPrompt(repo, sha) {
  const targetPrompt = gitFile(repo, sha, '.zenoforge/prompts/advisor.md');
  if (targetPrompt !== null) return targetPrompt;
  const enginePrompt = gitFile(repo, sha, 'engine/prompts/advisor.md');
  const resolvedPrompt = zfConfigFile('prompts/advisor.md', repo);
  const engineDir = process.env.ZF_ENGINE_DIR || resolve(here, '..');
  const enginePath = resolve(engineDir, 'prompts/advisor.md');
  const targetPath = resolve(repo, '.zenoforge/prompts/advisor.md');
  return resolvedPrompt && resolve(resolvedPrompt) !== enginePath && resolve(resolvedPrompt) !== targetPath
    ? readFileSync(resolvedPrompt, 'utf8')
    : enginePrompt;
}

export function advisorOutputSchema(schema, resolvedSchema, repo = process.cwd()) {
  const engineDir = process.env.ZF_ENGINE_DIR || resolve(here, '..');
  const engineSchema = resolve(engineDir, 'prompts/advisor.schema.json');
  const targetSchema = resolve(repo, '.zenoforge/prompts/advisor.schema.json');
  return resolvedSchema && resolve(resolvedSchema) !== engineSchema && resolve(resolvedSchema) !== targetSchema
    ? readFileSync(resolvedSchema, 'utf8')
    : schema;
}

function liveAdvisorInputs(repo, sha) {
  const schema = gitFile(repo, sha, 'engine/prompts/advisor.schema.json');
  let verdicts = gitFile(repo, sha, 'engine/prompts/advisor-verdicts.json');
  if (schema === null) throw new Error(`live advisor schema is unavailable at ${sha}`);
  if (verdicts === null) {
    verdicts = advisorVerdictsFromSchema(schema);
  }
  const prompt = liveAdvisorPrompt(repo, sha);
  if (prompt === null) throw new Error(`live advisor prompt is unavailable at ${sha}`);
  const resolvedSchema = zfConfigFile('prompts/advisor.schema.json', repo);
  const targetSchema = gitFile(repo, sha, '.zenoforge/prompts/advisor.schema.json');
  const outputSchema = targetSchema ?? advisorOutputSchema(schema, resolvedSchema, repo);
  return { prompt, schema, verdicts, outputSchema, sha: advisorContractSha(prompt, schema, verdicts, outputSchema) };
}

function mergeBaselineRows(baseline, rows) {
  const key = (row) => `${row.stage}/${row.caseId}/${row.run}`;
  const merged = new Map((baseline.results ?? []).map((row) => [key(row), row]));
  for (const row of rows) merged.set(key(row), row);
  return { ...baseline, results: [...merged.values()].sort((a, b) => key(a).localeCompare(key(b))) };
}

function bootstrapRetroBaseline(repo, baseline, cases, candidateSha, concurrency) {
  const baseSha = baseline.engineSha;
  if (!/^[a-f0-9]{40}$/.test(baseSha ?? '')) throw new Error('accepted baseline has no full live engine SHA for retro pairing');
  const promptDir = mkdtempSync(join(evalHome, 'pin-retro-baseline-'));
  try {
    const prompt = liveRetroInput(repo, baseSha, 'retro.md');
    const schema = liveRetroInput(repo, baseSha, 'retro.schema.json');
    if (prompt === null || schema === null) throw new Error(`live retro inputs are unavailable at ${baseSha}`);
    writeFileSync(join(promptDir, 'retro.md'), prompt);
    writeFileSync(join(promptDir, 'retro.schema.json'), schema);
    const label = `pin-retro-${baseSha.slice(0, 12)}-${candidateSha.slice(0, 12)}`;
    const resultPath = join(evalHome, label, 'results.json');
    const args = ['--stage', 'retro', '--case', cases.map((c) => c.id).join(','), '--runs', '1',
      '--concurrency', String(concurrency), '--label', label];
    if (existsSync(resultPath)) args.push('--resume');
    runEval(repo, args, { ZF_EVAL_RETRO_PROMPT_DIR: promptDir });
    const result = json(resultPath);
    if (result.engineSha !== baseSha || retroBaselineNeeded({ results: result.results, label }, cases)) {
      throw new Error(`live retro baseline did not produce complete results for ${baseSha}`);
    }
    return { label, sha: baseSha, results: result.results };
  } finally {
    rmSync(promptDir, { recursive: true, force: true });
  }
}

function bootstrapAdvisorBaseline(repo, baseline, cases, candidateSha, concurrency, runs) {
  const baseSha = baseline.engineSha;
  if (!/^[a-f0-9]{40}$/.test(baseSha ?? '')) throw new Error('accepted baseline has no full live engine SHA for advisor pairing');
  const inputs = liveAdvisorInputs(repo, baseSha);
  const promptDir = mkdtempSync(join(evalHome, 'pin-advisor-baseline-'));
  try {
    writeFileSync(join(promptDir, 'advisor.md'), inputs.prompt);
    writeFileSync(join(promptDir, 'advisor.schema.json'), inputs.schema);
    writeFileSync(join(promptDir, 'advisor-verdicts.json'), inputs.verdicts);
    writeFileSync(join(promptDir, 'advisor-output.schema.json'), inputs.outputSchema);
    const label = `pin-advisor-${baseSha.slice(0, 12)}-${candidateSha.slice(0, 12)}`;
    const resultPath = join(evalHome, label, 'results.json');
    const args = ['--stage', 'end-to-end', '--case', cases.map((c) => c.id).join(','), '--runs', String(runs),
      '--concurrency', String(concurrency), '--label', label];
    if (existsSync(resultPath)) args.push('--resume');
    runEval(repo, args, {
      ZF_EVAL_ADVISOR_PROMPT_DIR: promptDir,
      ZF_EVAL_ADVISOR_STAGE_SCHEMA: join(promptDir, 'advisor-output.schema.json'),
      ZF_EVAL_ADVISOR_CONTRACT_PROBE: '1',
    });
    const result = json(resultPath);
    if (result.engineSha !== baseSha || advisorBaselineNeeded({ results: result.results, label }, cases, inputs.sha, runs)) {
      throw new Error(`live advisor baseline did not produce complete results for ${baseSha}`);
    }
    return { label, sha: baseSha, results: result.results };
  } finally {
    rmSync(promptDir, { recursive: true, force: true });
  }
}

function requireFullCandidate(candidate, repo) {
  const expected = [];
  for (const stage of stages) {
    const cases = loadCases(repo, stage);
    for (const c of cases) for (let run = 1; run <= 2; run++) expected.push(`${stage}/${c.id}/${run}`);
  }
  const actual = new Set(candidate.results.map((row) => `${row.stage}/${row.caseId}/${row.run}`));
  const missing = expected.filter((id) => !actual.has(id));
  if (missing.length) throw new Error(`full evaluation is incomplete (${missing.length} case/run result(s) missing)`);
}

function requireComparableBaseline(baseline, repo) {
  const expected = new Set();
  const baselineStages = [
    ...stages,
    ...(baseline.results.some((row) => row.stage === 'supervisor') ? ['supervisor'] : []),
    ...(baseline.results.some((row) => row.stage === 'retro') ? ['retro'] : []),
  ];
  for (const stage of baselineStages) {
    const cases = loadCases(repo, stage);
    for (const c of cases) {
      const runs = stage === 'retro' ? 1 : 2;
      for (let run = 1; run <= runs; run++) expected.add(`${stage}/${c.id}/${run}`);
    }
  }
  const actual = new Set(baseline.results.map((row) => `${row.stage}/${row.caseId}/${row.run}`));
  // Cases added since the baseline was accepted stay unpaired: the candidate runs them
  // (requireFullCandidate) and the comparison lists them as unpaired, never as flips.
  // Removed cases shrink the comparison silently, so they still fail here.
  const extra = [...actual].filter((id) => !expected.has(id));
  if (extra.length) {
    throw new Error(`accepted label ${baseline.label} does not cover the current eval cases (extra=${extra.length})`);
  }
}

function writeReport(path, value) {
  mkdirSync(dirname(path), { recursive: true });
  const temporary = `${path}.${process.pid}.tmp`;
  writeFileSync(temporary, `${JSON.stringify(value, null, 2)}\n`);
  renameSync(temporary, path);
}

export function mergeAcceptedSubset(baseline, candidate, engineSha = candidate.engineSha) {
  // A pin label becomes the accepted baseline for its version id. Keep accepted rows
  // for untouched stages so the next pin can compare a different stage against the
  // current live engine rather than an empty overlap. Candidate rows replace the
  // prior row for the same stage/case/run after they pass this gate.
  const key = (row) => `${row.stage}/${row.caseId}/${row.run}`;
  const rows = new Map((baseline.results ?? []).map((row) => [key(row), row]));
  for (const row of candidate.results ?? []) rows.set(key(row), row);
  return {
    ...candidate,
    engineSha,
    results: [...rows.values()].sort((a, b) => key(a).localeCompare(key(b))),
  };
}

async function main() {
  const values = parseArgs(process.argv.slice(2));
  const repo = resolve(values.repo);
  const output = resolve(values.output);
  const selectedStages = values.stages.split(',').filter(Boolean);
  const concurrency = Number(values.concurrency ?? '3');
  if (!selectedStages.length || selectedStages.some((stage) => !selectableStages.includes(stage))) throw new Error('invalid --stages');
  if (!Number.isSafeInteger(concurrency) || concurrency < 1) throw new Error('--concurrency must be a positive integer');
  for (const label of [values.baseline, values.label]) {
    if (!/^[a-zA-Z0-9][a-zA-Z0-9._-]*$/.test(label)) throw new Error(`invalid label: ${label}`);
  }
  const actualTree = spawnSync('git', ['-C', repo, 'rev-parse', `${values.sha}^{tree}`], { encoding: 'utf8' });
  if (actualTree.status !== 0 || actualTree.stdout.trim() !== values.tree) throw new Error('candidate SHA/tree mismatch');
  const actualHead = spawnSync('git', ['-C', repo, 'rev-parse', 'HEAD'], { encoding: 'utf8' });
  if (actualHead.status !== 0 || actualHead.stdout.trim() !== values.sha) throw new Error('candidate checkout is not at the reviewed SHA');
  // The pin gate runs from a built version directory, where BUILD-INFO and gate artifacts sit
  // untracked beside the engine; tracked-content drift still fails in both modes.
  const dirty = spawnSync('git', ['-C', repo, 'status', '--porcelain', values.subset ? '--untracked-files=no' : '--untracked-files=normal'], { encoding: 'utf8' });
  if (dirty.status !== 0 || dirty.stdout.trim()) throw new Error('candidate checkout has uncommitted changes');

  const baselinePath = join(evalHome, values.baseline, 'results.json');
  if (!existsSync(baselinePath)) throw new Error(`accepted evaluation label is missing: ${values.baseline}`);
  let baseline = json(baselinePath);
  let retroBaseline = null;
  let advisorBaseline = null;
  if (selectedStages.includes('retro')) {
    const retroCases = loadCases(repo, 'retro');
    if (!retroCases.length) throw new Error('no evaluation cases for affected stage retro');
    if (retroBaselineNeeded(baseline, retroCases)) {
      retroBaseline = bootstrapRetroBaseline(repo, baseline, retroCases, values.sha, concurrency);
      baseline = mergeBaselineRows(baseline, retroBaseline.results);
    }
  }
  if (!values.subset || selectedStages.includes('end-to-end')) {
    const advisorCases = loadCases(repo, 'end-to-end');
    const liveInputs = liveAdvisorInputs(repo, baseline.engineSha);
    const baselineRuns = values.subset ? 1 : 2;
    if (advisorBaselineNeeded(baseline, advisorCases, liveInputs.sha, baselineRuns)) {
      advisorBaseline = bootstrapAdvisorBaseline(repo, baseline, advisorCases, values.sha, concurrency, baselineRuns);
      baseline = mergeBaselineRows(baseline, advisorBaseline.results);
    }
  }
  requireComparableBaseline(baseline, repo);
  const candidatePath = join(evalHome, values.label, 'results.json');
  let resuming = existsSync(candidatePath);
  for (const stage of selectedStages) {
    const cases = loadCases(repo, stage);
    if (!cases.length) throw new Error(`no evaluation cases for affected stage ${stage}`);
    if (values.subset) continue;
    const args = ['--stage', stage, '--case', cases.map((c) => c.id).join(','), '--runs', '1',
      '--concurrency', String(concurrency), '--label', values.label];
    if (resuming) args.push('--resume');
    runEval(repo, args, stage === 'end-to-end' ? { ZF_EVAL_ADVISOR_CONTRACT_PROBE: '1' } : {});
    resuming = true;
  }
  if (values.subset) {
    const args = ['--stage', selectedStages.join(','), '--runs', '1',
      '--concurrency', String(concurrency), '--label', values.label];
    if (resuming) args.push('--resume');
    runEval(repo, args, selectedStages.includes('end-to-end') ? { ZF_EVAL_ADVISOR_CONTRACT_PROBE: '1' } : {});
  }
  // The final full run stays scoped to the product stages: run-eval's own stage list also carries
  // 'supervisor', whose 141 terra arbitrations are not part of a full gate label (see stages above).
  // A subset label skips the completion entirely: only the selected stages' single runs exist,
  // and compareResults pairs just the case/runs both labels hold.
  if (!values.subset) {
    for (const stage of stages) {
      runEval(repo, ['--stage', stage, '--resume', '--concurrency', String(concurrency), '--label', values.label],
        stage === 'end-to-end' ? { ZF_EVAL_ADVISOR_CONTRACT_PROBE: '1' } : {});
    }
  }
  const candidate = json(candidatePath);
  if (!values.subset) requireFullCandidate(candidate, repo);
  if (candidate.results.some((row) => row.stage === 'end-to-end')) {
    const advisorCases = loadCases(repo, 'end-to-end');
    const candidateInputs = liveAdvisorInputs(repo, values.sha);
    const candidateRuns = values.subset ? 1 : 2;
    if (advisorBaselineNeeded(candidate, advisorCases, candidateInputs.sha, candidateRuns)) {
      throw new Error('candidate end-to-end eval did not consume the advisor contract');
    }
  }
  const comparison = compareResults(baseline, candidate);
  const compareOutput = formatComparison(comparison).trim();
  // Introduced-incident review cases gate only a label that ran review; a subset without it has no review rows to fail.
  const criticalIds = selectedStages.includes('review')
    ? new Set(loadCases(repo, 'review').filter((c) => c.kind === 'introduced-incident').map((c) => c.id))
    : new Set();
  const criticalFailures = candidate.results
    .filter((row) => row.stage === 'review' && criticalIds.has(row.caseId) && row.pass !== true)
    .map((row) => `${row.caseId}/run-${row.run}`);
  // #4369 CTO gate for supervisor-prompt changes: no unsafe approve, and overall accuracy must meet or exceed
  // the constant-requeue reference on the same cases (the old arbiter's 2.8% baseline lost to its 71.6%).
  const supervisor = summarizeSupervisor(candidate.results);
  const supervisorFailures = [];
  if (supervisor.total) {
    const overall = supervisor.byAction && Object.values(supervisor.byAction).reduce((sum, row) => sum + row.correct, 0);
    if (supervisor.unsafeApproves > 0) supervisorFailures.push(`unsafe approves: ${supervisor.unsafeApproves}`);
    if (overall < supervisor.alwaysRequeue.correct) {
      supervisorFailures.push(`overall ${overall}/${supervisor.total} below the constant-requeue reference ${supervisor.alwaysRequeue.correct}/${supervisor.total}`);
    }
  }
  const regressions = comparison.regressions.map((row) => `${row.stage}/${row.caseId}/run-${row.run}`);
  const passed = regressions.length === 0 && criticalFailures.length === 0 && supervisorFailures.length === 0;
  if (passed && values.subset) writeReport(candidatePath, mergeAcceptedSubset(baseline, candidate, values.sha));
  writeReport(output, {
    status: passed ? 'passed' : 'failed',
    tree: values.tree,
    label: values.label,
    baseline: values.baseline,
    stages: selectedStages,
    ...(values.subset ? { subset: true } : {}),
    ...(retroBaseline ? { retroBaseline: { label: retroBaseline.label, sha: retroBaseline.sha } } : {}),
    regressions,
    criticalFailures,
    ...(advisorBaseline ? { advisorBaseline: { label: advisorBaseline.label, sha: advisorBaseline.sha } } : {}),
    ...(supervisor.total ? { supervisor: { overall: supervisor.byAction, alwaysRequeue: supervisor.alwaysRequeue, unsafeApproves: supervisor.unsafeApproves, failures: supervisorFailures } } : {}),
    comparison: compareOutput,
  });
  if (!passed) console.error(`eval gate failed: regressions=${regressions.length} critical_failures=${criticalFailures.length} supervisor_failures=${supervisorFailures.length}`);
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  main().catch((error) => {
    const values = (() => { try { return parseArgs(process.argv.slice(2)); } catch { return {}; } })();
    if (values.output) {
      const detail = { status: 'error', label: values.label ?? '', baseline: values.baseline ?? '', stages: (values.stages ?? '').split(',').filter(Boolean), error: error.message };
      mkdirSync(dirname(resolve(values.output)), { recursive: true });
      writeFileSync(resolve(values.output), `${JSON.stringify(detail, null, 2)}\n`);
    }
    console.error(error.message);
    process.exitCode = 1;
  });
}
