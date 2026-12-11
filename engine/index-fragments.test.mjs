import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

import { renderAdrIndex, renderPractices } from '../tools/render-indexes.mjs';

const resolver = fileURLToPath(new URL('./mac-autopilot/scheduler.d/conflict-resolve.sh', import.meta.url));

test('independent ADR, practice, health and size entries merge in either order', (t) => {
  const repo = mkdtempSync(path.join(os.tmpdir(), 'zf-index-fragments-'));
  t.after(() => rmSync(repo, { recursive: true, force: true }));
  const write = (name, content) => {
    const file = path.join(repo, name);
    mkdirSync(path.dirname(file), { recursive: true });
    writeFileSync(file, content);
  };
  const git = (...args) => execFileSync('git', args, { cwd: repo, encoding: 'utf8' }).trim();
  git('init', '-q', '-b', 'main');
  git('config', 'user.name', 'Fixture');
  git('config', 'user.email', 'fixture@example.com');
  write('docs/adr/index.md', '# ADRs\n');
  write('docs/agents/practices.md', '# Practices\n');
  write('engine/mac-autopilot/NODE-HEALTH.md', '# Health\n\n| Node | Metric | Bound |\n|---|---|---|\n');
  write('tools/size-baseline.txt', '');
  write('tools/size-ratchet.sh', readFileSync(new URL('../tools/size-ratchet.sh', import.meta.url)));
  git('add', '.');
  git('commit', '-qm', 'base');
  const base = git('rev-parse', 'HEAD');

  for (const name of ['alpha', 'beta']) {
    git('checkout', '-qb', name, base);
    write(`docs/adr/issue-1980-${name}.md`, `# ${name}\n> **Status:** accepted\n> **Decision:** ${name} decision.\n> **Terms:** ${name}\n`);
    write(`docs/agents/practices.d/${name}.md`, `| ${name} practice | advisory: fixture | [ADR](../../adr/issue-1980-${name}.md) |\n`);
    write('engine/mac-autopilot/NODE-HEALTH.md', `# Health\n\n| Node | Metric | Bound |\n|---|---|---|\n| ${name} | \`${name}.metric\` | 1 |\n`);
    const source = 'x'.repeat(80001);
    write(`engine/${name}.sh`, source);
    write(`tools/size-baseline.d/engine/${name}.sh.txt`, `${Buffer.byteLength(source)}\tengine/${name}.sh\n`);
    git('add', '.');
    git('commit', '-qm', name);
  }
  const beta = git('rev-parse', 'beta');
  const alpha = git('rev-parse', 'alpha');
  for (const [branch, other] of [['alpha', beta], ['beta', alpha]]) {
    git('checkout', '-q', branch);
    assert.throws(() => git('merge', '-q', '--no-edit', '--no-ff', other), { status: 1 });
    assert.equal(git('diff', '--name-only', '--diff-filter=U'), 'engine/mac-autopilot/NODE-HEALTH.md');
    execFileSync('bash', ['-c', 'source "$1"; conflict_resolve_files "$2" "$3"', '-', resolver, repo, 'engine/mac-autopilot/NODE-HEALTH.md']);
    git('commit', '-qm', 'resolve health rows');
    assert.equal(readFileSync(path.join(repo, 'docs/agents/practices.md'), 'utf8'), '# Practices\n');
    const adr = renderAdrIndex(repo);
    const practices = renderPractices(repo);
    const health = readFileSync(path.join(repo, 'engine/mac-autopilot/NODE-HEALTH.md'), 'utf8');
    for (const name of ['alpha', 'beta']) {
      assert.match(adr, new RegExp(`issue-1980-${name}\\.md`));
      assert.match(practices, new RegExp(`\\.\\./adr/issue-1980-${name}\\.md`));
      assert.match(health, new RegExp(`${name}\\.metric`));
    }
    assert.match(execFileSync('bash', ['tools/size-ratchet.sh'], { cwd: repo, encoding: 'utf8' }), /size-ratchet ok/);
  }
});

test('parallel ADR branches regenerate rendered indexes after a conflict', (t) => {
  const repo = mkdtempSync(path.join(os.tmpdir(), 'zf-rendered-index-conflict-'));
  t.after(() => rmSync(repo, { recursive: true, force: true }));
  const write = (name, content) => {
    const file = path.join(repo, name);
    mkdirSync(path.dirname(file), { recursive: true });
    writeFileSync(file, content);
  };
  const git = (...args) => execFileSync('git', args, { cwd: repo, encoding: 'utf8' }).trim();
  const render = (kind) => write(`docs/${kind === 'adr' ? 'adr/index.md' : 'agents/practices.md'}`, execFileSync('node', [`tools/render-indexes.mjs`, kind], { cwd: repo, encoding: 'utf8' }));
  const baseAdr = '# ADRs\n\n| ADR | Decision | Status | Terms |\n|---|---|---|---|\n';
  const basePractices = '# Practices\n';
  write('docs/adr/index.md', baseAdr);
  write('docs/agents/practices.md', basePractices);
  write('tools/render-indexes.mjs', readFileSync(new URL('../tools/render-indexes.mjs', import.meta.url)));
  git('init', '-q', '-b', 'main');
  git('config', 'user.name', 'Fixture');
  git('config', 'user.email', 'fixture@example.com');
  git('add', '.');
  git('commit', '-qm', 'base');
  const base = git('rev-parse', 'HEAD');

  for (const [branch, number] of [['alpha', '0066'], ['beta', '0067']]) {
    git('checkout', '-qb', branch, base);
    const adr = `${number}-issue-2316-${branch}.md`;
    write(`docs/adr/${adr}`, `# ${branch}\n> **Status:** accepted\n> **Decision:** Keep ${branch} entries.\n> **Terms:** ${branch}\n`);
    write(`docs/agents/practices.d/${branch}.md`, `| ${branch} practice | test: engine/index-fragments.test.mjs | [ADR](../../adr/${adr}) |\n`);
    render('adr');
    render('practices');
    git('add', '.');
    git('commit', '-qm', branch);
  }

  git('checkout', '-q', 'alpha');
  assert.throws(() => git('merge', '-q', '--no-edit', '--no-ff', 'beta'), { status: 1 });
  const conflicts = git('diff', '--name-only', '--diff-filter=U').split(/\r?\n/).filter(Boolean);
  assert.deepEqual(conflicts, ['docs/adr/index.md', 'docs/agents/practices.md']);
  execFileSync('bash', ['-c', 'source "$1"; conflict_resolve_files "$2" "$3"', '-', resolver, repo, conflicts.join('\n')]);
  assert.equal(git('diff', '--name-only', '--diff-filter=U'), '');
  git('commit', '-qm', 'regenerate rendered indexes');
  const adrIndex = readFileSync(path.join(repo, 'docs/adr/index.md'), 'utf8');
  const practices = readFileSync(path.join(repo, 'docs/agents/practices.md'), 'utf8');
  for (const [branch, number] of [['alpha', '0066'], ['beta', '0067']]) {
    assert.match(adrIndex, new RegExp(`\\[${number}\\]\\(${number}-issue-2316-${branch}\\.md\\)`));
    assert.match(practices, new RegExp(`\\| ${branch} practice \\|`));
  }
  assert.doesNotMatch(adrIndex, /<<<<<<<|=======|>>>>>>>/);
  assert.doesNotMatch(practices, /<<<<<<<|=======|>>>>>>>/);
});

test('the health resolver refuses conflicting changes to an existing row', (t) => {
  const repo = mkdtempSync(path.join(os.tmpdir(), 'zf-health-conflict-'));
  t.after(() => rmSync(repo, { recursive: true, force: true }));
  const file = path.join(repo, 'engine/mac-autopilot/NODE-HEALTH.md');
  mkdirSync(path.dirname(file), { recursive: true });
  const git = (...args) => execFileSync('git', args, { cwd: repo, encoding: 'utf8' }).trim();
  git('init', '-q', '-b', 'main');
  git('config', 'user.name', 'Fixture');
  git('config', 'user.email', 'fixture@example.com');
  writeFileSync(file, '| node | `node.metric` | 1 |\n');
  git('add', '.');
  git('commit', '-qm', 'base');
  git('checkout', '-qb', 'one');
  writeFileSync(file, '| node | `node.metric` | 2 |\n');
  git('commit', '-qam', 'one');
  git('checkout', '-qb', 'two', 'main');
  writeFileSync(file, '| node | `node.metric` | 3 |\n');
  git('commit', '-qam', 'two');
  assert.throws(() => git('merge', '-q', '--no-edit', '--no-ff', 'one'), { status: 1 });
  assert.throws(() => execFileSync('bash', ['-c', 'source "$1"; conflict_resolve_files "$2" "$3"', '-', resolver, repo, 'engine/mac-autopilot/NODE-HEALTH.md']), { status: 1 });
  assert.equal(git('diff', '--name-only', '--diff-filter=U'), 'engine/mac-autopilot/NODE-HEALTH.md');
  git('merge', '--abort');
  git('checkout', '-qb', 'three', 'main');
  writeFileSync(file, '| node | `node.metric` | 1 |\n| node | `new.metric` | 2 |\n');
  git('commit', '-qam', 'three');
  git('checkout', '-qb', 'four', 'main');
  writeFileSync(file, '| node | `node.metric` | 1 |\n| node | `new.metric` | 3 |\n');
  git('commit', '-qam', 'four');
  assert.throws(() => git('merge', '-q', '--no-edit', '--no-ff', 'three'), { status: 1 });
  assert.throws(() => execFileSync('bash', ['-c', 'source "$1"; conflict_resolve_files "$2" "$3"', '-', resolver, repo, 'engine/mac-autopilot/NODE-HEALTH.md']), { status: 1 });
  assert.equal(git('diff', '--name-only', '--diff-filter=U'), 'engine/mac-autopilot/NODE-HEALTH.md');
});

test('rendering requires ADR metadata and preserves links from practice fragments', (t) => {
  const repo = mkdtempSync(path.join(os.tmpdir(), 'zf-index-render-'));
  t.after(() => rmSync(repo, { recursive: true, force: true }));
  const write = (name, content) => {
    const file = path.join(repo, name);
    mkdirSync(path.dirname(file), { recursive: true });
    writeFileSync(file, content);
  };
  write('docs/adr/index.md', '# ADRs\n');
  write('docs/agents/practices.md', '# Practices\n');
  write('docs/adr/issue-42-example.md', '# Example\n> **Status:** accepted\n> **Decision:** Use a fragment.\n> **Terms:** fragment\n');
  write('docs/agents/practices.d/issue-42.md', '| A practice | advisory: fixture | [ADR](../../adr/issue-42-example.md) |\n');
  assert.match(renderAdrIndex(repo), /\[issue-42-example\]\(issue-42-example\.md\) \| Use a fragment\. \| accepted \| fragment/);
  assert.match(renderPractices(repo), /\[ADR\]\(\.\.\/adr\/issue-42-example\.md\)/);
  write('docs/agents/practices.d/issue-43.md', '| Another practice | advisory: fixture | [ADR](../../adr/issue-42-example.md) |\n');
  assert.match(renderPractices(repo), /issue-42-example\.md\) \|\n\| Another practice/);
  write('docs/adr/issue-42-example.md', '# Missing metadata\n');
  assert.throws(() => renderAdrIndex(repo), /Decision/);
});
