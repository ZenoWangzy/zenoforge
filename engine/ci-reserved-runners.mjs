import { realpathSync, existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { ciTargetConfigValue } from './ci-target-config.mjs';

export function validateReservedRunners(runners, runnerPrefix) {
  assert.ok(typeof runnerPrefix === 'string' && runnerPrefix.length, 'CI_RUNNER_PREFIX target configuration is required');
  const postsubmitLane = `${runnerPrefix}-postsubmit`;
  assert.ok(Array.isArray(runners), 'runner inventory must be an array');
  const counts = {};
  for (const [lane, minimum] of [[`${runnerPrefix}-main`, 5], [postsubmitLane, 1]]) {
    const reserved = runners.filter(runner => runner.labels.some(label => label.name === lane));
    // CTO 2026-10-12: share main capacity within the 12-runner cap; reserve Postsubmit only.
    for (const runner of lane === postsubmitLane ? reserved : []) {
      const shared = runner.labels.filter(label => label.name !== lane &&
        [runnerPrefix, ...['light', 'priority', 'main', 'postsubmit'].map(suffix => `${runnerPrefix}-${suffix}`)].includes(label.name));
      assert.equal(shared.length, 0, `${runner.name}: ${lane} overlaps PR labels`);
    }
    counts[lane] = reserved.filter(runner => runner.status === 'online').length;
    assert.ok(counts[lane] >= minimum, `${lane}: need ${minimum} online runners, found ${counts[lane]}`);
  }
  return counts;
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  const inventory = JSON.parse(readFileSync(0, 'utf8'));
  console.log(JSON.stringify(validateReservedRunners(inventory.runners, ciTargetConfigValue('runnerPrefix'))));
}
