import { existsSync, readFileSync, realpathSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const SHA_PATTERN = /^[0-9a-f]{40}(?:[0-9a-f]{24})?$/i;
const PATH_PATTERN = /^[^/][^\0]*$/;
const FAILURE_CONCLUSIONS = new Set(['failure', 'failed', 'fail', 'red', 'error', 'timed_out', 'timeout']);
const PASS_CONCLUSIONS = new Set(['success', 'passed', 'pass', 'green', 'ok']);

function requireSha(value, label) {
  if (!SHA_PATTERN.test(String(value ?? ''))) throw new TypeError(`${label} must be a 40 or 64 character SHA`);
  return String(value).toLowerCase();
}

function pathValue(value, label) {
  if (typeof value !== 'string' || !PATH_PATTERN.test(value) || value.split('/').includes('..')) {
    throw new TypeError(`${label} must be a repository-relative path`);
  }
  return value;
}

function pathList(value, label) {
  if (!Array.isArray(value)) throw new TypeError(`${label} must be an array`);
  return [...new Set(value.map((item) => pathValue(item, label)))].sort();
}

function optionalNumber(value, label) {
  if (value === undefined || value === null || value === '') return undefined;
  const number = Number(value);
  if (!Number.isSafeInteger(number) || number < 1) throw new TypeError(`${label} must be a positive integer`);
  return number;
}

function optionalTimestamp(value, label) {
  if (value === undefined || value === null || value === '') return undefined;
  if (typeof value !== 'string' || !Number.isFinite(Date.parse(value))) throw new TypeError(`${label} must be an ISO timestamp`);
  return value;
}

export function recordFocusedSelection({ sha, changedPaths, selectedTests, pr, prNumber, baseSha, recordedAt } = {}) {
  const record = {
    sha: requireSha(sha, 'sha'),
    changed_paths: pathList(changedPaths ?? [], 'changed paths'),
    selected_tests: pathList(selectedTests ?? [], 'selected tests'),
  };
  const number = optionalNumber(pr ?? prNumber, 'pr');
  const base = baseSha === undefined ? undefined : requireSha(baseSha, 'base_sha');
  const at = optionalTimestamp(recordedAt, 'recorded_at');
  if (number !== undefined) record.pr = number;
  if (base !== undefined) record.base_sha = base;
  if (at !== undefined) record.recorded_at = at;
  return record;
}

export function learnSelectionEscapes({ changedPaths, selectedTests, failingTests } = {}, mapping = {}) {
  const changed = pathList(changedPaths ?? [], 'changed paths');
  const selected = new Set(pathList(selectedTests ?? [], 'selected tests'));
  const added = [];
  for (const test of pathList(failingTests ?? [], 'failing tests')) {
    if (selected.has(test)) continue;
    for (const path of changed) {
      const tests = Array.isArray(mapping[path]) ? mapping[path] : [];
      if (tests.includes(test)) continue;
      mapping[path] = [...tests, test];
      added.push([path, test]);
    }
  }
  return added;
}

function property(row, ...names) {
  for (const name of names) if (row && row[name] !== undefined) return row[name];
  return undefined;
}

function prNumber(row) {
  return property(row, 'number', 'pr', 'pr_number');
}

function selectionForPr(selections, pr) {
  const number = prNumber(pr);
  const headSha = property(pr, 'head_sha', 'headSha', 'sha');
  const mergeSha = property(pr, 'merge_sha', 'mergeSha');
  return selections.find((selection) => (
    number !== undefined && String(property(selection, 'pr', 'pr_number')) === String(number)
  ) || (
    headSha && String(selection.sha).toLowerCase() === String(headSha).toLowerCase()
  ) || (
    mergeSha && String(selection.sha).toLowerCase() === String(mergeSha).toLowerCase()
  ));
}

function parseTimestamp(value) {
  const parsed = Date.parse(value ?? '');
  return Number.isFinite(parsed) ? parsed : null;
}

function mergedPrsInWindow(input, selections) {
  const supplied = Array.isArray(input.merged_prs) ? input.merged_prs : [];
  const rows = supplied.length > 0 ? supplied : selections.map((selection) => ({
    number: property(selection, 'pr', 'pr_number'),
    head_sha: selection.sha,
    merged_at: selection.merged_at,
  }));
  const since = parseTimestamp(input.last_green_at ?? input.lastGreenAt);
  return rows.filter((row) => {
    const at = parseTimestamp(property(row, 'merged_at', 'mergedAt'));
    return since === null || at === null || at > since;
  });
}

function rerunFailed(failure) {
  const rerun = property(failure, 'rerun_conclusion', 'rerun_status');
  const nested = failure?.rerun && typeof failure.rerun === 'object' ? property(failure.rerun, 'conclusion', 'status') : undefined;
  const value = rerun ?? nested ?? (typeof failure?.rerun === 'string' || typeof failure?.rerun === 'boolean' ? failure.rerun : undefined);
  if (value === true) return true;
  if (value === false || value === undefined || value === null) return failure.confirmed_failure === true || failure.rerun_failed === true;
  return FAILURE_CONCLUSIONS.has(String(value).toLowerCase());
}

function rerunPassed(failure) {
  const rerun = property(failure, 'rerun_conclusion', 'rerun_status');
  const nested = failure?.rerun && typeof failure.rerun === 'object' ? property(failure.rerun, 'conclusion', 'status') : undefined;
  const value = rerun ?? nested ?? (typeof failure?.rerun === 'string' || typeof failure?.rerun === 'boolean' ? failure.rerun : undefined);
  return value === false || PASS_CONCLUSIONS.has(String(value ?? '').toLowerCase());
}

function failureTest(failure) {
  const test = property(failure, 'test', 'failing_test', 'failingTest', 'suite');
  return typeof test === 'string' && test.length > 0 ? test : undefined;
}

function normalizedFailures(input) {
  const rows = Array.isArray(input.failures) ? input.failures : [];
  const seen = new Set();
  const result = [];
  for (const failure of rows) {
    const test = failureTest(failure);
    if (!test || rerunPassed(failure) || !rerunFailed(failure)) continue;
    const key = [property(failure, 'pr', 'pr_number') ?? '', property(failure, 'main_sha', 'mainSha', 'sha') ?? '', test].join('\0');
    if (seen.has(key)) continue;
    seen.add(key);
    result.push({ ...failure, test });
  }
  return result;
}

function candidatePrs(failure, prs) {
  const number = property(failure, 'pr', 'pr_number');
  if (number !== undefined) return prs.filter((pr) => String(prNumber(pr)) === String(number));
  const sha = property(failure, 'main_sha', 'mainSha');
  if (sha) {
    const matches = prs.filter((pr) => [property(pr, 'merge_sha', 'mergeSha'), property(pr, 'head_sha', 'headSha'), property(pr, 'sha')]
      .filter(Boolean).some((value) => String(value).toLowerCase() === String(sha).toLowerCase()));
    if (matches.length > 0) return matches;
  }
  return prs;
}

function relatedTestsFor(relatedTests, source) {
  if (!relatedTests) return [];
  if (relatedTests instanceof Map) return Array.isArray(relatedTests.get(source)) ? relatedTests.get(source) : [];
  if (Array.isArray(relatedTests)) {
    const entry = relatedTests.find((row) => property(row, 'source', 'path', 'changed_path') === source);
    return Array.isArray(entry?.tests) ? entry.tests : [];
  }
  return Array.isArray(relatedTests[source]) ? relatedTests[source] : [];
}

function suggestedMappingLine(changedPaths, test, relatedTests, mappings) {
  for (const mapping of Array.isArray(mappings) ? mappings : []) {
    const source = property(mapping, 'source', 'path', 'changed_path');
    if (typeof source !== 'string' || !changedPaths.includes(source)) continue;
    if (typeof mapping.line === 'string' && mapping.line.length > 0) return mapping.line;
  }
  const source = changedPaths[0] ?? 'engine/related-tests.d/focused-selection-misses.json';
  const existing = relatedTestsFor(relatedTests, source).filter((value) => typeof value === 'string');
  const tests = [...new Set([...existing, test])];
  return `  ${JSON.stringify(source)}: [${tests.map((value) => JSON.stringify(value)).join(', ')}]`;
}

function normalizedSelection(selection) {
  return recordFocusedSelection({
    sha: selection?.sha,
    changedPaths: property(selection, 'changed_paths', 'changedPaths') ?? [],
    selectedTests: property(selection, 'selected_tests', 'selectedTests') ?? [],
    pr: property(selection, 'pr', 'pr_number'),
    baseSha: property(selection, 'base_sha', 'baseSha'),
    recordedAt: property(selection, 'recorded_at', 'recordedAt'),
  });
}

export function focusedSelectionMisses(input = {}) {
  const selections = (Array.isArray(input.selections) ? input.selections : []).map(normalizedSelection);
  const prs = mergedPrsInWindow(input, selections);
  const failures = normalizedFailures(input);
  const misses = [];
  const seen = new Set();
  for (const failure of failures) {
    for (const pr of candidatePrs(failure, prs)) {
      const selection = selectionForPr(selections, pr);
      if (!selection || selection.selected_tests.includes(failure.test)) continue;
      const number = prNumber(pr) ?? property(selection, 'pr', 'pr_number');
      const key = [number ?? '', property(failure, 'main_sha', 'mainSha', 'sha') ?? '', failure.test].join('\0');
      if (seen.has(key)) continue;
      seen.add(key);
      misses.push({
        pr: number,
        sha: selection.sha,
        main_sha: property(failure, 'main_sha', 'mainSha'),
        test: failure.test,
        changed_paths: selection.changed_paths,
        mapping_file: input.mapping_file ?? input.related_tests_file ?? 'engine/related-tests.d/focused-selection-misses.json',
        suggested_mapping_line: suggestedMappingLine(
          selection.changed_paths,
          failure.test,
          input.related_tests ?? input.relatedTests,
          input.mappings,
        ),
      });
    }
  }
  return misses;
}

export function focusedSelectionMissReport(input = {}) {
  const selections = (Array.isArray(input.selections) ? input.selections : []).map(normalizedSelection);
  const prs = mergedPrsInWindow(input, selections);
  const failures = normalizedFailures(input);
  const misses = focusedSelectionMisses(input);
  const missKeys = new Set(misses.map((miss) => [miss.pr, miss.main_sha ?? '', miss.test].join('\0')));
  const perPr = prs.map((pr) => {
    const number = prNumber(pr);
    const relevant = failures.filter((failure) => candidatePrs(failure, [pr]).length > 0);
    const missCount = relevant.filter((failure) => missKeys.has([
      number ?? property(selectionForPr(selections, pr), 'pr', 'pr_number') ?? '',
      property(failure, 'main_sha', 'mainSha', 'sha') ?? '',
      failure.test,
    ].join('\0'))).length;
    return {
      pr: number,
      merged_at: property(pr, 'merged_at', 'mergedAt'),
      failure_count: relevant.length,
      miss_count: missCount,
      miss_rate: relevant.length === 0 ? 0 : missCount / relevant.length,
    };
  });
  return {
    last_green_at: input.last_green_at ?? input.lastGreenAt,
    failure_count: failures.length,
    miss_count: misses.length,
    miss_rate: failures.length === 0 ? 0 : misses.length / failures.length,
    per_pr: perPr,
    misses,
  };
}

function lines(value) {
  return String(value ?? '').split(/\r?\n/).filter(Boolean);
}

function argumentValue(args, name) {
  const index = args.indexOf(name);
  return index < 0 ? undefined : args[index + 1];
}

function readInput(file) {
  return file === '-' || !file ? JSON.parse(readFileSync(0, 'utf8')) : JSON.parse(readFileSync(file, 'utf8'));
}

function usage() {
  return 'Usage: node engine/focused-selection-misses.mjs --record --sha SHA --changed-paths PATHS --selected-tests TESTS [--pr N] [--base-sha SHA] [--recorded-at ISO] | --report FILE | --learn --mapping FILE --changed-paths PATHS --selected-tests TESTS --failing-tests TESTS';
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  try {
    const args = process.argv.slice(2);
    if (args[0] === '--record') {
      const record = recordFocusedSelection({
        sha: argumentValue(args, '--sha'),
        changedPaths: lines(argumentValue(args, '--changed-paths')),
        selectedTests: lines(argumentValue(args, '--selected-tests')),
        pr: argumentValue(args, '--pr'),
        baseSha: argumentValue(args, '--base-sha'),
        recordedAt: argumentValue(args, '--recorded-at'),
      });
      process.stdout.write(`${JSON.stringify(record)}\n`);
    } else if (args[0] === '--learn') {
      const file = argumentValue(args, '--mapping');
      if (!file) throw new Error(usage());
      const mapping = existsSync(file) ? JSON.parse(readFileSync(file, 'utf8')) : {};
      const added = learnSelectionEscapes({
        changedPaths: lines(argumentValue(args, '--changed-paths')),
        selectedTests: lines(argumentValue(args, '--selected-tests')),
        failingTests: lines(argumentValue(args, '--failing-tests')),
      }, mapping);
      if (added.length > 0) {
        const sorted = Object.fromEntries(Object.entries(mapping).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)));
        writeFileSync(file, `${JSON.stringify(sorted, null, 2)}\n`);
      }
      process.stdout.write(`${added.length}\n`);
    } else if (args[0] === '--report' || args[0] === '--misses') {
      process.stdout.write(`${JSON.stringify(focusedSelectionMissReport(readInput(args[1] ?? '-')))}\n`);
    } else throw new Error(usage());
  } catch (error) {
    console.error(error instanceof Error ? error.message : String(error));
    process.exitCode = 2;
  }
}
