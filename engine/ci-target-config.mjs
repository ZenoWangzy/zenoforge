import { zfEnv } from './pack-dir.mjs';
import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const CI_RUNNER_USER_DEFAULT = 'vecta-ci';
const CI_CONFIG_KEYS = Object.freeze({
  runnerPrefix: 'CI_RUNNER_PREFIX',
  runnerUser: 'CI_RUNNER_USER',
  suitesLane: 'CI_SUITES_LANE',
});
const CI_REQUIRED_CONFIG_KEYS = Object.freeze(['runnerPrefix', 'suitesLane']);
let warnedMissingRunnerUser = false;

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

function unitEnvironment(environmentFiles, environment) {
  const values = { ...environment };
  for (const environmentFile of environmentFiles) {
    try {
      for (const raw of readFileSync(environmentFile, 'utf8').split(/\r?\n/)) {
        let line = raw.trim();
        if (line.startsWith('export ')) line = line.slice('export '.length).trimStart();
        const separator = line.indexOf('=');
        if (!line || line.startsWith('#') || separator < 1) continue;
        const name = line.slice(0, separator).trim();
        if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(name)) continue;
        let value = line.slice(separator + 1).trim();
        if ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'"))) {
          value = value.slice(1, -1);
        }
        values[name] = value;
      }
    } catch (error) {
      if (error?.code !== 'ENOENT') throw error;
    }
  }
  return values;
}

export function ciTargetRunnerUser(environment = process.env) {
  const value = targetConfigValue(CI_CONFIG_KEYS.runnerUser, environment);
  if (typeof value === 'string' && value.length > 0) return value;
  if (!warnedMissingRunnerUser) {
    console.error('Warning: CI_RUNNER_USER is missing from target configuration; using the legacy default.');
    warnedMissingRunnerUser = true;
  }
  return CI_RUNNER_USER_DEFAULT;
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
  if (command === '--check-required') {
    const environmentFiles = [key, ...extra].filter(file => file !== undefined);
    const environment = environmentFiles.length ? unitEnvironment(environmentFiles, process.env) : process.env;
    ciTargetRunnerUser(environment);
    const missing = missingRequiredTargetValues(environment);
    if (missing.length) {
      console.error(`Missing target configuration: ${missing.join(', ')}`);
      process.exitCode = 1;
    } else {
      process.stdout.write('Required target configuration is present\n');
    }
  } else if (command !== '--get' || extra.length || !Object.hasOwn(CI_CONFIG_KEYS, key)) {
    console.error(`Usage: node ci-target-config.mjs --get ${Object.keys(CI_CONFIG_KEYS).join('|')} | --check-required [environment-file ...]`);
    process.exitCode = 1;
  } else {
    process.stdout.write(`${ciTargetConfigValue(key)}\n`);
  }
}
