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

function targetIsCounted(repository, target, scans) {
  const kind = sourceCommentKind(target.path);
  if (!kind || isAbsolute(target.path) || target.path.split(/[\\/]/).includes('..')) return false;
  const matcher = lineMatcher(target);
  if (!matcher) return false;
  let file;
  try {
    file = realpathSync(resolve(repository, target.path));
  } catch (error) {
    if (error.code === 'ENOENT') return false;
    throw error;
  }
  const filePath = relative(repository, file);
  if (filePath === '..' || filePath.startsWith(`..${sep}`) || isAbsolute(filePath)) return false;
  if (!scans.has(file)) {
    const source = readFileSync(file, 'utf8');
    const lines = source.split(/\r?\n/);
    const comments = ratchetComments(kind, source);
    scans.set(file, {lines, comments});
  }
  const {lines, comments} = scans.get(file);
  const commentLines = new Set(comments.filter((comment) => {
    const text = kind === 'sh' ? `#${comment.text}` : comment.text;
    return matcher(text);
  }).map(({line}) => line));
  const matchingLines = lines.flatMap((line, index) => matcher(line) ? [index + 1] : []);
  return matchingLines.length > 0 && matchingLines.every((line) => commentLines.has(line));
}

export function filterCommentRemovalTickets(root, tickets) {
  const repository = realpathSync(root);
  const scans = new Map();
  return tickets.filter(({title, body}) => {
    if (!commentRemoval.test(`${title}\n${body}`)) return true;
    const targets = commentTargetCommands(body);
    return targets !== null && targets.every((target) => targetIsCounted(repository, target, scans));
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
