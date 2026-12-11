import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { advisorPlanAction, advisorPlanBrief } from './advisor-plan.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const schema = JSON.parse(readFileSync(join(here, 'prompts/advisor.schema.json'), 'utf8'));
const verdicts = JSON.parse(readFileSync(join(here, 'prompts/advisor-verdicts.json'), 'utf8'));

test('advisor schema defines a nullable plan and terminal close verdicts', () => {
  const plan = schema.properties?.plan;
  assert.ok(plan, 'advisor schema is missing the plan contract');
  assert.deepEqual(schema.required, Object.keys(schema.properties));
  assert.deepEqual(plan.type, ['object', 'null']);
  assert.deepEqual(plan.required, Object.keys(plan.properties));
  assert.equal(plan.additionalProperties, false);
  assert.deepEqual(Object.keys(plan.properties), [
    'changes',
    'tests_fail_first',
    'non_goals',
    'candidate_problems',
    'selected_problem',
  ]);
  assert.deepEqual(plan.properties.changes.items.required, ['file', 'symbol', 'change']);
  assert.deepEqual(plan.properties.selected_problem.type, ['string', 'null']);
  assert.equal(schema.allOf, undefined);
  assert.equal(advisorPlanAction({ verdict: 'tracker', plan: null }), 'valid');
  assert.equal(advisorPlanAction({ verdict: 'duplicate', plan: null }), 'valid');
  assert.equal(advisorPlanAction({ verdict: 'advised' }), 'reask');
  assert.equal(advisorPlanAction({ verdict: 'advised', plan: null }), 'valid');
  assert.equal(advisorPlanAction({ verdict: 'advised', plan: null }, true), 'valid');
  assert.equal(advisorPlanAction({
    verdict: 'advised',
    plan: {
      changes: [{ file: 'engine/advisor-core.sh', symbol: 'advisor_plan_action', change: 'Validate before apply.' }],
      tests_fail_first: ['node --test engine/advisor-plan.test.mjs'],
      non_goals: ['Do not change provider selection.'],
      candidate_problems: [],
      selected_problem: null,
    },
  }), 'valid');
  const incompletePlan = {
    verdict: 'advised',
    plan: {
      changes: [{ file: 'engine/advisor-core.sh', symbol: 'advisor_plan_action', change: 'Validate before apply.' }],
      tests_fail_first: ['node --test engine/advisor-plan.test.mjs'],
      non_goals: ['Do not change provider selection.'],
    },
  };
  assert.equal(advisorPlanAction(incompletePlan), 'reask');
  assert.equal(advisorPlanAction(incompletePlan, true), 'failure');
});

test('advisor verdict classifications cover the schema enum and drive both plan gates', () => {
  const enumValues = schema.properties.verdict.enum;
  const classifiedValues = [...verdicts.terminal, ...verdicts.requires_plan];
  assert.equal(new Set(classifiedValues).size, classifiedValues.length, 'a verdict has multiple classifications');
  assert.deepEqual([...classifiedValues].sort(), [...enumValues].sort(), 'every schema verdict must have an explicit classification');

  for (const verdict of verdicts.terminal) {
    assert.equal(advisorPlanAction({ verdict }), 'valid', `${verdict} should not require a plan`);
  }
  for (const verdict of verdicts.requires_plan) {
    assert.equal(advisorPlanAction({ verdict }), 'reask', `${verdict} should require a plan`);
    assert.equal(advisorPlanAction({ verdict, plan: null }), 'valid', `${verdict} should accept the nullable plan field`);
  }
});

test('an advisor plan records candidate problem names, signals, and the selected problem', () => {
  const plan = {
    changes: [{ file: 'engine/worker.sh', symbol: 'dispatch_worker', change: 'Preserve the selected route.' }],
    tests_fail_first: ['bash engine/worker.test.sh'],
    non_goals: ['Do not change provider selection.'],
    candidate_problems: [
      { name: 'cache stampede', signal: 'many workers miss one key together' },
      { name: 'thundering herd', signal: 'retries synchronize after one shared failure' },
      { name: 'stale read', signal: 'the value is old without concurrent misses' },
    ],
    selected_problem: 'cache stampede',
  };

  assert.equal(advisorPlanAction({ verdict: 'advised', plan }), 'valid');
  const brief = advisorPlanBrief('Issue brief.\n\n## prior-art\nhttps://example.com/prior-art', plan);
  assert.ok(brief.includes(JSON.stringify(plan)));
  assert.match(brief, /cache stampede/);
  assert.match(brief, /many workers miss one key together/);
  assert.match(brief, /Selected problem: cache stampede/);
  assert.match(brief, /## prior-art\nhttps:\/\/example\.com\/prior-art/);
});

test('a null plan leaves the original worker brief unchanged', () => {
  const brief = 'Issue brief.\n\n## prior-art\nhttps://example.com/prior-art';
  assert.equal(advisorPlanBrief(brief, null), brief);
});

test('a null plan removes an older plan section from the worker brief', () => {
  const plan = {
    changes: [{ file: 'engine/worker.sh', symbol: 'dispatch_worker', change: 'Keep the routed plan intact.' }],
    tests_fail_first: ['bash engine/worker.test.sh'],
    non_goals: ['Do not change provider selection.'],
    candidate_problems: [],
    selected_problem: null,
  };
  const briefWithPlan = advisorPlanBrief('Issue brief.', plan);
  assert.equal(advisorPlanBrief(briefWithPlan, null), 'Issue brief.');
});

test('a selected problem must be one of the recorded candidates', () => {
  const plan = {
    changes: [{ file: 'engine/worker.sh', symbol: 'dispatch_worker', change: 'Preserve the selected route.' }],
    tests_fail_first: ['bash engine/worker.test.sh'],
    non_goals: ['Do not change provider selection.'],
    candidate_problems: [
      { name: 'cache stampede', signal: 'many workers miss one key together' },
      { name: 'thundering herd', signal: 'retries synchronize after one shared failure' },
    ],
    selected_problem: 'stale read',
  };

  assert.equal(advisorPlanAction({ verdict: 'advised', plan }), 'reask');
  assert.equal(advisorPlanAction({ verdict: 'advised', plan }, true), 'failure');
});

test('an empty candidate list stays valid and reports missing reframe data', () => {
  const plan = {
    changes: [{ file: 'engine/worker.sh', symbol: 'dispatch_worker', change: 'Preserve the selected route.' }],
    tests_fail_first: ['bash engine/worker.test.sh'],
    non_goals: ['Do not change provider selection.'],
    candidate_problems: [],
    selected_problem: null,
  };

  assert.equal(advisorPlanAction({ verdict: 'advised', plan }), 'valid');
  assert.match(advisorPlanBrief('Issue brief.', plan), /missing reframe data/i);
});

test('a missing or malformed non-close plan gets one re-ask, then becomes an advisor failure', () => {
  const missing = { verdict: 'advised', decision_md: 'Use the existing boundary.' };
  assert.equal(advisorPlanAction(missing), 'reask');
  assert.equal(advisorPlanAction(missing, true), 'failure');

  const incomplete = {
    verdict: 'recut',
    plan: { changes: [], tests_fail_first: ['bash engine/example.test.sh'], non_goals: ['docs'] },
  };
  assert.equal(advisorPlanAction(incomplete), 'reask');
  assert.equal(advisorPlanAction(incomplete, true), 'failure');
});

test('the dispatched worker brief carries the plan object verbatim and replaces an older plan', () => {
  const plan = {
    changes: [{ file: 'engine/worker.sh', symbol: 'dispatch_worker', change: 'Keep the routed plan intact.' }],
    tests_fail_first: ['bash engine/worker.test.sh --case missing-plan'],
    non_goals: ['Do not change the provider tier ladder.'],
    candidate_problems: [],
    selected_problem: null,
  };
  const brief = advisorPlanBrief('Existing issue brief.', plan);
  assert.ok(brief.includes(JSON.stringify(plan)));
  assert.ok(brief.startsWith('Existing issue brief.'));

  const nextPlan = { ...plan, non_goals: ['Do not change provider selection.'] };
  const replaced = advisorPlanBrief(brief, nextPlan);
  assert.equal(replaced.split('<!-- advisor-plan:start -->').length - 1, 1);
  assert.ok(replaced.includes(JSON.stringify(nextPlan)));
  assert.ok(!replaced.includes(JSON.stringify(plan)));
});
