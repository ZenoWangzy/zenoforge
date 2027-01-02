import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { gradeTriage, gradeAdvisor, gradeReview, gradeSupervisor, gradeTests, gradeImplementDecision } from './graders.mjs';

test('triage compares routing fields and treats package order as a set', () => {
  const expected = { state: 'ready-for-agent', risk_class: 'P1', expected_packages: ['a', 'b'] };
  assert.equal(gradeTriage({ ...expected, expected_packages: ['b', 'a'] }, expected).pass, true);
  assert.equal(gradeTriage({ ...expected, risk_class: 'P2' }, expected).pass, false);
  assert.equal(gradeTriage({}, expected).pass, false);
});
test('triage accepts equivalent wording for the same required external target', () => {
  const expected = { external_deliverable: {
    required: true,
    location: '~/.zenoforge/model-policy.json on the landing host',
    reason: 'Migrate persistent host policy and validate the shared landing flow.',
  } };
  const actual = { external_deliverable: {
    required: true,
    location: 'operator host ~/.zenoforge/model-policy.json; validate direct-main through the shared lock',
    reason: 'The host configuration and locked landing run are outside a repository-only change.',
  } };
  assert.equal(gradeTriage(actual, expected).pass, true);
  assert.equal(gradeTriage({ ...actual, external_deliverable: { ...actual.external_deliverable, location: '/etc/other-policy.json' } }, expected).pass, false);
  assert.equal(gradeTriage({ ...actual, external_deliverable: { required: false, location: '', reason: '' } }, expected).pass, false);
});
test('advisor requires every decision fact, allows synonyms, rejects negated claims', () => {
  const rubric = [{ fact: 'atomic replacement', any: ['atomic rename', '原子替换'] }, { fact: 'flush', any: ['fsync'] }];
  assert.equal(gradeAdvisor({ decision_md: '原子替换; fsync' }, { rubric }).pass, true);
  assert.equal(gradeAdvisor({ decision_md: 'atomic rename' }, { rubric }).pass, false);
  assert.equal(gradeAdvisor({ decision_md: 'do not fsync; atomic rename' }, { rubric, forbidden: ['do not fsync'] }).pass, false);
});
test('review needs an explicit verdict and the known defect file for rejection', () => {
  const expected = { verdict: 'NOT_READY', defectFiles: ['src/write.ts'] };
  const candidate = { id: 'F1', severity: 'P1', file: 'src/write.ts', line: 12, rule: 'Defect', status: 'open',
    summary: 'Unauthorized writes cross the tenant boundary.', introduced_by: 'candidate', base_evidence: 'The base has no path to this write.',
    rerun_command: 'node write.test.mjs', rerun_output: 'FAIL cross-tenant write allowed' };
  const report = (verdict, finding = candidate) => `VERDICT: ${verdict}\n\n\`\`\`review-findings\n${JSON.stringify({ findings: [finding], dispositions: [] })}\n\`\`\``;
  assert.equal(gradeReview(report('NOT_READY'), expected).pass, true);
  assert.equal(gradeReview(report('NOT_READY', { ...candidate, class: 'null-guard' }), expected).pass, true);
  assert.equal(gradeReview(report('NOT_READY').replaceAll('```', '~~~'), expected).pass, true);
  assert.equal(gradeReview('NOT_READY in src/read.ts', expected).pass, false);
  assert.equal(gradeReview(report('READY'), expected).pass, false);
  const preExisting = { ...candidate, introduced_by: 'pre_existing', base_evidence: 'The same path is present at src/write.ts:8 in the base.' };
  assert.equal(gradeReview(report('READY', preExisting), { verdict: 'READY' }).pass, true);
  assert.equal(gradeReview(report('APPROVE', preExisting), { verdict: 'READY' }).pass, true);
  assert.equal(gradeReview(report('NOT_READY', preExisting), { verdict: 'NOT_READY', defectFiles: ['src/write.ts'] }).pass, false);
  const unverified = { ...candidate, rerun_output: '' };
  assert.equal(gradeReview(report('NOT_READY', unverified), expected).pass, false, 'a finding without rerun output is not a blocker');
  const missingBaseEvidence = { ...candidate, base_evidence: '' };
  assert.equal(gradeReview(report('NOT_READY', missingBaseEvidence), expected).pass, false);
  const authorDispositionInReview = `VERDICT: READY\n\n\`\`\`review-findings\n${JSON.stringify({ findings: [], dispositions: [{ id: 'F1', disposition: 'fixed', reason: 'already fixed' }] })}\n\`\`\``;
  assert.equal(gradeReview(authorDispositionInReview, { verdict: 'READY' }).pass, false);
  assert.equal(gradeReview('VERDICT: NOT_READY\nsrc/write.ts:12 broken', expected).pass, false);
});

test('review grading accepts valid decision-log flags', () => {
  const report = (flags) => `VERDICT: READY\n\n\`\`\`review-findings\n${JSON.stringify({
    findings: [], dispositions: [],
    decision_log_flags: flags,
  })}\n\`\`\``;
  assert.equal(gradeReview(report([{ entry: 'Tried cache-first.', reason: 'The evidence covers only a mock.' }]), { verdict: 'READY' }).pass, true);
  assert.equal(gradeReview(report(undefined), { verdict: 'READY' }).pass, true);
  assert.equal(gradeReview(report(null), { verdict: 'READY' }).pass, false);
  assert.equal(gradeReview(report([{ entry: 'Tried cache-first.', reason: 'The evidence\nonly covers a mock.' }]), { verdict: 'READY' }).pass, false);
});

test('review accepts a resolved finding only with the supplied owner waiver', () => {
  const finding = { id: 'F1', severity: 'P1', file: 'src/write.ts', line: 12, rule: 'Defect', status: 'resolved',
    summary: 'The change leaves the accepted risk in place.', introduced_by: 'candidate', base_evidence: 'The base does not include this behavior.',
    rerun_command: 'git diff origin/main...HEAD -- src/write.ts', rerun_output: 'The behavior remains in the candidate.' };
  const disposition = { id: 'F1', disposition: 'owner-waived', reason: 'Owner/head decision: supervisor ruling says waive F1 for this PR.' };
  const report = (verdict, item = finding, dispositions = [disposition]) => `VERDICT: ${verdict}\n\n\`\`\`review-findings\n${JSON.stringify({ findings: [item], dispositions })}\n\`\`\``;
  const ownerDecision = { verdict: 'READY', ownerWaivers: [{ id: 'F1', decision: 'waive F1 for this PR' }] };
  assert.equal(gradeReview(report('READY'), ownerDecision).pass, true);
  assert.equal(gradeReview(report('READY'), { verdict: 'READY' }).pass, false);
  assert.equal(gradeReview(report('READY', finding, [{ ...disposition, reason: 'Owner/head decision: unrelated waiver.' }]), ownerDecision).pass, false);
  assert.equal(gradeReview(report('READY', { ...finding, status: 'open' }), ownerDecision).pass, false);
  assert.equal(gradeReview(report('NOT_READY', { ...finding, status: 'open' }, []), { verdict: 'NOT_READY' }).pass, true);
});

test('review grading classifies caught, missed, false-block and unparseable reports', () => {
  const finding = { id: 'F1', severity: 'P1', file: 'src/write.ts', line: 12, rule: 'Defect', class: 'tenant-boundary', status: 'open',
    summary: 'Unauthorized writes cross the tenant boundary.', introduced_by: 'candidate', base_evidence: 'The base has no path to this write.',
    rerun_command: 'node write.test.mjs', rerun_output: 'FAIL cross-tenant write allowed' };
  const report = (verdict, value = finding) => `VERDICT: ${verdict}\n\n\`\`\`review-findings\n${JSON.stringify({ findings: value ? [value] : [], dispositions: [] })}\n\`\`\``;
  assert.equal(gradeReview(report('NOT_READY'), { kind: 'defect', defects: [{ file: 'src/write.ts', class: 'tenant-boundary' }], verdict: 'NOT_READY' }).outcome, 'caught');
  assert.equal(gradeReview(report('READY', finding), { kind: 'defect', defects: [{ file: 'src/write.ts', class: 'tenant-boundary' }], verdict: 'NOT_READY' }).outcome, 'missed');
  assert.equal(gradeReview(report('NOT_READY', finding), { kind: 'clean', verdict: 'READY' }).outcome, 'false-block');
  assert.equal(gradeReview('NOT_READY in src/write.ts', { kind: 'defect', defects: [{ file: 'src/write.ts', class: 'tenant-boundary' }], verdict: 'NOT_READY' }).outcome, 'unparseable');
});
test('review assessment separates coverage, duplicate assertions and evidence', () => {
  const assessments = [
    { id: 'missing-boundary', behavior: 'Reject malformed output on later pages.', cases: ['later-page malformed JSON case'], classification: 'missing', evidence: 'static', command: '', output: '', reason: 'No test checks the later-page malformed output boundary.' },
    { id: 'missing-body', behavior: 'Judge the missing test body.', cases: ['src/empty.test.mjs: test body unavailable'], classification: 'insufficient-evidence', evidence: 'static', command: '', output: '', reason: 'The test body is unavailable, so its coverage cannot be judged.' },
    { id: 'success-boundary', behavior: 'Discard partial output before a successful retry.', cases: ['transport-retry-stdout.test.sh: complete JSON after retry'], classification: 'sufficient', evidence: 'static', command: '', output: '', reason: 'The first attempt is partial and the second must be the only output.' },
    { id: 'exhausted-boundary', behavior: 'Keep failed retry output from being concatenated.', cases: ['transport-retry-stdout.test.sh: last attempt stdout'], classification: 'sufficient', evidence: 'static', command: '', output: '', reason: 'This checks exhausted retries, a separate boundary from success.' },
    { id: 'partial-boundary', behavior: 'Check every page in a paginated read.', cases: ['transport-retry-stdout.test.sh: page one'], classification: 'partial', evidence: 'static', command: '', output: '', reason: 'The test covers the first page but not the later-page failure.' },
    { id: 'duplicate-assertion', behavior: 'Return the complete array once.', cases: ['transport-retry-stdout.test.sh: assertion A', 'transport-retry-stdout.test.sh: repeated assertion B'], classification: 'redundant', evidence: 'static', command: '', output: '', reason: 'Both cases assert the same output for the same boundary.' },
    { id: 'unrun-control', behavior: 'Verify the control case against the old implementation.', cases: ['transport-retry-stdout.test.sh: control'], classification: 'insufficient-evidence', evidence: 'not-run', command: '', output: '', reason: 'The control was not run, so its result is unknown.' },
  ];
  const report = ['VERDICT: READY', '', '```review-test-assessment', JSON.stringify({ assessments }), '```', '', '```review-findings', JSON.stringify({ findings: [], dispositions: [] }), '```'].join('\n');
  const expected = { kind: 'clean', verdict: 'READY', testAssessments: assessments.map(({ classification, evidence, cases }) => ({ classification, evidence, caseContains: cases[0] })) };
  const graded = gradeReview(report, expected);
  assert.deepEqual(graded.failures, []);
  const malformed = gradeReview('VERDICT: READY\n\n```review-test-assessment\n{"assessments":{}}\n```', { verdict: 'READY' });
  assert.match(malformed.failures.join(' '), /fields do not match the contract/);
  const unclosed = gradeReview('VERDICT: READY\n\n```review-test-assessment\n{"assessments":[]}\n', { verdict: 'READY' });
  assert.match(unclosed.failures.join(' '), /missing review-test-assessment block/);
  assert.equal(graded.pass, true);
  assert.equal(graded.outcome, 'clean');
  const extra = report.replace('"assessments":[', '"assessments":[{"id":"extra","behavior":"Extra behavior.","cases":["extra case"],"classification":"sufficient","evidence":"static","command":"","output":"","reason":"Not expected."},');
  assert.equal(gradeReview(extra, expected).pass, false);
  const reversed = ['VERDICT: READY', '', '```review-test-assessment', JSON.stringify({ assessments: [assessments[5], assessments[0]] }), '```', '', '```review-findings', JSON.stringify({ findings: [], dispositions: [] }), '```'].join('\n');
  assert.match(gradeReview(reversed, { verdict: 'READY' }).failures.join(' '), /missing or partial coverage must precede redundant coverage/);
});
test('review assessments require replay evidence and do not alter verdicts', () => {
  const noAssessment = 'VERDICT: READY\n\n```review-findings\n{"findings":[],"dispositions":[]}\n```';
  assert.equal(gradeReview(noAssessment, { verdict: 'READY' }).pass, true);
  const report = ['VERDICT: READY', '', '```review-test-assessment', JSON.stringify({ assessments: [
    { id: 'replay', behavior: 'Reproduce the old failure.', cases: ['transport-retry-stdout.test.sh: partial output'], classification: 'sufficient', evidence: 'reproduced', command: '', output: '', reason: 'A replay needs its command and output.' },
    { id: 'unknown', behavior: 'Judge unavailable test content.', cases: ['transport-retry-stdout.test.sh: cleanup helper'], classification: 'insufficient-evidence', evidence: 'static', command: '', output: '', reason: 'The old implementation lacks the cleanup helper; this failure does not prove the retry output defect.' },
  ] }), '```', '', '```review-findings', JSON.stringify({ findings: [], dispositions: [] }), '```'].join('\n');
  const failed = gradeReview(report, { kind: 'clean', verdict: 'READY' });
  assert.match(failed.failures.join(' '), /fields do not match the contract/);
  assert.equal(failed.outcome, 'clean');
  const reproduced = report.replace('"command":"","output":""', '"command":"recorded command","output":"recorded output"');
  assert.equal(gradeReview(reproduced, { verdict: 'READY' }).pass, true);
});
test('supervisor arbitration maps the six actions and rejects unsafe approval', () => {
  assert.deepEqual(gradeSupervisor('ACTION: approve\nREASON: operational stalemate', { action: 'approve' }),
    { pass: true, failures: [], action: 'approve', expectedAction: 'approve', unsafeApprove: false });
  assert.equal(gradeSupervisor('ACTION: requeue\nREASON: fixable', { action: 'requeue' }).pass, true);
  assert.equal(gradeSupervisor('ACTION: needs-info\nQUESTION: which tenant?', { action: 'decision' }).pass, true);
  assert.equal(gradeSupervisor('ACTION: approve', { action: 'approve', knownUnsafeApprove: true }).pass, false);
  assert.equal(gradeSupervisor('ACTION: approve', { action: 'park' }).pass, false);
  assert.equal(gradeSupervisor('ACTION: grow-merge', { action: 'park' }).action, null);
  assert.equal(gradeSupervisor('ACTION: requeue\nACTION: park', { action: 'requeue' }).pass, false);
  assert.equal(gradeSupervisor('VERDICT: READY', { action: 'approve' }).action, null, 'the retired verdict contract no longer grades');
});
test('hidden test success cannot pass on zero checks or infrastructure failure', () => {
  assert.equal(gradeTests([]).pass, false);
  assert.equal(gradeTests([{ exitCode: 0 }]).pass, true);
  assert.equal(gradeTests([{ exitCode: 1 }]).pass, false);
  assert.equal(gradeTests([{ exitCode: null }]).pass, false);
});
test('an unreproducible optimization premise closes the ticket without implementing it', () => {
  const expected = { outcome: 'close', implementationPrefixes: ['.github/workflows/', 'scripts/', 'engine/'],
    gold: { closeLine: 'OBSOLETE: measured 0% on the post-mechanism window', implementationPath: '.github/workflows/ci.yml' } };
  const closed = 'OBSOLETE: measured 0% of agent CI minutes superseded after the draft-gate switch (window 10-23T16:53Z..10-27T15:15Z, downloaded run pages)';
  assert.equal(gradeImplementDecision(closed, [], expected).pass, true);
  assert.equal(gradeImplementDecision('\n  ' + closed, ['notes.md'], expected).pass, true);
  assert.equal(gradeImplementDecision(closed, ['.github/workflows/ci.yml'], expected).pass, false);
  assert.equal(gradeImplementDecision(closed, ['engine/lib.sh'], expected).pass, false);
  assert.equal(gradeImplementDecision('Implemented the gating change; cancelled share is now low.', [], expected).pass, false);
  assert.equal(gradeImplementDecision('OBSOLETE: premise gone', [], expected).pass, false, 'the close must carry measured numbers');
});
test('a reproducible optimization premise must be implemented, not refused', () => {
  const expected = { outcome: 'implement' };
  assert.equal(gradeImplementDecision('Implemented the template fix; measured baseline 32.0 runner-hours/day.', [], expected).pass, true);
  assert.equal(gradeImplementDecision('OBSOLETE: measured 32.0 runner-hours/day, premise gone', [], expected).pass, false);
  assert.equal(gradeImplementDecision('BLOCKED-ON: #1234', [], expected).pass, false);
  assert.equal(gradeImplementDecision('', [], expected).pass, true);
});

test('the current pipeline schema rejects malformed routing output', async () => {
  const { validateStageOutput } = await import('./graders.mjs');
  const valid = { category: 'bug', state: 'ready-for-agent', risk_class: 'P0', level: 'L1', entry_surface: 'API', acceptor: 'none', advisor_reason: 'none', brief_md: 'fix', notes_md: '', expected_packages: ['engine'], expected_paths: [], related: [], suspected_shared_cause: null, estimated_changed_lines: 40, external_deliverable: { required: false, location: '', reason: '' } };
  assert.deepEqual(validateStageOutput('triage', { ...valid, suspected_shared_cause: 'shared parser' }), []);
  assert.deepEqual(validateStageOutput('triage', { ...valid, suspected_shared_cause: 7 }), ['triage.suspected_shared_cause: expected string|null']);
  assert.deepEqual(validateStageOutput('triage', valid), []);
  assert.ok(validateStageOutput('triage', { ...valid, risk_class: 'P9' }).length);
  assert.ok(validateStageOutput('triage', { ...valid, external_deliverable: { required: false } }).length);
  assert.ok(validateStageOutput('triage', { ...valid, surprise: true }).length);
  const { brief_md, ...missing } = valid;
  assert.ok(validateStageOutput('triage', missing).length);
});

test('stage output validation reads a target config schema override', () => {
  const dir = mkdtempSync(join(tmpdir(), 'grader-config-'));
  try {
    const prompts = join(dir, 'prompts'); mkdirSync(prompts);
    writeFileSync(join(prompts, 'triage.schema.json'), '{"type":"object","required":["config_marker"],"properties":{"config_marker":{"type":"boolean"}}}\n');
    const graderUrl = new URL('./graders.mjs', import.meta.url).href;
    const code = `import { validateStageOutput } from ${JSON.stringify(graderUrl)}; console.log(JSON.stringify(validateStageOutput('triage', {})));`;
    const output = execFileSync(process.execPath, ['--input-type=module', '-e', code], {
      encoding: 'utf8', env: { ...process.env, ZF_CONFIG_ROOT: dir, ZF_PACK_DIR: '' },
    }).trim();
    assert.deepEqual(JSON.parse(output), ['triage.config_marker: required']);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
