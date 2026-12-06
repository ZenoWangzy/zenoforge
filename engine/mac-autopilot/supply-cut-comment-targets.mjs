import {readFileSync, realpathSync} from 'node:fs';
import {isAbsolute, relative, resolve, sep} from 'node:path';
import {fileURLToPath} from 'node:url';
import {ratchetComments, sourceCommentKind} from '../../tools/source-comments.mjs';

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

function commentTargetLines(body) {
  const lines = [];
  let inSection = false;
  for (const line of body.split(/\r?\n/)) {
    if (/^## Comment targets\s*$/i.test(line)) {
      inSection = true;
      continue;
    }
    if (inSection && /^##\s/.test(line)) break;
    if (!inSection || !line.trim()) continue;
    const target = line.match(/^\s*-\s+`((?:engine|tools|cli)\/[A-Za-z0-9_./-]+\.(?:sh|bash|py|mjs|js|ts|cjs)):([1-9][0-9]*)`\s*$/);
    if (!target) return null;
    lines.push({path: target[1], line: Number(target[2])});
  }
  return lines.length ? lines : null;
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
  let file;
  try {
    file = realpathSync(resolve(repository, path));
  } catch (error) {
    if (error.code === 'ENOENT') return null;
    throw error;
  }
  const filePath = relative(repository, file);
  if (filePath === '..' || filePath.startsWith(`..${sep}`) || isAbsolute(filePath)) return null;
  if (!scans.has(file)) {
    const source = readFileSync(file, 'utf8');
    scans.set(file, {kind, lines: source.split(/\r?\n/), comments: ratchetComments(kind, source)});
  }
  return scans.get(file);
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
    if (!named.some(({line}) => matcher(scanned.lines[line - 1] ?? ''))) return null;
  }

  const commentLinesByPath = new Map();
  for (const {path, line} of targetLines) {
    const scanned = files.get(path) ?? scanTargetFile(repository, path, scans);
    if (!scanned) return null;
    files.set(path, scanned);
    const matchers = targets.filter((target) => target.path === path).map(lineMatcher);
    if (!matchers.length || !matchers.some((matcher) => matcher?.(scanned.lines[line - 1] ?? ''))) return null;
    if (!commentLinesByPath.has(path)) {
      commentLinesByPath.set(path, new Set(scanned.comments.filter(({text}) => {
        const commentText = scanned.kind === 'sh' ? `#${text}` : text;
        return matchers.some((matcher) => matcher?.(commentText));
      }).map(({line: commentLine}) => commentLine)));
    }
  }
  return targetLines.every(({path, line}) => !commentLinesByPath.get(path).has(line));
}

export function filterCommentRemovalTickets(root, tickets) {
  const repository = realpathSync(root);
  const scans = new Map();
  return tickets.filter(({title, body}) => {
    if (!commentRemoval.test(`${title}\n${body}`)) return true;
    const targets = commentTargetCommands(body);
    const targetLines = commentTargetLines(body);
    if (!targets || !targetLines || targetLinesAreData(repository, targets, targetLines, scans) !== true) return true;
    console.error(`supply-cut-runner: skipped comment proposal ${JSON.stringify(title)} because every named target line is excluded by the source-comment scanner`);
    return false;
  });
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const root = process.argv[2];
    if (!root) throw new Error('repository root is required');
    const plan = JSON.parse(readFileSync(0, 'utf8'));
    const tickets = filterCommentRemovalTickets(root, plan.tickets);
    const skipped = plan.tickets.length - tickets.length;
    if (skipped) console.error(`supply-cut-runner: skipped ${skipped} comment proposal(s) with missing or uncounted target lines`);
    process.stdout.write(`${JSON.stringify({...plan, tickets})}\n`);
  } catch (error) {
    console.error(`supply-cut-runner: comment target scan failed: ${error.message}`);
    process.exitCode = 2;
  }
}
