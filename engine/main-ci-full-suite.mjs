import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const SHA = /^[0-9a-f]{40}$/;
const FULL_GREEN_ARTIFACT = 'engine-tests-full-green';

export function fullSuiteSchedulePlan(headSha, response) {
  const artifacts = Array.isArray(response?.artifacts) ? response.artifacts : [];
  const lastFullGreenSha = artifacts
    .filter((artifact) => artifact?.name === FULL_GREEN_ARTIFACT
      && artifact.expired !== true
      && artifact.workflow_run?.head_branch === 'main'
      && SHA.test(artifact.workflow_run?.head_sha ?? ''))
    .sort((left, right) => String(right.created_at ?? '').localeCompare(String(left.created_at ?? ''))
      || Number(right.id ?? 0) - Number(left.id ?? 0))
    .at(0)?.workflow_run.head_sha ?? null;

  return {
    full_suite: true,
    shard_count: 8,
    shards: [0, 1, 2, 3, 4, 5, 6, 7],
    skip_suites: SHA.test(headSha) && headSha === lastFullGreenSha,
    last_full_green_sha: lastFullGreenSha,
  };
}

export function mainRedReport(headSha, lastFullGreenSha, failureEntries) {
  const baseSha = SHA.test(lastFullGreenSha ?? '') ? lastFullGreenSha : 'none';
  const range = `${baseSha}..${headSha}`;
  const failedTests = [...new Set(failureEntries
    .map((entry) => /^(engine\/\S+) rc=\d+$/.exec(entry.trim())?.[1])
    .filter(Boolean))].sort();
  const testLines = failedTests.length > 0
    ? failedTests.map((path) => `- \`${path}\``)
    : ['- No failed test file was recorded in the shard outputs.'];
  const markdown = [
    '## Full engine suite red',
    '',
    'Failed test files:',
    ...testLines,
    '',
    `Commit range: \`${range}\``,
    '',
    `MAIN_RED_RANGE=${range}`,
    `MAIN_RED_FAILED_FILES=${failedTests.join(',') || 'none'}`,
  ].join('\n');

  return { failed_tests: failedTests, range, markdown };
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  if (process.argv[2] === '--schedule-plan') {
    let response = {};
    try {
      response = JSON.parse(readFileSync(0, 'utf8'));
    } catch {}
    process.stdout.write(`${JSON.stringify(fullSuiteSchedulePlan(process.argv[3] ?? '', response))}\n`);
  } else if (process.argv[2] === '--report') {
    const report = mainRedReport(
      process.argv[3] ?? '',
      process.argv[4] ?? '',
      readFileSync(0, 'utf8').split(/\r?\n/),
    );
    process.stdout.write(`${report.markdown}\n`);
  } else {
    process.stderr.write('usage: main-ci-full-suite.mjs --schedule-plan <head-sha> | --report <head-sha> <last-full-green-sha>\n');
    process.exitCode = 2;
  }
}
