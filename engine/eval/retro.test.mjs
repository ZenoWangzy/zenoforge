import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import test from 'node:test';
import { advisorVerdictContractSha, execute, gradeAdvisorPlan, loadAdvisorVerdictContract, renderPrompt } from './run-eval.mjs';
import { gradeRetro } from './graders.mjs';
import { advisorBaselineNeeded, advisorOutputSchema, advisorVerdictsFromSchema, liveRetroInput, mergeAcceptedSubset, retroBaselineNeeded } from './decision-gate.mjs';
import { retroCase, retroCaseSha } from './retro-case.mjs';

const c = retroCase;
const expected = c.expected;
const structuredOutput = {
  candidates: [{
    category: expected.category,
    severity: expected.severity,
    session_key: expected.sessionKey,
    event_line: expected.eventLine,
    evidence: expected.evidenceContains,
    proposal: 'Add a deterministic command failure check.',
    check: { fields: expected.checkFields.map((field) => ({ ...field })) },
    derived_from: [],
  }],
};

test('retro grader accepts the structured and live matcher representations', () => {
  assert.equal(gradeRetro(structuredOutput, c).pass, true);
  const legacy = structuredOutput.candidates[0];
  const oldShape = {
    candidates: [{ ...legacy, check: Object.fromEntries(expected.checkFields.map(({ path, value_json }) => [path[0], JSON.parse(value_json)])) }],
  };
  assert.equal(gradeRetro(oldShape, c).pass, true);
  const specific = structuredOutput.candidates[0];
  assert.equal(gradeRetro({ candidates: [{ ...specific, check: { fields: [
    ...specific.check.fields,
    { path: ['stderr'], value_json: '"SyntaxError: unexpected token"' },
  ] } }] }, c).pass, true);
  assert.equal(gradeRetro({ candidates: [{ ...legacy, event_line: 2 }] }, c).pass, false);
  assert.equal(gradeRetro({ candidates: [{ ...legacy, check: { fields: [{ path: ['type'], value_json: '"command.failed"' }] } }] }, c).pass, false);
});

test('retro execution supplies the prompt with isolated frozen session files', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'eval-retro-test-'));
  try {
    const stageCall = join(scratch, 'stage-call.sh');
    const envelope = { is_error: false, structured_output: structuredOutput };
    writeFileSync(stageCall, `#!/usr/bin/env bash\nprintf '%s\\n' '${JSON.stringify(envelope)}'\n`, { mode: 0o755 });
    const attempt = join(scratch, 'attempt');
    const outcome = execute(c, 'retro', attempt, resolve('engine/model-policy.default.json'), { stageCall });
    assert.equal(outcome.pass, true, outcome.failures?.join('; '));
    const prompt = readFileSync(join(attempt, '1-retro/prompt.md'), 'utf8');
    assert.match(prompt, /# Retro \(unattended\)/);
    assert.match(prompt, /retro-failed-01: .*events\.jsonl and .*last\.md/);
    assert.match(prompt, /retro-success-10: .*events\.jsonl and .*last\.md/);
    const sessionsRoot = join(attempt, 'retro-sessions/luna');
    const failedEvents = JSON.parse(readFileSync(join(sessionsRoot, `${expected.sessionKey}/events.jsonl`), 'utf8'));
    assert.equal(failedEvents.command, 'node --check engine/eval/run-eval.mjs');
    assert.equal(readFileSync(join(sessionsRoot, 'retro-success-10/rc'), 'utf8').trim(), '0');
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
});

test('retro prompt accepts a paired baseline prompt directory', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'eval-retro-prompt-test-'));
  try {
    const baselinePrompt = join(scratch, 'retro.md');
    writeFileSync(baselinePrompt, 'baseline retro prompt');
    const rendered = renderPrompt('retro', c, { retroRoot: scratch, retroPromptFile: baselinePrompt });
    assert.match(rendered, /baseline retro prompt/);
    assert.match(rendered, /Known lesson lineage IDs: none/);
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
});

test('retro baseline follows target config, pack, and accepted engine input resolution', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'eval-retro-input-test-'));
  const previous = {
    ZF_CONFIG_ROOT: process.env.ZF_CONFIG_ROOT,
    ZF_ENGINE_DIR: process.env.ZF_ENGINE_DIR,
    ZF_PACK_DIR: process.env.ZF_PACK_DIR,
  };
  const repo = join(scratch, 'repo');
  const targetPrompts = join(repo, '.zenoforge/prompts');
  const enginePrompts = join(repo, 'engine/prompts');
  const packPrompts = join(scratch, 'pack/prompts');
  const configRoot = join(scratch, 'external-config/prompts');
  const emptyConfigRoot = join(scratch, 'empty-config');
  let sha;
  try {
    mkdirSync(targetPrompts, { recursive: true });
    mkdirSync(enginePrompts, { recursive: true });
    mkdirSync(packPrompts, { recursive: true });
    mkdirSync(configRoot, { recursive: true });
    mkdirSync(emptyConfigRoot, { recursive: true });
    execFileSync('git', ['init', '-q', repo]);
    execFileSync('git', ['-C', repo, 'config', 'user.email', 'eval@example.invalid']);
    execFileSync('git', ['-C', repo, 'config', 'user.name', 'Eval Test']);
    for (const name of ['retro.md', 'retro.schema.json']) {
      writeFileSync(join(targetPrompts, name), `accepted target ${name}`);
      writeFileSync(join(enginePrompts, name), `accepted engine ${name}`);
      writeFileSync(join(packPrompts, name), `deployed pack ${name}`);
      writeFileSync(join(configRoot, name), `external config ${name}`);
    }
    execFileSync('git', ['-C', repo, 'add', '.']);
    execFileSync('git', ['-C', repo, 'commit', '-qm', 'accepted retro inputs']);
    sha = execFileSync('git', ['-C', repo, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
    for (const name of ['retro.md', 'retro.schema.json']) writeFileSync(join(targetPrompts, name), `candidate target ${name}`);
    delete process.env.ZF_CONFIG_ROOT;
    process.env.ZF_ENGINE_DIR = join(repo, 'engine');
    process.env.ZF_PACK_DIR = join(scratch, 'pack');
    for (const name of ['retro.md', 'retro.schema.json']) assert.equal(liveRetroInput(repo, sha, name), `accepted target ${name}`);
    process.env.ZF_CONFIG_ROOT = join(scratch, 'external-config');
    for (const name of ['retro.md', 'retro.schema.json']) assert.equal(liveRetroInput(repo, sha, name), `external config ${name}`);
    process.env.ZF_CONFIG_ROOT = emptyConfigRoot;
    for (const name of ['retro.md', 'retro.schema.json']) assert.equal(liveRetroInput(repo, sha, name), `deployed pack ${name}`);
    process.env.ZF_PACK_DIR = join(scratch, 'empty-pack');
    for (const name of ['retro.md', 'retro.schema.json']) assert.equal(liveRetroInput(repo, sha, name), `accepted engine ${name}`);
  } finally {
    for (const [key, value] of Object.entries(previous)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
    rmSync(scratch, { recursive: true, force: true });
  }
});

test('end-to-end advisor grading consumes the resolved verdict policy', () => {
  const contract = loadAdvisorVerdictContract();
  assert.deepEqual(gradeAdvisorPlan({ verdict: 'tracker' }, contract), []);
  assert.deepEqual(gradeAdvisorPlan({ verdict: 'advised' }, contract), ['advisor verdict plan contract: reask']);
  const changed = {
    schema: contract.schema,
    verdicts: { terminal: ['tracker', 'duplicate', 'advised'], requires_plan: ['misclassified', 'recut', 'maintainer'] },
  };
  assert.deepEqual(gradeAdvisorPlan({ verdict: 'advised' }, changed), []);
  assert.deepEqual(gradeAdvisorPlan({ verdict: 'misclassified' }, changed), ['advisor verdict plan contract: reask']);
  assert.match(advisorVerdictContractSha(), /^[a-f0-9]{64}$/);
});

test('advisor contract loader reads the accepted files supplied by the paired gate', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'eval-advisor-contract-test-'));
  const previous = process.env.ZF_EVAL_ADVISOR_PROMPT_DIR;
  try {
    const contract = loadAdvisorVerdictContract();
    const currentSha = advisorVerdictContractSha();
    const changed = {
      terminal: ['tracker', 'duplicate', 'advised'],
      requires_plan: ['misclassified', 'recut', 'maintainer'],
    };
    writeFileSync(join(scratch, 'advisor.md'), 'accepted advisor prompt');
    writeFileSync(join(scratch, 'advisor.schema.json'), JSON.stringify(contract.schema));
    writeFileSync(join(scratch, 'advisor-verdicts.json'), JSON.stringify(changed));
    process.env.ZF_EVAL_ADVISOR_PROMPT_DIR = scratch;
    const accepted = loadAdvisorVerdictContract();
    assert.deepEqual(accepted.verdicts, changed);
    assert.deepEqual(gradeAdvisorPlan({ verdict: 'advised' }, accepted), []);
    assert.notEqual(advisorVerdictContractSha(), currentSha);
  } finally {
    if (previous === undefined) delete process.env.ZF_EVAL_ADVISOR_PROMPT_DIR;
    else process.env.ZF_EVAL_ADVISOR_PROMPT_DIR = previous;
    rmSync(scratch, { recursive: true, force: true });
  }
});

test('advisor contract fingerprint includes the resolved output schema', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'eval-advisor-output-schema-test-'));
  const previous = process.env.ZF_EVAL_ADVISOR_STAGE_SCHEMA;
  const schemaPath = join(scratch, 'advisor.schema.json');
  try {
    writeFileSync(schemaPath, '{"type":"object"}\n');
    process.env.ZF_EVAL_ADVISOR_STAGE_SCHEMA = schemaPath;
    const first = advisorVerdictContractSha();
    writeFileSync(schemaPath, '{"type":"object","additionalProperties":false}\n');
    assert.notEqual(advisorVerdictContractSha(), first);
  } finally {
    if (previous === undefined) delete process.env.ZF_EVAL_ADVISOR_STAGE_SCHEMA;
    else process.env.ZF_EVAL_ADVISOR_STAGE_SCHEMA = previous;
    rmSync(scratch, { recursive: true, force: true });
  }
});

test('an absent or stale retro baseline is rebuilt; partial retro baselines fail closed', () => {
  assert.equal(retroBaselineNeeded({ results: [] }, c), true);
  const complete = { results: [{ stage: 'retro', caseId: c.id, run: 1, caseSha: retroCaseSha(c) }] };
  assert.equal(retroBaselineNeeded(complete, c), false);
  assert.throws(() => retroBaselineNeeded({ results: [...complete.results, ...complete.results] }, c), /incomplete retro coverage/);
  assert.throws(() => retroBaselineNeeded({ results: [{ stage: 'retro', caseId: c.id, run: 1, caseSha: '0'.repeat(64) }] }, c), /stale retro case coverage/);
  assert.throws(() => retroBaselineNeeded(complete, { ...c, id: 'updated-case' }), /incomplete retro coverage/);
});

test('advisor baseline coverage is rebuilt when a live contract has no evaluator fingerprint', () => {
  const contractSha = advisorVerdictContractSha();
  const baseline = { label: 'accepted', results: [1, 2].map((run) => ({ stage: 'end-to-end', caseId: 'case-1', run })) };
  assert.equal(advisorBaselineNeeded(baseline, [{ id: 'case-1' }], contractSha, 1), true);
  assert.equal(advisorBaselineNeeded({ ...baseline, results: [baseline.results[0]] }, [{ id: 'case-1' }], contractSha, 1), true);
  const invoked = baseline.results.map((row, index) => index === 0
    ? { ...row, advisorCalls: 1, advisorContractSha: contractSha }
    : { ...row, advisorCalls: 0 });
  assert.equal(advisorBaselineNeeded({ ...baseline, results: invoked }, [{ id: 'case-1' }], contractSha, 2), false);
  assert.equal(advisorBaselineNeeded({ ...baseline, results: baseline.results.map((row) => ({ ...row, advisorCalls: 0 })) }, [{ id: 'case-1' }], contractSha, 2), true);
});

test('legacy live advisor schemas supply the missing verdict classification', () => {
  const schema = {
    properties: { verdict: { enum: ['tracker', 'duplicate', 'advised', 'misclassified'] } },
    allOf: [{ if: { properties: { verdict: { enum: ['tracker', 'duplicate'] } } }, then: {} }],
  };
  assert.deepEqual(JSON.parse(advisorVerdictsFromSchema(JSON.stringify(schema))), {
    terminal: ['tracker', 'duplicate'],
    requires_plan: ['advised', 'misclassified'],
  });
});

test('advisor baseline uses the accepted engine schema when runtime resolution falls back to the candidate engine', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'eval-advisor-output-resolution-test-'));
  const previous = process.env.ZF_ENGINE_DIR;
  const engineDir = join(scratch, 'engine');
  const engineSchema = join(engineDir, 'prompts', 'advisor.schema.json');
  const targetSchema = join(scratch, '.zenoforge', 'prompts', 'advisor.schema.json');
  const acceptedSchema = '{"accepted":true}\n';
  try {
    mkdirSync(join(engineDir, 'prompts'), { recursive: true });
    mkdirSync(join(scratch, '.zenoforge', 'prompts'), { recursive: true });
    writeFileSync(engineSchema, '{"candidate":true}\n');
    process.env.ZF_ENGINE_DIR = engineDir;
    assert.equal(advisorOutputSchema(acceptedSchema, engineSchema, scratch), acceptedSchema);
    writeFileSync(targetSchema, '{"target":true}\n');
    assert.equal(advisorOutputSchema(acceptedSchema, targetSchema, scratch), acceptedSchema);
    const externalSchema = join(scratch, 'pack.schema.json');
    writeFileSync(externalSchema, '{"pack":true}\n');
    assert.equal(advisorOutputSchema(acceptedSchema, externalSchema, scratch), '{"pack":true}\n');
  } finally {
    if (previous === undefined) delete process.env.ZF_ENGINE_DIR;
    else process.env.ZF_ENGINE_DIR = previous;
    rmSync(scratch, { recursive: true, force: true });
  }
});

test('an accepted subset records the engine SHA that its pin will make live', () => {
  const accepted = mergeAcceptedSubset(
    { engineSha: 'a'.repeat(40), results: [{ stage: 'triage', caseId: 'old', run: 1 }] },
    { engineSha: 'b'.repeat(40), results: [{ stage: 'end-to-end', caseId: 'new', run: 1 }] },
    'c'.repeat(40),
  );
  assert.equal(accepted.engineSha, 'c'.repeat(40));
  assert.deepEqual(accepted.results.map(({ stage, caseId }) => `${stage}/${caseId}`), ['end-to-end/new', 'triage/old']);
});
