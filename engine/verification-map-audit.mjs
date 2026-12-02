#!/usr/bin/env node
import { realpathSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { zfConfigJson } from './pack-dir.mjs';
import { buildVerificationPlan, catalogFeatureMap, DEFAULT_MAP, DEFAULT_ROOT, loadFeatureMap } from './verification-plan.mjs';

const SCRIPT_PATH = fileURLToPath(import.meta.url);
// Extra path prefixes the target config (or, during migration, the pack) counts as user
// surface: state/user-surface-paths.json ({ prefixes: [...] }); none without either.
const PACK_SURFACE_PREFIXES = zfConfigJson('state/user-surface-paths.json')?.prefixes ?? [];

function sortedUnique(values) {
  return [...new Set(values)].sort();
}

function duplicateValues(values) {
  const counts = new Map();
  for (const value of values) {
    if (typeof value !== 'string' || value.length === 0) continue;
    counts.set(value, (counts.get(value) ?? 0) + 1);
  }
  return [...counts.entries()]
    .filter(([, count]) => count > 1)
    .map(([value]) => value)
    .sort();
}

function readMapDocument(root, mapPath) {
  return JSON.parse(readFileSync(path.resolve(root, mapPath), 'utf8'));
}

function readRawFeatures(root, mapPath) {
  try {
    const document = readMapDocument(root, mapPath);
    return Array.isArray(document?.features) ? document.features : [];
  } catch {
    return [];
  }
}

function featureSelectors(feature) {
  const selectors = [];
  const add = (value) => {
    if (Array.isArray(value)) selectors.push(...value.filter((item) => typeof item === 'string' && item.length > 0));
    else if (typeof value === 'string' && value.length > 0) selectors.push(value);
  };
  add(feature?.path_prefixes);
  add(feature?.selectors);
  add(feature?.selector);
  add(feature?.verification?.paths);
  add(feature?.verification?.selectors);
  add(feature?.verification?.selector);
  return selectors;
}

function uniqueFeatureDefinitions(map) {
  const seen = new Set();
  return map.features.filter((feature) => {
    if (seen.has(feature.id)) return false;
    seen.add(feature.id);
    return true;
  });
}

function gitChangedPaths(root, base, head) {
  if (!base || !head) return [];
  const output = execFileSync('git', ['diff', '--name-only', `${base}...${head}`], {
    cwd: root,
    encoding: 'utf8',
    maxBuffer: 8 * 1024 * 1024,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  return output.split(/\r?\n/).filter(Boolean);
}

function isCandidateUserSurface(file) {
  if (/\.(test|spec)\.[^.]+$/.test(file) || /(^|\/)tests?\//.test(file)) return false;
  if (file.startsWith('scripts/e2e/')) return true;
  if (PACK_SURFACE_PREFIXES.some((prefix) => file.startsWith(prefix))) return true;
  return /^packages\/[^/]+\/src\//.test(file);
}

function readStateEvidence(stateDir, featureIds = new Set()) {
  const result = {
    state_files: 0,
    planned: 0,
    available: 0,
    unavailable: 0,
    with_unmapped_paths: 0,
    feature_counts: {},
  };
  const unmappedFeatures = new Set();
  if (!stateDir || !existsSync(stateDir)) return { result, unmappedFeatures };
  for (const name of readdirSync(stateDir).filter((item) => item.endsWith('.json'))) {
    result.state_files += 1;
    let state;
    try {
      state = JSON.parse(readFileSync(path.join(stateDir, name), 'utf8'));
    } catch {
      continue;
    }
    const plan = state?.run?.evidence?.verification_plan;
    if (!plan || typeof plan !== 'object') continue;
    result.planned += 1;
    if (plan.status === 'available') result.available += 1;
    else if (plan.status === 'unavailable') result.unavailable += 1;
    if (Array.isArray(plan.unmapped_paths) && plan.unmapped_paths.length > 0) result.with_unmapped_paths += 1;
    for (const feature of Array.isArray(plan.matched_features) ? plan.matched_features : []) {
      result.feature_counts[feature] = (result.feature_counts[feature] ?? 0) + 1;
      if (typeof feature === 'string' && !featureIds.has(feature)) unmappedFeatures.add(feature);
    }
  }
  return { result, unmappedFeatures };
}

export function buildMaintenanceReport({
  root = DEFAULT_ROOT,
  mapPath = DEFAULT_MAP,
  changedPaths = [],
  stateDir = '',
} = {}) {
  const rawFeatures = readRawFeatures(root, mapPath);
  const duplicateFeatures = duplicateValues(rawFeatures.map((feature) => feature?.id));
  let map;
  try {
    map = loadFeatureMap(root, mapPath);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    if (duplicateFeatures.length === 0 || !/duplicate feature id:/.test(message)) throw error;
    const document = readMapDocument(root, mapPath);
    map = mapPath === DEFAULT_MAP ? catalogFeatureMap(document) : document;
  }
  const planningMap = duplicateFeatures.length > 0
    ? { ...map, features: uniqueFeatureDefinitions(map) }
    : map;
  const plan = buildVerificationPlan(planningMap, { root, changedPaths });
  const candidates = changedPaths.filter(isCandidateUserSurface);
  const candidatePlan = buildVerificationPlan(planningMap, { root, changedPaths: candidates });
  const mappedCandidates = candidates.filter((item) => !candidatePlan.unmapped_paths.includes(item));
  const featureIds = new Set(map.features.map((feature) => feature.id));
  const stateEvidence = readStateEvidence(stateDir, featureIds);
  const selectors = (rawFeatures.length > 0 ? rawFeatures : map.features).flatMap(featureSelectors);
  return {
    map_version: map.version,
    feature_count: map.features.length,
    changed_path_count: changedPaths.length,
    candidate_user_surface_paths: candidates.length,
    mapped_user_surface_paths: mappedCandidates.length,
    mapping_coverage_ratio: candidates.length === 0 ? null : mappedCandidates.length / candidates.length,
    mapped_features: plan.matched_features,
    unmapped_candidate_paths: candidatePlan.unmapped_paths,
    state_evidence: stateEvidence.result,
    diagnostics: {
      duplicate_features: duplicateFeatures,
      duplicate_selectors: duplicateValues(selectors),
      unmapped_features: sortedUnique([...stateEvidence.unmappedFeatures]),
    },
  };
}

function parseArgs(argv) {
  const result = { root: DEFAULT_ROOT, mapPath: DEFAULT_MAP, changedPaths: [] };
  for (let i = 0; i < argv.length; i += 1) {
    const token = argv[i];
    const next = () => {
      const value = argv[++i];
      if (!value) throw new Error(`missing value for ${token}`);
      return value;
    };
    if (token === '--root') result.root = path.resolve(next());
    else if (token === '--map') result.mapPath = next();
    else if (token === '--base') result.base = next();
    else if (token === '--head') result.head = next();
    else if (token === '--changed-path') result.changedPaths.push(next());
    else if (token === '--state-dir') result.stateDir = path.resolve(next());
    else throw new Error(`unknown argument: ${token}`);
  }
  return result;
}

export function runCli(argv = process.argv.slice(2)) {
  const args = parseArgs(argv);
  const changedPaths = args.changedPaths.length > 0
    ? args.changedPaths
    : gitChangedPaths(args.root, args.base, args.head);
  const report = buildMaintenanceReport({
    root: args.root,
    mapPath: args.mapPath,
    changedPaths,
    stateDir: args.stateDir,
  });
  process.stdout.write(`${JSON.stringify(report)}\n`);
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  try {
    runCli();
  } catch (error) {
    console.error(`verification-map-audit: ${error instanceof Error ? error.message : String(error)}`);
    process.exit(1);
  }
}
