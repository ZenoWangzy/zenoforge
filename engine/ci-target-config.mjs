import { zfEnv } from './pack-dir.mjs';
import { existsSync, realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const CI_RUNNER_USER_DEFAULT = 'vecta-ci';
const CI_CONFIG_KEYS = Object.freeze({
  runnerPrefix: 'CI_RUNNER_PREFIX',
  runnerUser: 'CI_RUNNER_USER',
  suitesLane: 'CI_SUITES_LANE',
});
const CI_REQUIRED_CONFIG_KEYS = Object.freeze(['runnerPrefix', 'suitesLane']);

function targetConfigValue(key, environment) {
  return zfEnv(key, undefined, environment);
}

function requiredTargetValue(key, environment) {
  const value = targetConfigValue(key, environment);
  if (typeof value !== 'string' || value.length === 0) {
    throw new Error(`Missing target configuration: ${key}`);
  }
  return value;
}

function missingRequiredTargetValues(environment) {
  return CI_REQUIRED_CONFIG_KEYS
    .filter(key => {
      const value = targetConfigValue(CI_CONFIG_KEYS[key], environment);
      return typeof value !== 'string' || value.length === 0;
    })
    .map(key => CI_CONFIG_KEYS[key]);
}

export function ciTargetRunnerUser(environment = process.env) {
  return zfEnv(CI_CONFIG_KEYS.runnerUser, CI_RUNNER_USER_DEFAULT, environment);
}

export function ciTargetConfigValue(key, environment = process.env) {
  if (!Object.hasOwn(CI_CONFIG_KEYS, key)) throw new Error(`Unknown target configuration: ${key}`);
  if (key === 'runnerUser') return ciTargetRunnerUser(environment);
  return requiredTargetValue(CI_CONFIG_KEYS[key], environment);
}

export function ciTargetConfig(environment = process.env) {
  return {
    runnerPrefix: ciTargetConfigValue('runnerPrefix', environment),
    runnerUser: ciTargetRunnerUser(environment),
    suitesLane: ciTargetConfigValue('suitesLane', environment),
  };
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  const [command, key, ...extra] = process.argv.slice(2);
  if (command === '--check-required' && key === undefined && extra.length === 0) {
    const missing = missingRequiredTargetValues(process.env);
    if (missing.length) {
      console.error(`Missing target configuration: ${missing.join(', ')}`);
      process.exitCode = 1;
    } else {
      process.stdout.write('Required target configuration is present\n');
    }
  } else if (command !== '--get' || extra.length || !Object.hasOwn(CI_CONFIG_KEYS, key)) {
    console.error(`Usage: node ci-target-config.mjs --get ${Object.keys(CI_CONFIG_KEYS).join('|')} | --check-required`);
    process.exitCode = 1;
  } else {
    process.stdout.write(`${ciTargetConfigValue(key)}\n`);
  }
}
