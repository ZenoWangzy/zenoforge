#!/usr/bin/env node

import { realpathSync } from 'node:fs';
import { createReadStream, existsSync } from 'node:fs';
import { mkdir, readFile, readdir, rename, stat, unlink, writeFile } from 'node:fs/promises';
import { createInterface } from 'node:readline';
import { homedir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { zfConfigFile, zfEnv, zfIncidentGuards } from '../pack-dir.mjs';
import { readIncidentGuards } from '../incident-guards.mjs';

const REGISTRY_PATH = 'state/incident-guards.json';
// Guard targets resolve against --repo, then the engine build, and then the target repo.
const PACK_ROOT = process.env.ZF_PACK_REL
  ? path.resolve(process.env.ZF_PACK_ROOT || path.join(path.dirname(fileURLToPath(import.meta.url)), '..', '..'))
  : null;
const HISTORY_PREFIX = 'rulings-progress-';

function parseArgs(args) {
  const options = {};
  for (let index = 0; index < args.length; index += 2) {
    const option = args[index];
    const value = args[index + 1];
    if (!['--repo', '--history-dir', '--target-repo', '--output'].includes(option) || !value || options[option]) {
      throw new Error('usage: incident-guard-audit.mjs --repo <path> --history-dir <path> [--target-repo <dir>] [--output <path>]');
    }
    options[option] = value;
  }
  if (!options['--repo'] || !options['--history-dir']) {
    throw new Error('usage: incident-guard-audit.mjs --repo <path> --history-dir <path> [--target-repo <dir>] [--output <path>]');
  }
  return options;
}

function resolveRepoPath(raw, repo) {
  if (typeof raw !== 'string' || /\s/.test(raw)) return null;
  let value = raw.trim().replace(/^['"]|['"]$/g, '')
    .replaceAll('${REPO_DIR}', repo).replaceAll('$REPO_DIR', repo).replaceAll('${repo}', repo);
  if (path.isAbsolute(value)) {
    const relative = path.relative(repo, value);
    if (relative === '..' || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) return null;
    value = relative;
  }
  value = value.replaceAll('\\', '/').replace(/^\.\//, '');
  if (!value || value.startsWith('-') || /^[<>]/.test(value) || /[*?\[\]]/.test(value) || /^\$/.test(value)) return null;
  const absolute = path.resolve(repo, value);
  if (absolute !== repo && !absolute.startsWith(`${repo}${path.sep}`)) return null;
  if (PACK_ROOT && !existsSync(absolute)) {
    // Pipeline files can be in the engine build rather than the product repo.
    const built = path.resolve(PACK_ROOT, value);
    if (built.startsWith(`${PACK_ROOT}${path.sep}`) && existsSync(built)) return { absolute: built, relative: value };
  }
  return { absolute, relative: path.relative(repo, absolute).split(path.sep).join('/') };
}

function shellSegments(source) {
  const segments = [];
  let start = 0;
  let quote = '';
  let escaped = false;
  for (let index = 0; index < source.length; index += 1) {
    const char = source[index];
    if (escaped) { escaped = false; continue; }
    if (char === '\\' && quote !== "'") { escaped = true; continue; }
    if (quote) {
      if (char === quote) quote = '';
      continue;
    }
    if (char === "'" || char === '"') { quote = char; continue; }
    if (char === ';' || char === '\n' || char === '|' || char === '&') {
      const segment = source.slice(start, index).trim();
      if (segment) segments.push(segment);
      if ((char === '|' || char === '&') && source[index + 1] === char) index += 1;
      start = index + 1;
    }
  }
  const tail = source.slice(start).trim();
  if (tail) segments.push(tail);
  return segments;
}

function shellWords(source) {
  const words = [];
  let word = '';
  let quote = '';
  let escaped = false;
  const flush = () => { if (word) words.push(word); word = ''; };
  for (const char of source) {
    if (escaped) { word += char; escaped = false; continue; }
    if (char === '\\' && quote !== "'") { escaped = true; continue; }
    if (quote) {
      if (char === quote) quote = '';
      else word += char;
      continue;
    }
    if (char === "'" || char === '"') { quote = char; continue; }
    if (/\s/.test(char)) { flush(); continue; }
    word += char;
  }
  if (escaped) word += '\\';
  flush();
  return words;
}

function shellSourceWithoutCommentsAndHeredocs(source) {
  const clean = source.split('');
  const heredocs = [];
  let quote = '';
  let escaped = false;
  let wordStart = true;
  const blank = (start, end) => {
    for (let index = start; index < end; index += 1) {
      if (clean[index] !== '\n' && clean[index] !== '\r') clean[index] = ' ';
    }
  };
  for (let index = 0; index < source.length;) {
    const char = source[index];
    if (escaped) {
      escaped = false;
      if (char === '\n') {
        clean[index - 1] = ' ';
        clean[index] = ' ';
        wordStart = true;
      } else {
        wordStart = false;
      }
      index += 1;
      continue;
    }
    if (char === '\\' && quote !== "'") {
      escaped = true;
      index += 1;
      continue;
    }
    if (quote) {
      if (char === quote) quote = '';
      index += 1;
      continue;
    }
    if (char === "'" || char === '"') {
      quote = char;
      wordStart = false;
      index += 1;
      continue;
    }
    if (char === '#' && wordStart) {
      const end = source.indexOf('\n', index);
      const commentEnd = end < 0 ? source.length : end;
      blank(index, commentEnd);
      index = commentEnd;
      continue;
    }
    if (char === '<' && source[index - 1] !== '<' && source[index + 1] === '<' && source[index + 2] !== '<') {
      let cursor = index + 2;
      const stripTabs = source[cursor] === '-';
      if (stripTabs) cursor += 1;
      while (source[cursor] === ' ' || source[cursor] === '\t') cursor += 1;
      let delimiter = '';
      let delimiterQuote = '';
      let delimiterEscaped = false;
      for (; cursor < source.length; cursor += 1) {
        const next = source[cursor];
        if (delimiterEscaped) {
          delimiter += next;
          delimiterEscaped = false;
          continue;
        }
        if (next === '\\' && delimiterQuote !== "'") {
          delimiterEscaped = true;
          continue;
        }
        if (delimiterQuote) {
          if (next === delimiterQuote) delimiterQuote = '';
          else delimiter += next;
          continue;
        }
        if (next === "'" || next === '"') {
          delimiterQuote = next;
          continue;
        }
        if (/\s/.test(next) || ';|&'.includes(next)) break;
        delimiter += next;
      }
      if (delimiter) heredocs.push({ delimiter, stripTabs });
      wordStart = false;
      index = cursor;
      continue;
    }
    if (char === '\n' && heredocs.length) {
      let cursor = index + 1;
      for (const { delimiter, stripTabs } of heredocs) {
        while (cursor < source.length) {
          const end = source.indexOf('\n', cursor);
          const lineEnd = end < 0 ? source.length : end;
          const line = source.slice(cursor, lineEnd);
          const compared = stripTabs ? line.replace(/^\t+/, '') : line;
          const terminator = compared.endsWith('\r') ? compared.slice(0, -1) : compared;
          blank(cursor, lineEnd);
          cursor = end < 0 ? source.length : end + 1;
          if (terminator === delimiter) break;
        }
      }
      heredocs.length = 0;
      index = cursor;
      wordStart = true;
      continue;
    }
    if (/\s/.test(char) || ';|&()'.includes(char)) wordStart = true;
    else wordStart = false;
    index += 1;
  }
  return clean.join('');
}

function fixedGrepArgs(args, repo) {
  const targets = [];
  let fixed = false;
  let pattern;
  let patternIndex = -1;
  for (let index = 0; index < args.length; index += 1) {
    const arg = args[index];
    if (arg === '--') {
      pattern = args[index + 1];
      patternIndex = index + 1;
      break;
    }
    if (arg === '-e' || arg === '--regexp') {
      pattern = args[index + 1];
      patternIndex = index + 1;
      break;
    }
    if (arg.startsWith('-')) {
      fixed ||= arg === '--fixed-strings' || arg.slice(1).includes('F');
      continue;
    }
    pattern = arg;
    patternIndex = index;
    break;
  }
  if (!fixed || patternIndex < 0 || typeof pattern !== 'string' || pattern.length === 0 || pattern.length > 120 || pattern.includes('\n')) return targets;
  const file = args.slice(patternIndex + 1).find((arg) => resolveRepoPath(arg, repo));
  const resolved = file && resolveRepoPath(file, repo);
  if (resolved) targets.push({ path: resolved, symbol: pattern });
  return targets;
}

function fixedGrepTargets(source, repo) {
  const targets = [];
  for (const segment of shellSegments(source)) {
    const words = shellWords(segment);
    const grepIndex = words.findIndex((word) => path.basename(word) === 'grep');
    if (grepIndex < 0 || words.slice(0, grepIndex).includes('!')) continue;
    targets.push(...fixedGrepArgs(words.slice(grepIndex + 1), repo));
  }
  return targets;
}

function fixedGrepArgv(command, repo) {
  return path.basename(String(command[0] ?? '')) === 'grep'
    ? fixedGrepArgs(command.slice(1), repo)
    : [];
}

function explicitFileChecks(source) {
  const targets = [];
  for (const segment of shellSegments(source)) {
    const words = shellWords(segment);
    for (let index = 0; index < words.length; index += 1) {
      if (words[index] !== 'test' && words[index] !== '[' && words[index] !== '[[') continue;
      let flagIndex = index + 1;
      if (words[flagIndex] === '!') continue;
      if (['-f', '-e', '-r', '-s'].includes(words[flagIndex]) && words[flagIndex + 1]) {
        targets.push(words[flagIndex + 1]);
      }
    }
  }
  return targets;
}

function executableFiles(command) {
  const targets = [];
  if (typeof command[0] === 'string' && command[0].includes('/') && !command[0].includes('node_modules/')) {
    targets.push(command[0]);
  }
  for (let index = 0; index < command.length - 1; index += 1) {
    if (!['bash', 'sh', 'node', 'python', 'python2', 'python3', 'ruby'].includes(command[index])) continue;
    const next = command[index + 1];
    if (next && !next.startsWith('-')) targets.push(next);
    if (command[index + 1] === '--test' && command[index + 2]) targets.push(command[index + 2]);
  }
  return targets;
}

function shellScript(command, repo) {
  const shellIndex = command.findIndex((part) => part === 'bash' || part === 'sh');
  if (shellIndex < 0 || command[shellIndex + 1] !== '-c' || !command[shellIndex + 2]) return null;
  let source = command[shellIndex + 2];
  const repositoryArgument = command.slice(shellIndex + 4).find((part) =>
    part === '${REPO_DIR}' || part === '$REPO_DIR' || part === repo);
  if (repositoryArgument) {
    const positional = command.indexOf(repositoryArgument, shellIndex + 3) - shellIndex - 3;
    const variables = [...source.matchAll(/\b([A-Za-z_]\w*)\s*=\s*["']?\$(\d+)["']?/g)]
      .filter(([, , index]) => Number(index) === positional)
      .map(([, name]) => name);
    for (const name of variables) source = source.replace(new RegExp(`\\$${name}\\b`, 'g'), repositoryArgument);
    source = source.replace(new RegExp(`\\$${positional}\\b`, 'g'), repositoryArgument);
  }
  return source;
}

function guardTargets(guard, repo) {
  const targets = new Map();
  const addFile = (raw) => {
    const resolved = resolveRepoPath(raw, repo);
    if (resolved) targets.set(`file:${resolved.relative}`, { kind: 'file', target: resolved.relative, absolute: resolved.absolute });
  };
  for (const check of guard.machine_checks ?? []) {
    addFile(check.test_file);
    for (const command of [check.command, check.per_tick_command ?? []]) {
      if (!Array.isArray(command)) continue;
      const script = shellScript(command, repo);
      const isDirectFileCheck = command[0] === 'test' || command[0] === '[' || command[0] === '[[';
      if (script !== null) {
        const source = shellSourceWithoutCommentsAndHeredocs(script);
        for (const target of explicitFileChecks(source)) addFile(target);
        for (const { path: resolved, symbol } of fixedGrepTargets(source, repo)) {
          const key = `symbol:${resolved.relative}#${symbol}`;
          targets.set(key, { kind: 'symbol', target: `${resolved.relative}#${symbol}`, absolute: resolved.absolute, symbol });
        }
      } else if (isDirectFileCheck) {
        for (const target of explicitFileChecks(command.join(' '))) addFile(target);
      }
      for (const target of executableFiles(command)) addFile(target);
      for (const { path: resolved, symbol } of fixedGrepArgv(command, repo)) {
        const key = `symbol:${resolved.relative}#${symbol}`;
        targets.set(key, { kind: 'symbol', target: `${resolved.relative}#${symbol}`, absolute: resolved.absolute, symbol });
      }
    }
  }
  return [...targets.values()];
}

async function readHostOpsManifest(targetRepo) {
  if (!targetRepo) return null;
  const configPath = zfConfigFile('build.json', targetRepo);
  if (!configPath) return null;
  const config = JSON.parse(await readFile(configPath, 'utf8'));
  const configuredPath = config.incident_guard_host_ops_manifest;
  if (typeof configuredPath !== 'string' || !configuredPath.trim()) return null;

  const setting = configuredPath.trim().replace(/^~(?=$|[\\/])/, homedir());
  const manifestPath = path.isAbsolute(setting) ? setting : path.resolve(targetRepo, setting);
  // A host without host-ops (CI, another machine) audits without the fallback instead of failing.
  const contents = await readFile(manifestPath, 'utf8').catch((error) => {
    if (error.code === 'ENOENT') return null;
    throw error;
  });
  if (contents === null) return null;
  const entries = new Set(contents.split(/\r?\n/).slice(1)
    .map((line) => line.split('\t', 1)[0])
    .filter(Boolean));
  return { root: path.dirname(manifestPath), entries };
}

function normalizedCommand(command) {
  return Array.isArray(command) ? command.map((part) => String(part)
    .replaceAll('${REPO_DIR}', '$REPO_DIR').replace(/\s+/g, ' ').trim()) : [];
}

function checkSignature(guard) {
  return (guard.machine_checks ?? []).map((check) => JSON.stringify([
    normalizedCommand(check.command),
    normalizedCommand(check.per_tick_command ?? []),
    check.expected ?? '',
    check.test_file ? normalizedCommand([check.test_file]) : '',
  ])).sort().join('\n');
}

function semanticText(guard) {
  return [guard.class, guard.what_happened]
    .filter(Boolean).join(' ').toLocaleLowerCase().replace(/[^\p{L}\p{N}]+/gu, ' ').trim();
}

function trigrams(value) {
  const compact = `  ${value}  `;
  const result = new Set();
  for (let index = 0; index <= compact.length - 3; index += 1) result.add(compact.slice(index, index + 3));
  return result;
}

function textSimilarity(left, right) {
  const a = trigrams(left);
  const b = trigrams(right);
  let shared = 0;
  for (const value of a) if (b.has(value)) shared += 1;
  return shared / (a.size + b.size - shared || 1);
}

function duplicateGroups(incidents) {
  const guards = incidents.filter((guard) => guard.machine_checks?.length).map((guard) => ({
    guard,
    description: semanticText(guard),
    signature: checkSignature(guard),
  }));
  if (guards.length < 2) return [];
  const parent = guards.map((_, index) => index);
  const root = (index) => parent[index] === index ? index : (parent[index] = root(parent[index]));
  for (let left = 0; left < guards.length; left += 1) {
    for (let right = left + 1; right < guards.length; right += 1) {
      if (textSimilarity(guards[left].description, guards[right].description) >= 0.86) {
        parent[root(right)] = root(left);
      }
    }
  }
  const connected = new Map();
  for (let index = 0; index < guards.length; index += 1) {
    const key = root(index);
    const group = connected.get(key) ?? [];
    group.push(guards[index]);
    connected.set(key, group);
  }
  const results = [];
  for (const group of connected.values()) {
    if (group.length < 2) continue;
    const exactGroups = new Map();
    for (const item of group) {
      const key = JSON.stringify([item.description, item.signature]);
      const exact = exactGroups.get(key) ?? [];
      exact.push(item);
      exactGroups.set(key, exact);
    }
    for (const exact of exactGroups.values()) {
      if (exact.length < 2) continue;
      results.push({ kind: 'exact', guards: exact.map(({ guard }) => guard.id).sort() });
    }
    if (exactGroups.size > 1) {
      results.push({ kind: 'near', guards: group.map(({ guard }) => guard.id).sort() });
    }
  }
  return results.sort((left, right) => left.guards[0].localeCompare(right.guards[0]));
}

async function readGuardHistory(historyDir) {
  let entries;
  try {
    entries = await readdir(historyDir, { withFileTypes: true });
  } catch (error) {
    if (error.code === 'ENOENT') return {
      files: 0, inProgressFiles: 0, firstFile: null, lastFile: null,
      inProgressLogs: [], observations: 0, checked: 0, drifted: 0, errors: 0, results: new Map(),
    };
    throw error;
  }
  const candidates = entries.filter((entry) => entry.isFile() && entry.name.startsWith(HISTORY_PREFIX))
    .map((entry) => entry.name).sort();
  const files = [];
  let inProgressFiles = 0;
  const inProgressLogs = [];
  for (const file of candidates) {
    const match = /^rulings-progress-(\d{8})T(\d{6})\d+-(\d+)\.log$/.exec(file);
    if (match) {
      const startedAt = Date.parse(`${match[1].slice(0, 4)}-${match[1].slice(4, 6)}-${match[1].slice(6)}T${match[2].slice(0, 2)}:${match[2].slice(2, 4)}:${match[2].slice(4)}Z`);
      const age = Date.now() - startedAt;
      // ponytail: 15m window avoids PID-reuse false positives; widen only if rulings checks can outlast it.
      if (age >= -5 * 60_000 && age <= 15 * 60_000) {
        try {
          process.kill(Number(match[3]), 0);
          inProgressFiles += 1;
          inProgressLogs.push(file);
          continue;
        } catch (error) {
          if (error.code === 'EPERM') {
            inProgressFiles += 1;
            inProgressLogs.push(file);
            continue;
          }
          if (error.code !== 'ESRCH') throw error;
        }
      }
    }
    files.push(file);
  }
  const results = new Map();
  let observations = 0;
  let checked = 0;
  let drifted = 0;
  let errors = 0;
  for (const file of files) {
    const lines = createInterface({ input: createReadStream(path.join(historyDir, file)), crlfDelay: Infinity });
    let lineNumber = 0;
    for await (const line of lines) {
      lineNumber += 1;
      const match = /^([A-Za-z][A-Za-z0-9_-]*)\s+incident-guard:([A-Za-z0-9._-]+)(?:\s|$)/.exec(line);
      if (!match) continue;
      const [, status, id] = match;
      const result = results.get(id) ?? { checked: 0, drifted: 0, errors: 0, latest: null };
      if (status === 'CHECKED') result.checked += 1;
      else if (status === 'DRIFT') result.drifted += 1;
      else result.errors += 1;
      if (status === 'CHECKED') checked += 1;
      else if (status === 'DRIFT') drifted += 1;
      else errors += 1;
      result.latest = { status, file, line: lineNumber };
      results.set(id, result);
      observations += 1;
    }
  }
  return {
    files: files.length, inProgressFiles, firstFile: files[0] ?? null, lastFile: files.at(-1) ?? null,
    inProgressLogs, observations, checked, drifted, errors, results,
  };
}

export async function auditIncidentGuards(repoInput, historyDirInput, targetRepoInput = zfEnv('REPO_DIR')) {
  const repo = path.resolve(repoInput);
  const historyDir = path.resolve(historyDirInput);
  const targetRepo = targetRepoInput ? path.resolve(targetRepoInput) : null;
  const registry = zfIncidentGuards(repo) ?? readIncidentGuards(
    path.join(PACK_ROOT ?? repo, `${process.env.ZF_PACK_REL || 'engine'}/${REGISTRY_PATH}`),
  );
  if (!Array.isArray(registry.incidents)) throw new Error(`invalid incident guard registry: ${REGISTRY_PATH}`);
  const incidents = registry.incidents;
  const history = await readGuardHistory(historyDir);
  const neverDrifted = incidents.filter((guard) => {
    const result = history.results.get(guard.id);
    return result && result.checked > 0 && result.drifted === 0 && result.errors === 0;
  }).map((guard) => guard.id).sort();
  const guardObservations = incidents.map((guard) => {
    const result = history.results.get(guard.id);
    const latest = result?.latest;
    const latestLog = history.lastFile ?? history.inProgressLogs.at(-1) ?? null;
    const state = !history.files && !history.inProgressFiles ? 'log-missing'
      : !latest || ['NOT_STARTED', 'NOT-STARTED', 'SKIPPED'].includes(latest.status) ? 'not-started'
        : latest.status === 'CHECKED' ? 'passed' : 'failed';
    return {
      id: guard.id,
      state,
      raw_status: latest?.status ?? null,
      evidence: latest
        ? { log: path.join(historyDir, latest.file), line: latest.line }
        : { log: latestLog ? path.join(historyDir, latestLog) : null, line: null },
    };
  });

  const missingByGuard = new Map();
  const hostOpsManifest = await readHostOpsManifest(targetRepo);
  const markMissing = (id, target) => {
    const items = missingByGuard.get(id) ?? [];
    items.push(target);
    missingByGuard.set(id, items);
  };
  const targetIsFile = async (absolute) => {
    try {
      return (await stat(absolute)).isFile();
    } catch (error) {
      if (error.code === 'ENOENT' || error.code === 'ENOTDIR') return false;
      throw error;
    }
  };
  const existingTargetFile = async (target) => {
    if (await targetIsFile(target.absolute)) return target.absolute;
    // The build root links ops to the target's scripts/ops, so ${REPO_DIR}/ops/... targets live only in the target repo root, while ${REPO_DIR}/engine/... targets live only in the build root.
    const relativeTarget = target.kind === 'symbol' ? target.target.split('#', 1)[0] : target.target;
    const targetRepoPath = targetRepo && path.resolve(targetRepo, relativeTarget);
    if (targetRepoPath && await targetIsFile(targetRepoPath)) return targetRepoPath;
    if (!hostOpsManifest || !relativeTarget.startsWith('engine/')) return null;
    const hostOpsRelative = `scripts/agent/${relativeTarget.slice('engine/'.length)}`;
    if (!hostOpsManifest.entries.has(hostOpsRelative)) return null;
    const hostOpsPath = path.resolve(hostOpsManifest.root, hostOpsRelative);
    const manifestRelative = path.relative(hostOpsManifest.root, hostOpsPath);
    if (manifestRelative === '..' || manifestRelative.startsWith(`..${path.sep}`) || path.isAbsolute(manifestRelative)) return null;
    return await targetIsFile(hostOpsPath) ? hostOpsPath : null;
  };
  for (const guard of incidents) {
    for (const target of guardTargets(guard, repo)) {
      const absolute = await existingTargetFile(target);
      if (target.kind === 'file') {
        if (!absolute) {
          markMissing(guard.id, { kind: 'file', target: target.target });
        }
      } else {
        if (!absolute) {
          markMissing(guard.id, { kind: 'file', target: target.target.split('#', 1)[0] });
          continue;
        }
        const contents = await readFile(absolute, 'utf8');
        if (!contents.includes(target.symbol)) {
          markMissing(guard.id, { kind: 'symbol', target: target.target });
        }
      }
    }
  }
  const missingTargets = [...missingByGuard].map(([id, targets]) => ({
    id,
    targets: [...new Map(targets.map((target) => [`${target.kind}:${target.target}`, target])).values()]
      .sort((left, right) => left.target.localeCompare(right.target)),
  })).sort((left, right) => left.id.localeCompare(right.id));
  return {
    generatedAt: new Date().toISOString(),
    history: {
      files: history.files,
      inProgressFiles: history.inProgressFiles,
      firstFile: history.firstFile,
      lastFile: history.lastFile,
      observations: history.observations,
      checked: history.checked,
      drifted: history.drifted,
      errors: history.errors,
    },
    guardObservations,
    neverDrifted,
    missingTargets,
    nearDuplicates: duplicateGroups(incidents),
  };
}

async function main(args) {
  const options = parseArgs(args);
  const audit = await auditIncidentGuards(
    options['--repo'], options['--history-dir'], options['--target-repo'],
  );
  const output = `${JSON.stringify(audit, null, 2)}\n`;
  if (options['--output']) {
    const outputPath = path.resolve(options['--output']);
    await mkdir(path.dirname(outputPath), { recursive: true });
    const temporaryPath = `${outputPath}.${process.pid}.tmp`;
    try {
      await writeFile(temporaryPath, output, { mode: 0o600 });
      await rename(temporaryPath, outputPath);
    } catch (error) {
      await unlink(temporaryPath).catch(() => {});
      throw error;
    }
  }
  process.stdout.write(output);
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  main(process.argv.slice(2)).catch((error) => {
    process.stderr.write(`incident-guard-audit: ${error.message}\n`);
    process.exitCode = 1;
  });
}
