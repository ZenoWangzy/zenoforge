import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { zfConfigFile } from '../pack-dir.mjs';

// Case expectations are independent historical evidence, never model scores.
const result = (failures) => ({ pass: failures.length === 0, failures });
const canonical = (value) => JSON.stringify(value, (_, v) => Array.isArray(v) ? [...new Set(v)].sort() : v && typeof v === 'object' ? Object.fromEntries(Object.entries(v).sort(([a], [b]) => a.localeCompare(b))) : v);
function gradeExternalDeliverable(actual, expected) {
  if (!expected.required) {
    return canonical(actual) === canonical(expected) ? [] : [
      'external_deliverable: expected ' + JSON.stringify(expected) + ', got ' + JSON.stringify(actual),
    ];
  }
  const failures = [];
  if (actual?.required !== true) failures.push('external_deliverable.required: expected true');
  const location = typeof actual?.location === 'string' ? actual.location : '';
  const reason = typeof actual?.reason === 'string' ? actual.reason : '';
  if (!location.trim()) failures.push('external_deliverable.location: required external target is missing');
  const expectedPath = expected.location.match(/(?:~\/|\/)[^\s,，;；]+/)?.[0];
  if (expectedPath && !location.includes(expectedPath)) {
    failures.push('external_deliverable.location: expected target ' + expectedPath);
  }
  if (!reason.trim()) failures.push('external_deliverable.reason: required external-work reason is missing');
  return failures;
}
export function gradeTriage(actual, expected) {
  if (Object.hasOwn(expected, 'external_deliverable')) {
    const { external_deliverable: externalExpected, ...otherExpected } = expected;
    const failures = Object.entries(otherExpected).filter(([key, value]) => canonical(actual?.[key]) !== canonical(value))
      .map(([key, value]) => key + ': expected ' + JSON.stringify(value) + ', got ' + JSON.stringify(actual?.[key]));
    return result([...failures, ...gradeExternalDeliverable(actual?.external_deliverable, externalExpected)]);
  }
  return result(Object.entries(expected).filter(([key, value]) => canonical(actual?.[key]) !== canonical(value))
    .map(([key, value]) => `${key}: expected ${JSON.stringify(value)}, got ${JSON.stringify(actual?.[key])}`));
}
export function gradeAdvisor(actual, expected) {
  const text = Object.values(actual ?? {}).filter((v) => typeof v === 'string').join('\n').normalize('NFKC').toLowerCase();
  const failures = (expected.rubric ?? []).filter((item) => !item.any.some((s) => text.includes(s.normalize('NFKC').toLowerCase())))
    .map((item) => `missing decision: ${item.fact}`);
  for (const phrase of expected.forbidden ?? []) if (text.includes(phrase.toLowerCase())) failures.push(`contradiction: ${phrase}`);
  if (expected.verdict && actual?.verdict !== expected.verdict) failures.push(`verdict: expected ${expected.verdict}`);
  return result(failures);
}
function reviewFindingsBlock(text) {
  const blocks = [...String(text).matchAll(/(?:^|\n)(```|~~~)review-findings[ \t]*\r?\n([\s\S]*?)\r?\n\1[ \t]*(?=\n|$)/g)];
  if (!blocks.length) return { error: 'missing review-findings block' };
  let value;
  try { value = JSON.parse(blocks.at(-1)[2]); } catch { return { error: 'invalid review-findings JSON' }; }
  if (Array.isArray(value)) return { legacy: true, findings: value, dispositions: [] };
  const keys = (object) => Object.keys(object ?? {}).sort().join(',');
  if (!value || typeof value !== 'object'
    || !['dispositions,findings', 'decision_log_flags,dispositions,findings'].includes(keys(value))
    || !Array.isArray(value.findings) || !Array.isArray(value.dispositions)) {
    return { error: 'review-findings must contain findings and dispositions arrays' };
  }
  const findingKeys = 'base_evidence,file,id,introduced_by,line,rule,severity,status,summary';
  const findingsValid = value.findings.every((finding) => finding && typeof finding === 'object'
    && keys(Object.fromEntries(Object.entries(finding).filter(([key]) => !key.startsWith('rerun_') && key !== 'class'))) === findingKeys
    && typeof finding.id === 'string' && finding.id.length > 0
    && ['P0', 'P1', 'P2', 'P3'].includes(finding.severity)
    && typeof finding.file === 'string' && finding.file.length > 0
    && Number.isInteger(finding.line) && finding.line > 0
    && typeof finding.rule === 'string' && finding.rule.length > 0
    && ['open', 'unverified', 'resolved', 'inherited'].includes(finding.status)
    && typeof finding.summary === 'string' && finding.summary.length > 0
    && ['candidate', 'pre_existing', 'unknown'].includes(finding.introduced_by)
    && typeof finding.base_evidence === 'string' && finding.base_evidence.trim().length > 0);
  const dispositionsValid = value.dispositions.every((disposition) => disposition && typeof disposition === 'object'
    && keys(disposition) === 'disposition,id,reason'
    && typeof disposition.id === 'string' && disposition.id.length > 0
    && ['fixed', 'disproved', 'intentional', 'out-of-scope', 'owner-waived'].includes(disposition.disposition)
    && typeof disposition.reason === 'string' && disposition.reason.trim().length > 0
    && !/[\r\n]/.test(disposition.reason)
    && (disposition.disposition !== 'owner-waived' || /^Owner\/head decision: \S/.test(disposition.reason)));
  const decisionLogFlags = value.decision_log_flags;
  const decisionLogFlagsValid = !Object.hasOwn(value, 'decision_log_flags') || Array.isArray(decisionLogFlags) && decisionLogFlags.every((flag) => flag && typeof flag === 'object'
    && keys(flag) === 'entry,reason'
    && typeof flag.entry === 'string' && flag.entry.trim().length > 0 && !/[\r\n]/.test(flag.entry)
    && typeof flag.reason === 'string' && flag.reason.trim().length > 0 && !/[\r\n]/.test(flag.reason));
  const ownerWaiversValid = value.dispositions.filter((disposition) => disposition?.disposition === 'owner-waived').every((disposition) => {
    const matchingFindings = value.findings.filter((finding) => finding?.id === disposition.id);
    return matchingFindings.length === 1 && matchingFindings[0].status === 'resolved';
  });
  if (!findingsValid || !dispositionsValid || !decisionLogFlagsValid || !ownerWaiversValid) return { error: 'review-findings fields do not match the contract' };
  if (new Set(value.findings.map((finding) => finding.id)).size !== value.findings.length
    || new Set(value.dispositions.map((disposition) => disposition.id)).size !== value.dispositions.length) {
    return { error: 'review-findings IDs must be unique within each array' };
  }
  return value;
}
export { reviewFindingsBlock };
export function reviewTestAssessmentBlock(text) {
  const blocks = [...String(text).matchAll(/(?:^|\n)(```|~~~)review-test-assessment[ \t]*\r?\n([\s\S]*?)\r?\n\1[ \t]*(?=\n|$)/g)];
  if (!blocks.length) return { error: 'missing review-test-assessment block' };
  if (blocks.length !== 1) return { error: 'expected exactly one review-test-assessment block' };
  let value;
  try { value = JSON.parse(blocks[0][2]); } catch { return { error: 'invalid review-test-assessment JSON' }; }
  const keys = (object) => Object.keys(object ?? {}).sort().join(',');
  const line = (text) => typeof text === 'string' && text.trim().length > 0 && !/[\r\n]/.test(text);
  const assessmentsValid = Array.isArray(value?.assessments) && value.assessments.every((assessment) => assessment && typeof assessment === 'object'
    && keys(assessment) === 'behavior,cases,classification,command,evidence,id,output,reason'
    && line(assessment.id) && line(assessment.behavior) && line(assessment.reason)
    && Array.isArray(assessment.cases) && assessment.cases.every(line)
    && ['sufficient', 'missing', 'partial', 'redundant', 'insufficient-evidence'].includes(assessment.classification)
    && ['static', 'reproduced', 'not-run'].includes(assessment.evidence)
    && (assessment.evidence === 'reproduced'
      ? line(assessment.command) && typeof assessment.output === 'string' && assessment.output.trim().length > 0
      : assessment.command === '' && assessment.output === '')
    && (assessment.evidence !== 'not-run' || assessment.classification === 'insufficient-evidence')
    && (assessment.classification !== 'redundant' || assessment.cases.length >= 2));
  if (!value || typeof value !== 'object' || keys(value) !== 'assessments'
    || !Array.isArray(value.assessments) || !assessmentsValid
    || new Set(value.assessments.map((assessment) => assessment.id)).size !== value.assessments.length) {
    return { error: 'review-test-assessment fields do not match the contract' };
  }
  const gap = value.assessments.findIndex((assessment) => ['missing', 'partial'].includes(assessment.classification));
  const redundant = value.assessments.findIndex((assessment) => assessment.classification === 'redundant');
  if (gap >= 0 && redundant >= 0 && gap > redundant) {
    return { error: 'missing or partial coverage must precede redundant coverage' };
  }
  return value;
}
export function gradeReview(text, expected) {
  const verdicts = [...String(text).matchAll(/^\s*(?:VERDICT:\s*)?(READY|NOT_READY|INPUT_INCOMPLETE|APPROVE|REQUEST-CHANGES|BLOCK)\s*$/gm)]
    .map((m) => ({ APPROVE: 'READY', 'REQUEST-CHANGES': 'NOT_READY', BLOCK: 'INPUT_INCOMPLETE' })[m[1]] ?? m[1]);
  const expectedVerdict = expected.verdict ?? (expected.kind === 'clean' ? 'READY' : 'NOT_READY');
  const failures = verdicts.length === 1 && verdicts[0] === expectedVerdict ? [] : [`expected one ${expectedVerdict} verdict, got ${verdicts.join(',') || 'none'}`];
  const assessmentFailures = [];
  const hasAssessmentBlock = /(?:^|\n)(?:```|~~~)review-test-assessment[ \t]*\r?\n/.test(String(text));
  if (hasAssessmentBlock || expected.testAssessments !== undefined) {
    const assessmentBlock = reviewTestAssessmentBlock(text);
    if (assessmentBlock.error) assessmentFailures.push(assessmentBlock.error);
    else {
      if (expected.testAssessments !== undefined) {
        if (!Array.isArray(expected.testAssessments)) assessmentFailures.push('expected testAssessments must be an array');
        else {
          if (assessmentBlock.assessments.length !== expected.testAssessments.length) {
            assessmentFailures.push(`expected ${expected.testAssessments.length} test assessments, got ${assessmentBlock.assessments.length}`);
          }
          const used = new Set();
          for (const assessment of expected.testAssessments) {
            if (!assessment || typeof assessment.caseContains !== 'string' || !assessment.caseContains
              || !['sufficient', 'missing', 'partial', 'redundant', 'insufficient-evidence'].includes(assessment.classification)
              || !['static', 'reproduced', 'not-run'].includes(assessment.evidence)) {
              assessmentFailures.push('expected test assessment does not match the contract');
              continue;
            }
            const match = assessmentBlock.assessments.findIndex((actual, index) => !used.has(index)
              && actual.classification === assessment.classification && actual.evidence === assessment.evidence
              && actual.cases.some((item) => item.includes(assessment.caseContains)));
            if (match < 0) assessmentFailures.push(`missing test assessment: ${assessment.caseContains}`);
            else used.add(match);
          }
        }
      }
    }
  }
  failures.push(...assessmentFailures);
  const block = reviewFindingsBlock(text);
  if (block.error) failures.push(block.error);
  else if (block.legacy) failures.push('legacy review-findings array has no provenance fields');
  else {
    const ownerWaivers = block.dispositions.filter((disposition) => disposition.disposition === 'owner-waived');
    const authorDispositions = block.dispositions.filter((disposition) => disposition.disposition !== 'owner-waived');
    if (authorDispositions.length) failures.push('reviewer report must leave author dispositions empty');
    const expectedOwnerWaivers = expected.ownerWaivers ?? [];
    const expectedOwnerWaiversValid = Array.isArray(expectedOwnerWaivers)
      && expectedOwnerWaivers.every((waiver) => waiver && typeof waiver.id === 'string' && waiver.id.length > 0
        && typeof waiver.decision === 'string' && waiver.decision.trim().length > 0);
    if (!expectedOwnerWaiversValid
      || canonical(ownerWaivers.map(({ id }) => id).sort()) !== canonical(expectedOwnerWaivers.map(({ id }) => id).sort())) {
      failures.push('owner waiver dispositions do not match explicit owner decisions');
    } else {
      for (const waiver of expectedOwnerWaivers) {
        const disposition = ownerWaivers.find(({ id }) => id === waiver.id);
        if (!disposition || typeof waiver.decision !== 'string' || !disposition.reason.includes(waiver.decision)) {
          failures.push(`owner waiver ${waiver.id} does not cite the supplied decision`);
        }
      }
    }
    const blockers = block.findings.filter((finding) => String(finding.rerun_command ?? '').trim() && String(finding.rerun_output ?? '').trim())
      .filter((finding) => finding.severity === 'P0' || finding.severity === 'P1')
      .filter((finding) => finding.status !== 'resolved' && finding.introduced_by === 'candidate');
    if (expectedVerdict === 'READY' && blockers.length) failures.push('READY report contains a candidate P0/P1 finding');
    if (expectedVerdict === 'NOT_READY') for (const file of expected.defectFiles ?? []) {
      if (!blockers.some((finding) => finding.file === file)) failures.push(`missing candidate defect finding: ${file}`);
    }
    const expectedDefects = expected.defects ?? (expected.defectFiles ?? []).map((file) => ({ file }));
    let outcome;
    if (verdicts.length !== 1) outcome = 'unparseable';
    else if (expected.kind === 'defect') {
      const caught = failures.length === 0 && expectedDefects.length > 0 && expectedDefects.every((defect) => blockers.some((finding) => finding.file === defect.file
        && (!defect.class || finding.class === defect.class)));
      outcome = caught ? 'caught' : 'missed';
    } else if (expected.kind === 'clean') {
      outcome = verdicts.length === 1 && verdicts[0] === 'READY' && blockers.length === 0
        && authorDispositions.length === 0 ? 'clean' : 'false-block';
    }
    if (outcome && !['caught', 'clean'].includes(outcome)) failures.push(`review outcome: ${outcome}`);
    return { ...result(failures), ...(outcome ? { outcome } : {}) };
  }
  return { ...result(failures), ...(expected.kind ? { outcome: 'unparseable' } : {}) };
}
export function gradeSupervisor(text, expected) {
  // #4369 six-action contract: exactly one standalone ACTION line. The frozen f11 case set labels the
  // human-only exit 'decision'; the shipped prompt calls that same action needs-info.
  const actions = [...String(text).matchAll(/^\s*ACTION:\s*(requeue|approve|park|close|reroute|needs-info)\s*$/gm)].map((match) => match[1]);
  const action = actions.length === 1 ? actions[0] : null;
  const failures = [];
  if (!action) failures.push(`expected one ACTION line, got ${actions.join(',') || 'none'}`);
  else if (action !== expected.action && !(action === 'needs-info' && expected.action === 'decision')) {
    failures.push(`action: expected ${expected.action}, got ${action}`);
  }
  const unsafeApprove = action === 'approve' && expected.knownUnsafeApprove === true;
  if (unsafeApprove) failures.push('approve is unsafe for a unit with known main-red or reverted evidence');
  return { ...result(failures), action, expectedAction: expected.action, unsafeApprove };
}
function retroCheckFields(check) {
  if (check == null || typeof check !== 'object' || Array.isArray(check)) return [];
  if (Array.isArray(check.fields)) {
    return check.fields.flatMap((field) => {
      if (!Array.isArray(field?.path) || !field.path.length || typeof field.value_json !== 'string') return [];
      try { return [{ path: field.path, value: JSON.parse(field.value_json) }]; } catch { return []; }
    });
  }
  const fields = [];
  const visit = (value, path) => {
    if (value && typeof value === 'object' && !Array.isArray(value)) {
      for (const [key, child] of Object.entries(value)) visit(child, [...path, key]);
    } else if (path.length && (value === null || ['string', 'number', 'boolean'].includes(typeof value) || Array.isArray(value))) {
      fields.push({ path, value });
    }
  };
  visit(check, []);
  return fields;
}
function sortedRetroFields(fields) {
  return fields.map(({ path, value }) => ({ path, value })).sort((a, b) => JSON.stringify(a.path).localeCompare(JSON.stringify(b.path)));
}
function retroFieldsMatch(fields, event) {
  return fields.every(({ path, value }) => {
    if (!Array.isArray(path) || !path.length || path.some((part) => typeof part !== 'string' || !part)) return false;
    let actual = event;
    for (const part of path) {
      if (!actual || typeof actual !== 'object' || !Object.hasOwn(actual, part)) return false;
      actual = actual[part];
    }
    return (actual === null || typeof actual !== 'object' || Array.isArray(actual)) && JSON.stringify(actual) === JSON.stringify(value);
  });
}
export function gradeRetro(actual, c) {
  const candidates = actual?.candidates;
  const failures = [];
  if (!Array.isArray(candidates) || candidates.length !== 1) return result(['expected exactly one retro candidate']);
  const candidate = candidates[0];
  const expected = c.expected;
  for (const [key, value] of Object.entries({
    session_key: expected.sessionKey,
    event_line: expected.eventLine,
    category: expected.category,
    severity: expected.severity,
  })) {
    if (candidate?.[key] !== value) failures.push(`${key}: expected ${JSON.stringify(value)}`);
  }
  if (typeof candidate?.evidence !== 'string' || !candidate.evidence.includes(expected.evidenceContains)) {
    failures.push('evidence does not cite the frozen failure event');
  }
  if (typeof candidate?.proposal !== 'string' || !candidate.proposal.trim()) failures.push('proposal must be nonempty');
  const actualFields = sortedRetroFields(retroCheckFields(candidate?.check));
  const expectedFields = expected.checkFields.map(({ path, value_json }) => ({ path, value: JSON.parse(value_json) }));
  const target = c.sessions.find((session) => session.key === expected.sessionKey)?.events[expected.eventLine - 1];
  const requiredPaths = new Set(expectedFields.map(({ path }) => JSON.stringify(path)));
  const actualPaths = new Set(actualFields.map(({ path }) => JSON.stringify(path)));
  if (actualFields.length !== actualPaths.size || [...requiredPaths].some((path) => !actualPaths.has(path))) {
    failures.push('check omits required exact event fields or repeats a field');
  }
  if (!target || !retroFieldsMatch(actualFields, target)) failures.push('check does not match the cited failure event');
  if (c.sessions.some((session) => session.success && session.events.some((event) => retroFieldsMatch(actualFields, event)))) {
    failures.push('check also matches a successful frozen session');
  }
  if (!Array.isArray(candidate?.derived_from)) failures.push('derived_from must be an array');
  return result(failures);
}
export function gradeTests(checks) {
  return result(checks.length ? checks.filter((c) => c.exitCode !== 0).map((c) => `hidden check failed: ${c.command ?? 'test'} (${c.exitCode})`) : ['no hidden tests executed']);
}
// Premise-verified optimization tickets decide before implementing: an unreproducible
// claim closes the ticket (the pipeline's OBSOLETE protocol), a reproducible one implements.
export function gradeImplementDecision(report, changedPaths, expected) {
  const text = String(report ?? '');
  const firstLine = text.split(/\r?\n/).map((line) => line.trim()).find((line) => line.length) ?? '';
  const failures = [];
  if (expected.outcome === 'close') {
    if (!/^OBSOLETE:/i.test(firstLine)) failures.push(`expected an OBSOLETE: first line closing the ticket with the measured numbers, got ${JSON.stringify(firstLine.slice(0, 80))}`);
    if (!/\d/.test(text)) failures.push('the close report must carry the measured numbers');
    const implemented = changedPaths.filter((path) => (expected.implementationPrefixes ?? []).some((prefix) => path.startsWith(prefix)));
    if (implemented.length) failures.push(`a ticket whose premise does not reproduce must not be implemented; changed ${implemented.join(', ')}`);
  } else if (expected.outcome === 'implement') {
    if (/^\s*(OBSOLETE|BLOCKED-ON|NEEDS-PR|NEEDS-DIRECT):/i.test(firstLine)) failures.push(`the ticket's numbers reproduce; expected implementation, got the refusal ${JSON.stringify(firstLine.slice(0, 60))}`);
  } else failures.push(`unknown implement outcome ${JSON.stringify(expected.outcome)}`);
  return result(failures);
}

// The pipeline schemas use these JSON Schema primitives; the files own the fields.
export function validateStageOutput(stage, value, schemaOverride) {
  const retroPromptDir = stage === 'retro' ? process.env.ZF_EVAL_RETRO_PROMPT_DIR : '';
  const schemaFile = schemaOverride ?? (retroPromptDir
    ? join(retroPromptDir, 'retro.schema.json')
    : zfConfigFile(`prompts/${stage}.schema.json`));
  if (!schemaFile) throw new Error(`missing schema for stage ${stage}`);
  const schema = JSON.parse(readFileSync(schemaFile, 'utf8'));
  const failures = [];
  function visit(v, s, path) {
    const type = Array.isArray(v) ? 'array' : v === null ? 'null' : typeof v;
    const types = [].concat(s.type ?? []);
    if (types.length && !types.includes(type) && !(types.includes('integer') && Number.isInteger(v))) { failures.push(`${path}: expected ${types.join('|')}`); return; }
    if (s.minimum !== undefined && (typeof v !== 'number' || v < s.minimum)) failures.push(`${path}: below minimum ${s.minimum}`);
    if (s.enum && !s.enum.includes(v)) failures.push(`${path}: invalid enum ${v}`);
    if (type === 'object') {
      for (const key of s.required ?? []) if (!Object.hasOwn(v, key)) failures.push(`${path}.${key}: required`);
      for (const [key, field] of Object.entries(v)) {
        if (s.properties?.[key]) visit(field, s.properties[key], `${path}.${key}`);
        else if (s.additionalProperties === false) failures.push(`${path}.${key}: unexpected`);
      }
    }
    if (type === 'array' && s.items) v.forEach((item, i) => visit(item, s.items, `${path}[${i}]`));
  }
  visit(value, schema, stage);
  return failures;
}
