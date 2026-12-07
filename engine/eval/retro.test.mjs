import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import test from 'node:test';
import { execute, gradeAdvisorPlan, loadAdvisorVerdictContract, renderPrompt } from './run-eval.mjs';
import { gradeRetro } from './graders.mjs';
import { retroBaselineNeeded } from './decision-gate.mjs';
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
});

test('an absent retro baseline is bootstrapped once; partial retro baselines fail closed', () => {
  assert.equal(retroBaselineNeeded({ results: [] }, c), true);
  const complete = { results: [{ stage: 'retro', caseId: c.id, run: 1, caseSha: retroCaseSha(c) }] };
  assert.equal(retroBaselineNeeded(complete, c), false);
  assert.throws(() => retroBaselineNeeded({ results: [{ stage: 'retro', caseId: 'other', run: 1 }] }, c), /incomplete retro coverage/);
  assert.throws(() => retroBaselineNeeded({ results: [{ stage: 'retro', caseId: c.id, run: 1, caseSha: '0'.repeat(64) }] }, c), /stale retro case coverage/);
});
