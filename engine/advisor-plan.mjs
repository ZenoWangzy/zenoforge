import { realpathSync, existsSync } from 'node:fs';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const schemaPath = join(dirname(fileURLToPath(import.meta.url)), 'prompts/advisor.schema.json');
const schema = JSON.parse(readFileSync(schemaPath, 'utf8'));
const verdicts = JSON.parse(readFileSync(join(dirname(schemaPath), 'advisor-verdicts.json'), 'utf8'));
const defaultContract = { schema, verdicts };

function matchesSchema(value, shape, optionalProperties = []) {
  const types = Array.isArray(shape.type) ? shape.type : [shape.type];
  if (value === null) return types.includes('null') || shape.type === undefined;
  if (types.includes('object')) {
    if (value === null || typeof value !== 'object' || Array.isArray(value)) return false;
    if ((shape.required ?? []).some((key) => !optionalProperties.includes(key) && !Object.hasOwn(value, key))) return false;
    if (shape.additionalProperties === false) {
      const allowed = new Set(Object.keys(shape.properties ?? {}));
      if (Object.keys(value).some((key) => !allowed.has(key))) return false;
    }
    return Object.entries(shape.properties ?? {}).every(([key, propertySchema]) =>
      !Object.hasOwn(value, key) || matchesSchema(value[key], propertySchema));
  }

  if (types.includes('array')) {
    return Array.isArray(value)
      && value.length >= (shape.minItems ?? 0)
      && value.length <= (shape.maxItems ?? Number.POSITIVE_INFINITY)
      && value.every((item) => matchesSchema(item, shape.items ?? {}));
  }

  if (types.includes('string')) {
    return typeof value === 'string'
      && value.length >= (shape.minLength ?? 0)
      && (shape.pattern === undefined || new RegExp(shape.pattern).test(value))
      && (shape.enum === undefined || shape.enum.includes(value));
  }

  return true;
}

function matchesReframe(plan) {
  if (!Object.hasOwn(plan, 'candidate_problems') && !Object.hasOwn(plan, 'selected_problem')) return true;
  if (!Array.isArray(plan.candidate_problems)) return false;
  if (plan.candidate_problems.length === 0) return plan.selected_problem === null || !Object.hasOwn(plan, 'selected_problem');
  if (plan.candidate_problems.length < 2 || plan.candidate_problems.length > 3) return false;
  return typeof plan.selected_problem === 'string'
    && plan.candidate_problems.some((candidate) => candidate.name === plan.selected_problem);
}

/**
 * Decide whether a parsed ruling can proceed, needs its one corrective ask,
 * or must be recorded as an advisor failure. The JSON schema remains the
 * contract; this check enforces the same plan rule at the result boundary.
 */
export function advisorVerdictContractFailures(contract = defaultContract) {
  const enumValues = contract.schema?.properties?.verdict?.enum;
  const terminal = contract.verdicts?.terminal;
  const requiresPlan = contract.verdicts?.requires_plan;
  if (!Array.isArray(enumValues) || !Array.isArray(terminal) || !Array.isArray(requiresPlan)) {
    return ['advisor verdict contract must define the verdict enum, terminal and requires_plan arrays'];
  }
  const classified = [...terminal, ...requiresPlan];
  if (classified.some((value) => typeof value !== 'string') || new Set(classified).size !== classified.length) {
    return ['advisor verdict contract has duplicate or non-string classifications'];
  }
  return classified.length === enumValues.length && enumValues.every((value) => classified.includes(value))
    ? []
    : ['advisor verdict classifications must cover the schema enum exactly once'];
}

export function advisorPlanAction(ruling, reasked = false, contract = defaultContract) {
  if (ruling === null || typeof ruling !== 'object' || Array.isArray(ruling)) return 'not-applicable';
  if (advisorVerdictContractFailures(contract).length) return 'failure';
  const planSchema = contract.schema.properties?.plan;
  const verdictSchema = contract.schema.properties?.verdict;
  if (!verdictSchema?.enum?.includes(ruling.verdict)) return 'not-applicable';
  if (contract.verdicts.terminal.includes(ruling.verdict)) return 'valid';
  if (!contract.verdicts.requires_plan.includes(ruling.verdict)) return 'failure';
  if (ruling.plan === null || !planSchema || !matchesSchema(ruling.plan, planSchema, ['candidate_problems', 'selected_problem']) || !matchesReframe(ruling.plan)) return reasked ? 'failure' : 'reask';
  return 'valid';
}

const planSectionStart = '<!-- advisor-plan:start -->';
const planSectionEnd = '<!-- advisor-plan:end -->';
const existingPlanSection = new RegExp(
  `(?:\\n\\s*)?${planSectionStart}[\\s\\S]*?${planSectionEnd}`,
  'g',
);

function advisorPlanReframe(plan) {
  const candidates = Array.isArray(plan?.candidate_problems) ? plan.candidate_problems : [];
  if (candidates.length === 0) return 'Missing reframe data: no candidate problems were recorded.';
  const lines = candidates.map(({ name, signal }) => `- ${name}: ${signal}`);
  return ['Selected problem: ' + plan.selected_problem, ...lines].join('\n');
}

/** Append the original plan object as JSON, preserving all field values. */
export function advisorPlanBrief(brief, plan) {
  const base = String(brief ?? '').replace(existingPlanSection, '').trimEnd();
  const section = [
    planSectionStart,
    '## Advisor reframe',
    advisorPlanReframe(plan),
    '## Advisor plan (verbatim JSON)',
    JSON.stringify(plan),
    planSectionEnd,
  ].join('\n');
  return base ? `${base}\n\n${section}` : section;
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  const command = process.argv[2];
  const input = JSON.parse(readFileSync(0, 'utf8'));
  if (command === 'action') {
    process.stdout.write(`${advisorPlanAction(input.ruling, input.reasked === true)}\n`);
  } else if (command === 'brief') {
    process.stdout.write(`${advisorPlanBrief(input.brief, input.plan)}\n`);
  } else {
    process.stderr.write('advisor-plan.mjs: expected action or brief\n');
    process.exitCode = 2;
  }
}
