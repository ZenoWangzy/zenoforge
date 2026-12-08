import {appendFileSync, existsSync, readFileSync, realpathSync} from 'node:fs';
import {isAbsolute, relative, resolve, sep} from 'node:path';
import {fileURLToPath} from 'node:url';
import {sourceCommentKind, sourceCommentScan} from '../../tools/source-comments.mjs';

const commentRemoval = /\bdelete-comment\b|\bcomment-removal\b|\bcomment-only\b|comment-ratchet\.mjs\s+--proof|\b(?:remove|delete|strip)\b[\s\S]{0,120}\bcomments?\b|\bcomments?\b[\s\S]{0,120}\b(?:remove|delete|strip)\b/i;

function commentTargetCommands(body) {
  const targets = [];
  const rgInvocation = /!\s+rg\b((?:\s+-{1,2}[A-Za-z][A-Za-z0-9-]*)*)\s+'([^'\r\n]+)'\s+((?:engine|tools|cli)\/[A-Za-z0-9_./-]+\.(?:sh|bash|py|mjs|js|ts|cjs))(?=\s|$)/y;
  for (const line of body.split(/\r?\n/)) {
    const judge = line.match(/^\s*Judge:\s*(.*)$/);
    if (!judge) continue;
    let command = judge[1].trim();
    if (!/!\s+rg\b/.test(command)) continue;
    if (command.startsWith('`') && command.endsWith('`')) command = command.slice(1, -1).trim();
    if (command.includes('`')) return null;
    let cursor = 0;
    while (cursor < command.length) {
      while (/\s/.test(command[cursor] ?? '')) cursor++;
      rgInvocation.lastIndex = cursor;
      const match = rgInvocation.exec(command);
      if (!match) return null;
      targets.push({flags: match[1], pattern: match[2], path: match[3]});
      cursor = rgInvocation.lastIndex;
      while (/\s/.test(command[cursor] ?? '')) cursor++;
      if (cursor === command.length) break;
      if (command.slice(cursor, cursor + 2) !== '&&') return null;
      cursor += 2;
      while (/\s/.test(command[cursor] ?? '')) cursor++;
      if (cursor === command.length) return null;
    }
  }
  return targets.length ? targets : null;
}

function parseTargetRanges(value) {
  let path = null;
  const ranges = [];
  for (const reference of value.replace(/\s+and\s+/gi, ',').split(',')) {
    const match = reference.trim().replaceAll('`', '').match(/^((?:engine|tools|cli)\/[A-Za-z0-9_./-]+\.(?:sh|bash|py|mjs|js|ts|cjs))?:([1-9][0-9]*)(?:-([1-9][0-9]*))?$/);
    if (!match) return null;
    path ??= match[1];
    if (!path || (match[1] && match[1] !== path)) return null;
    const start = Number(match[2]);
    const end = Number(match[3] ?? match[2]);
    if (end < start) return null;
    ranges.push({start, end});
  }
  return ranges.length ? {path, ranges} : null;
}

function commentTargetEntries(body) {
  const entries = [];
  let inSection = false;
  let unresolved = false;
  for (const [index, line] of body.split(/\r?\n/).entries()) {
    if (/^## Comment targets?\s*$/i.test(line)) {
      inSection = true;
      continue;
    }
    if (inSection && /^##\s/.test(line)) break;
    if (!inSection || !line.trim()) continue;
    const bullet = line.match(/^(\s*-\s+)(.*)$/);
    if (!bullet) continue;
    const descriptionAt = bullet[2].search(/\s+—\s+/);
    const targetText = (descriptionAt < 0 ? bullet[2] : bullet[2].slice(0, descriptionAt)).trim();
    const description = descriptionAt < 0 ? '' : bullet[2].slice(descriptionAt);
    const parsed = parseTargetRanges(targetText);
    if (!parsed) {
      unresolved = true;
      continue;
    }
    entries.push({index, prefix: bullet[1], description, usesBackticks: targetText.startsWith('`'), ...parsed});
  }
  return entries.length && !unresolved ? entries : null;
}

function targetLinesForEntry(entry, scanned) {
  const lines = [];
  for (const {start, end} of entry.ranges) {
    if (end > scanned.lines.length) return null;
    for (let line = start; line <= end; line++) lines.push(line);
  }
  return [...new Set(lines)];
}

function retainNonHeredocTargets(repository, entries, scans) {
  const retainedEntries = [];
  const targetLines = [];
  let unresolved = false;
  for (const entry of entries) {
    const scanned = scanTargetFile(repository, entry.path, scans);
    const lines = scanned && targetLinesForEntry(entry, scanned);
    if (!scanned || !lines) {
      unresolved = true;
      retainedEntries.push({...entry, retainedLines: null});
      continue;
    }
    const retainedLines = lines.filter((line) => !scanned.heredocLines.has(line));
    retainedEntries.push({...entry, lines, retainedLines});
    targetLines.push(...retainedLines.map((line) => ({path: entry.path, line})));
  }
  return {entries: retainedEntries, targetLines, unresolved};
}

function formatLineRanges(lines) {
  const ranges = [];
  for (const line of [...new Set(lines)].sort((a, b) => a - b)) {
    const last = ranges.at(-1);
    if (last && line === last[1] + 1) last[1] = line;
    else ranges.push([line, line]);
  }
  return ranges.map(([start, end]) => start === end ? `${start}` : `${start}-${end}`);
}

function bodyWithoutHeredocTargets(body, entries) {
  const byIndex = new Map(entries.map((entry) => [entry.index, entry]));
  return body.split(/\r?\n/).flatMap((line, index) => {
    const entry = byIndex.get(index);
    if (!entry) return [line];
    if (entry.retainedLines === null) return [line];
    if (!entry.retainedLines.length) return [];
    if (entry.retainedLines.length === entry.lines.length) return [line];
    const [first, ...rest] = formatLineRanges(entry.retainedLines);
    const target = `${entry.path}:${first}${rest.map((range) => `, :${range}`).join('')}`;
    return [`${entry.prefix}${entry.usesBackticks ? `\`${target}\`` : target}${entry.description}`];
  }).join('\n');
}

function lineMatcher({flags, pattern}) {
  const options = flags.trim().split(/\s+/).filter(Boolean);
  const longFlags = new Set(['--fixed-strings', '--quiet', '--line-number']);
  const shortFlags = options.filter((option) => option.startsWith('-') && !option.startsWith('--'))
    .flatMap((option) => [...option.slice(1)]);
  const invalidOption = options.some((option) => {
    if (option.startsWith('--')) return !longFlags.has(option);
    return !option.startsWith('-') || option.length === 1 || [...option.slice(1)].some((flag) => !'Fqn'.includes(flag));
  });
  if (invalidOption) return null;
  if (!shortFlags.includes('F') && !options.includes('--fixed-strings')) return null;
  return (line) => line.includes(pattern);
}

function scanTargetFile(repository, path, scans) {
  const kind = sourceCommentKind(path);
  if (!kind || isAbsolute(path) || path.split(/[\\/]/).includes('..')) return null;
  try {
    const file = realpathSync(resolve(repository, path));
    const filePath = relative(repository, file);
    if (filePath === '..' || filePath.startsWith(`..${sep}`) || isAbsolute(filePath)) return null;
    const cacheKey = `${kind}:${file}`;
    if (!scans.has(cacheKey)) {
      const source = readFileSync(file, 'utf8');
      scans.set(cacheKey, {kind, lines: source.split(/\r?\n/), ...sourceCommentScan(kind, source)});
    }
    return scans.get(cacheKey);
  } catch {
    return null;
  }
}

function targetLinesAreData(repository, targets, targetLines, scans) {
  const files = new Map();
  for (const target of targets) {
    const matcher = lineMatcher(target);
    if (!matcher) return null;
    const scanned = files.get(target.path) ?? scanTargetFile(repository, target.path, scans);
    if (!scanned) return null;
    files.set(target.path, scanned);
    const named = targetLines.filter(({path}) => path === target.path);
    if (named.filter(({line}) => matcher(scanned.lines[line - 1] ?? '')).length !== 1) return null;
  }

  for (const {path, line} of targetLines) {
    const scanned = files.get(path) ?? scanTargetFile(repository, path, scans);
    if (!scanned) return null;
    files.set(path, scanned);
    const lineText = scanned.lines[line - 1] ?? '';
    const matchers = targets.filter((target) => target.path === path)
      .map(lineMatcher)
      .filter((matcher) => matcher?.(lineText));
    if (matchers.length !== 1) return null;
    const [matcher] = matchers;
    const isComment = !scanned.heredocLines.has(line) && scanned.comments.some(({line: commentLine, text}) =>
      text.split(/\r\n?|\n/).some((commentText, offset) => {
        if (commentLine + offset !== line) return false;
        const sourceText = scanned.kind === 'sh' ? `#${commentText}` : commentText;
        return matcher(sourceText);
      }));
    if (isComment) return false;
  }
  return true;
}

function skipCommentRemovalProposal(title, reason) {
  const message = `supply-cut-runner: skipped comment proposal ${JSON.stringify(title)} ${reason}`;
  const logPath = process.env.ZF_SUPPLY_CUT_LOG;
  if (logPath) appendFileSync(logPath, `${message}\n`);
  console.error(message);
  return false;
}

export function filterCommentRemovalTickets(root, tickets) {
  const repository = realpathSync(root);
  const scans = new Map();
  const filtered = [];
  for (const ticket of tickets) {
    const {title, body} = ticket;
    if (!commentRemoval.test(`${title}\n${body}`)) {
      filtered.push(ticket);
      continue;
    }
    const entries = commentTargetEntries(body);
    if (!entries) {
      filtered.push(ticket);
      continue;
    }
    const retained = retainNonHeredocTargets(repository, entries, scans);
    if (!retained.targetLines.length && !retained.unresolved) {
      skipCommentRemovalProposal(title, 'because every named target line is inside a heredoc body');
      continue;
    }
    const filteredBody = bodyWithoutHeredocTargets(body, retained.entries);
    const filteredTicket = filteredBody === body ? ticket : {...ticket, body: filteredBody};
    const targets = commentTargetCommands(filteredBody);
    if (retained.unresolved || !targets || !retained.targetLines.length || targetLinesAreData(repository, targets, retained.targetLines, scans) !== true) {
      filtered.push(filteredTicket);
      continue;
    }
    skipCommentRemovalProposal(title, 'because every named target line is excluded by the source-comment scanner');
  }
  return filtered;
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  try {
    const root = process.argv[2];
    if (!root) throw new Error('repository root is required');
    const plan = JSON.parse(readFileSync(0, 'utf8'));
    const tickets = filterCommentRemovalTickets(root, plan.tickets);
    process.stdout.write(`${JSON.stringify({...plan, tickets})}\n`);
  } catch (error) {
    console.error(`supply-cut-runner: comment target scan failed: ${error.message}`);
    process.exitCode = 2;
  }
}
