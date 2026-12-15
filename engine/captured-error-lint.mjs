import { createHash, randomUUID } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';

function parseCachePath(source) {
  const directory = process.env.ZF_CAPTURED_ERROR_CACHE_DIR
    || join(process.env.XDG_CACHE_HOME || join(homedir(), '.cache'), 'zenoforge', 'captured-error-shfmt-v1');
  const digest = createHash('sha256').update(source).digest('hex');
  return join(directory, `${digest}.json`);
}

function readParseCache(file) {
  try {
    const tree = JSON.parse(readFileSync(file, 'utf8'));
    return tree && typeof tree === 'object' && Array.isArray(tree.Stmts) ? tree : null;
  } catch {
    return null;
  }
}

function writeParseCache(file, tree) {
  const temporary = `${file}.${process.pid}.${randomUUID()}.tmp`;
  try {
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(temporary, JSON.stringify(tree), { flag: 'wx' });
    renameSync(temporary, file);
  } catch {
    try { unlinkSync(temporary); } catch {}
  }
}

export function shellPath(file) {
  return /^engine\/(?!vendor\/).*(?:\.(?:sh|bash)|\/[^/.]+)$/.test(file);
}

function walk(node, visit, parents = []) {
  if (Array.isArray(node)) {
    for (const child of node) walk(child, visit, parents);
  } else if (node && typeof node === 'object') {
    visit(node, parents);
    for (const value of Object.values(node)) walk(value, visit, [...parents, node]);
  }
}

function within(node, parent) {
  return node?.Pos && parent?.Pos && node.End && parent.End
    && node.Pos.Offset >= parent.Pos.Offset && node.End.Offset <= parent.End.Offset;
}

function hasReference(node, variable) {
  let found = false;
  walk(node, (item) => { if (item.Type === 'ParamExp' && item.Param?.Value === variable) found = true; });
  return found;
}

function marker(comments) {
  return (comments ?? []).some((comment) => /^\s*error-dropped:\s*\S/.test(comment.Text ?? ''));
}

function branchStatements(clause) {
  return [...(clause?.Then ?? []), { Comments: clause?.ThenLast }];
}

function exitsBeforeLog(statements, variable) {
  for (const statement of statements ?? []) {
    if (logsOnPath([statement], variable)) return false;
    const command = statement.Cmd;
    const name = command?.Args?.[0]?.Parts?.[0]?.Value;
    if (command?.Type === 'CallExpr' && ['return', 'exit', 'break', 'continue'].includes(name)) return true;
    if (command?.Type === 'IfClause'
      && (exitsBeforeLog(branchStatements(command), variable) || exitsBeforeLog(branchStatements(command.Else), variable))) return true;
    if (command?.Type === 'BinaryCmd' && exitsBeforeLog([command.Y], variable)) return true;
    if (command?.Type === 'Block' && exitsBeforeLog(command.Stmts, variable)) return true;
  }
  return false;
}

function logsOnPath(statements, variable) {
  for (const statement of statements ?? []) {
    if (marker(statement.Comments)) return true;
    const command = statement.Cmd;
    if (command?.Type === 'CallExpr') {
      const name = command.Args?.[0]?.Parts?.[0]?.Value;
      const args = command.Args ?? [];
      if (['say', 'log', 'printf'].includes(name)
        && !(name === 'printf' && args[1]?.Parts?.[0]?.Value === '-v')
        && hasReference(args.slice(1), variable)) return true;
      if (['return', 'exit', 'break', 'continue'].includes(name)) return false;
    }
    if (command?.Type === 'BinaryCmd' && logsOnPath([command.X], variable)) return true;
    if (command?.Type === 'Block' && logsOnPath([...(command.Stmts ?? []), { Comments: command.Last }], variable)) return true;
    if (command?.Type === 'IfClause') {
      if (command.Else && logsOnPath(branchStatements(command), variable) && logsOnPath(branchStatements(command.Else), variable)) return true;
      if (exitsBeforeLog(branchStatements(command), variable) || exitsBeforeLog(branchStatements(command.Else), variable)) return false;
    }
    if (marker(statement.Last)) return true;
  }
  return false;
}

function capturesFrom(command, stderrFiles) {
  const assignments = command.Type === 'CallExpr' ? command.Assigns : command.Type === 'DeclClause' ? command.Args : [];
  return (assignments ?? []).filter((assignment) => {
    if (!assignment.Name?.Value || !assignment.Value) return false;
    let captured = false;
    walk(assignment.Value, (node) => {
      if (node.Type !== 'CmdSubst') return;
      walk(node.Stmts, (item) => {
        if (item.Op === '>&' && item.N?.Value === '2' && item.Word?.Parts?.[0]?.Value === '1') captured = true;
        if (item.Type === 'CallExpr' && item.Args?.[0]?.Parts?.[0]?.Value === 'cat') {
          walk(item.Args.slice(1), (part) => {
            if (part.Type === 'ParamExp' && (stderrFiles.has(part.Param?.Value) || /err(?:or)?/i.test(part.Param?.Value ?? ''))) captured = true;
          });
        }
        if (item.Op === '<') {
          let file = false;
          walk(item.Word, (part) => {
            if (part.Type === 'ParamExp' && (stderrFiles.has(part.Param?.Value) || /err(?:or)?/i.test(part.Param?.Value ?? ''))) file = true;
          });
          if (file) captured = true;
        }
      });
    });
    return captured;
  });
}

function stderrFileVariables(tree) {
  const files = new Set();
  walk(tree, (node) => {
    if (!node.Redirs) return;
    const redirectsError = node.Redirs.some((r) => r.N?.Value === '2' && ['>', '>>', '>&'].includes(r.Op));
    if (!redirectsError) return;
    for (const redir of node.Redirs.filter((r) => ['>', '>>'].includes(r.Op))) {
      walk(redir.Word, (part) => { if (part.Type === 'ParamExp') files.add(part.Param?.Value); });
    }
  });
  return files;
}

function statusFailureBranch(clause, source, statusNames) {
  if (!clause.ThenPos) return null;
  const condition = Buffer.from(source).subarray(clause.Pos.Offset, clause.ThenPos?.Offset).toString();
  const compares = (operators) => statusNames.some((name) => new RegExp(`\\b${name}\\b["'}]*\\s*(?:${operators})\\s*["']?0\\b`).test(condition));
  if (compares('==|=|-eq') && clause.Else) {
    let branch = clause.Else;
    while (branch.Else) branch = branch.Else;
    return branchStatements(branch);
  }
  return compares('!=|-ne') ? branchStatements(clause) : null;
}

function parseShell(source) {
  const cacheFile = parseCachePath(source);
  const cached = readParseCache(cacheFile);
  if (cached) return cached;
  const options = { input: source, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 };
  let parsed = spawnSync('shfmt', ['--to-json', '-ln', 'bash'], options);
  if (parsed.error?.code === 'ENOENT') parsed = spawnSync(join(homedir(), '.local', 'bin', 'shfmt'), ['--to-json', '-ln', 'bash'], options);
  if (parsed.error || parsed.status !== 0) throw new Error(`shell parser unavailable or failed: ${parsed.error?.code ?? parsed.stderr.trim()}`);
  const tree = JSON.parse(parsed.stdout);
  writeParseCache(cacheFile, tree);
  return tree;
}

function followingStatements(ancestors, target) {
  for (const ancestor of ancestors) {
    const index = (ancestor.Stmts ?? []).findIndex((stmt) => within(target, stmt));
    if (index >= 0) return ancestor.Stmts.slice(index + 1);
  }
  return [];
}

function shellFailures(source) {
  const tree = parseShell(source);
  const stderrFiles = stderrFileVariables(tree);
  const assignments = [];
  const clauses = [];
  const comments = [];
  const statusWrites = [];
  walk(tree, (node, parents) => {
    if ('Hash' in node) comments.push(node);
    const scope = [...parents].reverse().find((parent) => parent.Type === 'FuncDecl') ?? tree;
    if (node.Type === 'IfClause') clauses.push({ node, scope });
    if (node.Type === 'CallExpr' || node.Type === 'DeclClause') {
      for (const assignment of node.Assigns ?? node.Args ?? []) {
        if (assignment.Name?.Value && hasReference(assignment.Value, '?')) statusWrites.push({ assignment, scope });
      }
      for (const assignment of capturesFrom(node, stderrFiles)) assignments.push({ assignment, parents, scope });
    }
  });
  const failures = [];
  for (const { assignment, parents, scope } of assignments) {
    const name = assignment.Name.Value;
    if (comments.some((comment) => comment.Pos?.Line === assignment.Pos.Line && marker([comment]))) continue;
    const ancestors = [...parents].reverse();
    const statusesBefore = (offset) => statusWrites.filter((entry) => entry.scope === scope && entry.assignment.End.Offset < offset)
      .map((entry) => entry.assignment.Name.Value);
    const condition = ancestors.find((parent) => parent.Type === 'IfClause' && (parent.Cond ?? []).some((stmt) => within(assignment, stmt)));
    let branch;
    let binary;
    if (condition) {
      const stmt = condition.Cond.find((item) => within(assignment, item));
      branch = stmt.Negated ? branchStatements(condition)
        : condition.Else ? branchStatements(condition.Else) : followingStatements(ancestors, condition);
    } else {
      binary = ancestors.find((parent) => parent.Type === 'BinaryCmd' && parent.Op === '||' && within(assignment, parent.X));
      if (binary) branch = [binary.Y];
    }
    if (!branch) {
      const failureBlock = ancestors.find((parent) => (parent.Then ?? []).some((stmt) => within(assignment, stmt))
        && (!parent.Type || (parent.Cond ?? []).some((stmt) => stmt.Negated)
          || statusFailureBranch(parent, source, statusesBefore(parent.Pos.Offset))?.[0] === parent.Then[0]));
      if (failureBlock) branch = [...failureBlock.Then.filter((stmt) => stmt.End.Offset > assignment.End.Offset), { Comments: failureBlock.ThenLast }];
    }
    if (!branch || (binary && !logsOnPath(branch, name) && hasReference(binary.Y, '?'))) {
      const later = clauses.filter((entry) => entry.scope === scope && entry.node.Pos.Offset > assignment.End.Offset)
        .sort((a, b) => a.node.Pos.Offset - b.node.Pos.Offset);
      for (const entry of later) {
        const candidate = statusFailureBranch(entry.node, source, statusesBefore(entry.node.Pos.Offset));
        if (candidate) { branch = candidate; break; }
      }
    }
    if (branch && !logsOnPath(branch, name)) failures.push(assignment.Pos.Line);
  }
  return failures;
}

export function capturedErrorFailures(files, readSource) {
  const failures = [];
  for (const file of files.filter(shellPath)) {
    let source;
    try { source = readSource(file); } catch { continue; }
    if (!/\.(?:sh|bash)$/.test(file) && !/^#![^\n]*\b(?:ba)?sh\b/.test(source)) continue;
    if (!/(?:2\s*>\s*&\s*1|\$\(\s*(?:<|cat\s))/.test(source)) continue;
    for (const line of shellFailures(source)) failures.push(`${file}:${line}`);
  }
  return failures;
}
