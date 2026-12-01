import { zfEnv } from './pack-dir.mjs';
import { existsSync, realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const CI_RUNNER_USER_DEFAULT = 'vecta-ci';
const CI_SUITES_LANE_DEFAULT = 'vecta-suites';

export function ciTargetConfig(environment = process.env) {
  return {
    runnerUser: zfEnv('CI_RUNNER_USER', CI_RUNNER_USER_DEFAULT, environment),
    suitesLane: zfEnv('CI_SUITES_LANE', CI_SUITES_LANE_DEFAULT, environment),
  };
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  const [command, key, ...extra] = process.argv.slice(2);
  const config = ciTargetConfig();
  if (command !== '--get' || extra.length || !Object.hasOwn(config, key)) {
    console.error(`Usage: node ci-target-config.mjs --get ${Object.keys(config).join('|')}`);
    process.exitCode = 1;
  } else {
    process.stdout.write(`${config[key]}\n`);
  }
}
