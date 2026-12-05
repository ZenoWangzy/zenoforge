import { realpathSync, existsSync } from 'node:fs';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { validateReservedRunners } from './ci-reserved-runners.mjs';
import { ciTargetConfig } from './ci-target-config.mjs';

function indentation(line) {
  return line.match(/^\s*/)[0].length;
}

function withoutYamlComment(value) {
  let quote;
  for (let index = 0; index < value.length; index += 1) {
    const character = value[index];
    if (quote) {
      if (quote === '"' && character === '\\') {
        index += 1;
      } else if (character === quote) {
        if (quote === "'" && value[index + 1] === quote) index += 1;
        else quote = undefined;
      }
    } else if (character === '"' || character === "'") {
      quote = character;
    } else if (character === '#' && (index === 0 || /\s/.test(value[index - 1]))) {
      return value.slice(0, index).trimEnd();
    }
  }
  return value.trimEnd();
}

export function workflowSelectors(source) {
  const jobs = {};
  const lines = source.split(/\r?\n/);
  let jobsIndent;
  let job;
  let jobIndent;
  let jobFieldsIndent;
  for (const [index, line] of lines.entries()) {
    const indent = indentation(line);
    if (/^\s*jobs:[ \t]*(?:#.*)?$/.test(line) && (jobsIndent === undefined || indent <= jobsIndent)) {
      jobsIndent = indent;
      job = undefined;
      jobIndent = undefined;
      jobFieldsIndent = undefined;
      continue;
    }
    if (jobsIndent === undefined) continue;
    if (!line.trim() || line.trimStart().startsWith('#')) continue;
    if (indent <= jobsIndent) {
      jobsIndent = undefined;
      job = undefined;
      jobIndent = undefined;
      jobFieldsIndent = undefined;
      continue;
    }
    const entry = line.match(/^\s*([A-Za-z_][A-Za-z0-9_-]*):[ \t]*(?:#.*)?$/);
    if (entry && (jobIndent === undefined || indent <= jobIndent)) {
      job = entry[1];
      jobIndent = indent;
      jobFieldsIndent = undefined;
      continue;
    }
    if (job && indent > jobIndent && jobFieldsIndent === undefined) jobFieldsIndent = indent;
    const match = line.match(/^(\s*)runs-on:[ \t]*(.*)$/);
    if (!match) continue;
    assert.ok(indent === jobFieldsIndent && job, `line ${index + 1}: runs-on has no named job`);
    const selector = withoutYamlComment(match[2]).trim();
    const labels = selector
      ? selector.startsWith('[') && selector.endsWith(']')
        ? inlineSelectorLabels(selector, job)
        : [scalarSelector(selector, job)]
      : blockSelectorLabels(lines, index + 1, indent, job);
    jobs[job] = { 'runs-on': labels };
  }
  return { jobs };
}

function scalarSelector(value, job) {
  const selector = value.trim();
  assert.ok(selector, `${job}: unsupported runs-on selector`);
  if (selector.startsWith('[') || selector.endsWith(']')) {
    assert.fail(`${job}: unsupported runs-on selector`);
  }
  if (selector.startsWith('"') || selector.startsWith("'")) {
    assert.ok(selector.endsWith(selector[0]), `${job}: unsupported runs-on selector`);
    const label = selector.slice(1, -1);
    assert.ok(label, `${job}: unsupported runs-on selector`);
    return label;
  }
  assert.ok(!selector.endsWith('"') && !selector.endsWith("'"), `${job}: unsupported runs-on selector`);
  return selector;
}

function inlineSelectorLabels(selector, job) {
  const labels = [];
  const content = selector.slice(1, -1);
  const token = /\s*(?:"([^"]*)"|'([^']*)'|([^,'"\s][^,]*?))\s*(?:,|$)/gy;
  while (token.lastIndex < content.length) {
    const value = token.exec(content);
    assert.ok(value, `${job}: unsupported runs-on labels`);
    labels.push(value[1] ?? value[2] ?? value[3]);
  }
  assert.ok(labels.length, `${job}: unsupported runs-on labels`);
  return labels;
}

function blockSelectorLabels(lines, start, indent, job) {
  const labels = [];
  for (const line of lines.slice(start)) {
    if (!line.trim() || line.trimStart().startsWith('#')) continue;
    const lineIndent = indentation(line);
    const item = line.match(/^\s*-\s*(.+?)\s*$/);
    if (lineIndent < indent || (lineIndent === indent && !item)) break;
    assert.ok(item, `${job}: unsupported runs-on selector`);
    labels.push(scalarSelector(withoutYamlComment(item[1]), job));
  }
  assert.ok(labels.length, `${job}: unsupported runs-on selector`);
  return labels;
}

export function validateRunnerLanes(runners, workflows, priorityPr = '', targetConfig = ciTargetConfig()) {
  const { runnerPrefix, suitesLane } = targetConfig;
  validateReservedRunners(runners, runnerPrefix);
  const minimums = { [`${runnerPrefix}-main`]: 5, [`${runnerPrefix}-postsubmit`]: 1, [`${runnerPrefix}-light`]: 4, [`${runnerPrefix}-priority`]: 1, [suitesLane]: 3 };
  const escapeRegex = value => value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const laneLabel = new RegExp(`\\b(?:${escapeRegex(runnerPrefix)}(?:-[a-z0-9-]+)?|${escapeRegex(suitesLane)})\\b`, 'g');
  const counts = [];
  for (const workflow of workflows) {
    for (const [job, config] of Object.entries(workflow.jobs ?? {})) {
      const selector = config['runs-on'];
      const labels = Array.isArray(selector) ? selector : [selector];
      assert.ok(labels.every(label => typeof label === 'string'), `${job}: unresolved runs-on`);
      const fixed = labels.filter(label => !label.startsWith('${{'));
      const alternatives = labels.flatMap(label => label.match(laneLabel) ?? []);
      assert.ok(!labels.some(label => label.startsWith('${{')) || alternatives.length, `${job}: unresolved runs-on`);
      for (const lane of new Set(alternatives.filter(label => label !== `${runnerPrefix}-testcontainers`))) {
        if (lane === `${runnerPrefix}-priority` && !priorityPr) continue;
        const required = [...new Set([...fixed, lane])];
        const online = runners.filter(runner => runner.status === 'online' &&
          required.every(label => runner.labels.some(actual => actual.name === label))).length;
        const minimum = minimums[lane] ?? 2;
        assert.ok(online >= minimum, `${job}/${lane}: need ${minimum} online runners, found ${online} (labels: ${required.join(',')})`);
        counts.push({ job, lane, minimum, online, source: lane === suitesLane ? 'CI_SUITES_LANE' : 'CI_RUNNER_PREFIX' });
      }
    }
  }
  return counts;
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  const inventory = JSON.parse(readFileSync(0, 'utf8'));
  const directory = fileURLToPath(new URL('../.github/workflows/', import.meta.url));
  const workflows = readdirSync(directory).filter(file => /\.ya?ml$/.test(file))
    .map(file => workflowSelectors(readFileSync(`${directory}/${file}`, 'utf8')));
  console.log(JSON.stringify(validateRunnerLanes(inventory.runners, workflows, process.env.CI_PRIORITY_PR)));
}
