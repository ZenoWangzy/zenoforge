import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';
import { fullSuiteSchedulePlan, mainRedReport } from './main-ci-full-suite.mjs';

const root = fileURLToPath(new URL('..', import.meta.url));

test('the main schedule selects eight shards and skips a SHA with the latest full-green artifact', () => {
  const greenSha = 'a'.repeat(40);
  const headSha = 'b'.repeat(40);
  const artifacts = { artifacts: [
    {
      name: 'engine-tests-full-green',
      expired: false,
      created_at: '2026-12-14T12:00:00Z',
      workflow_run: { head_branch: 'main', head_sha: greenSha },
    },
    {
      name: 'engine-tests-full-green',
      expired: false,
      created_at: '2026-12-14T13:00:00Z',
      workflow_run: { head_branch: 'agent/other', head_sha: headSha },
    },
  ] };

  assert.deepEqual(fullSuiteSchedulePlan(greenSha, artifacts), {
    full_suite: true,
    shard_count: 8,
    shards: [0, 1, 2, 3, 4, 5, 6, 7],
    skip_suites: true,
    last_full_green_sha: greenSha,
  });
  assert.deepEqual(fullSuiteSchedulePlan(headSha, artifacts), {
    full_suite: true,
    shard_count: 8,
    shards: [0, 1, 2, 3, 4, 5, 6, 7],
    skip_suites: false,
    last_full_green_sha: greenSha,
  });

  const workflow = readFileSync(`${root}/.github/workflows/engine-tests.yml`, 'utf8');
  assert.match(workflow, /schedule:\s*\n\s+- cron: ['"]0 \*\/6 \* \* \*['"]/);
  assert.match(workflow, /gh api --paginate --jq '\.artifacts\[\]'/);
  assert.match(workflow, /name: engine-tests-full-green\n\s+path: engine-tests-full-green\.txt/);
  assert.match(workflow, /github\.event_name == 'schedule' && needs\.select\.outputs\.skip_suites == 'true'/);
  assert.match(workflow, /full_suite: \$\{\{ github\.event_name == 'schedule' && steps\.schedule_check\.outputs\.full_suite \|\| steps\.select\.outputs\.full_suite \}\}/);
  assert.match(workflow, /skip_suites: \$\{\{ github\.event_name == 'schedule' && steps\.schedule_check\.outputs\.skip_suites \|\| steps\.batch_squash_check\.outputs\.skip_suites \}\}/);
  assert.match(workflow, /run: ': > "engine-test-failures-\$\{SHARD\}\.txt"'/);
  assert.match(workflow, /node engine\/main-ci-full-suite\.mjs --schedule-plan/);
  assert.match(workflow, /EVENT_NAME.*schedule/);
  assert.match(workflow, /schedule_check\.outputs\.skip_suites/);
  assert.match(workflow, /MAIN_RED_RANGE=%s\.\.%s/);
  assert.match(workflow, /node engine\/main-ci-full-suite\.mjs --report/);
  assert.match(workflow, /tee -a "\$GITHUB_STEP_SUMMARY"/);
  assert.match(workflow, /name: main-red-\$\{\{ github\.run_id \}\}/);
});

test('workflow_dispatch continues to run all eight engine-test shards', () => {
  const workflow = readFileSync(`${root}/.github/workflows/engine-tests.yml`, 'utf8');
  assert.match(workflow, /workflow_dispatch:/);
  assert.match(workflow, /if \[\[ "\$EVENT_NAME" != workflow_dispatch && "\$FULL_SUITE_RUN" != true \]\]/);
  assert.match(workflow, /bash tools\/run-engine-tests\.sh "\$SHARD" 8/);
});

test('a scheduled full-suite red report lists failed files and the full-green commit range', () => {
  const headSha = 'c'.repeat(40);
  const greenSha = 'a'.repeat(40);
  const report = mainRedReport(headSha, greenSha, [
    'engine/z.test.sh rc=1',
    'engine/a.test.mjs rc=2',
    'engine/z.test.sh rc=3',
  ]);

  assert.equal(report.range, `${greenSha}..${headSha}`);
  assert.deepEqual(report.failed_tests, ['engine/a.test.mjs', 'engine/z.test.sh']);
  assert.match(report.markdown, /engine\/a\.test\.mjs/);
  assert.match(report.markdown, /engine\/z\.test\.sh/);
  assert.match(report.markdown, new RegExp(`${greenSha}\\.\\.${headSha}`));
  assert.match(report.markdown, new RegExp(`MAIN_RED_RANGE=${greenSha}\\.\\.${headSha}`));
});
