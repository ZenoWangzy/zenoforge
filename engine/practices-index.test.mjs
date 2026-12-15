import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import {
  existsSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

import { lessonLints } from './lesson-lints.mjs';
import { renderAdrIndex, renderPractices } from '../tools/render-indexes.mjs';

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const indexPath = path.join(repo, 'docs/agents/practices.md');

const ruleRows = (source) => source.split(/\r?\n/)
  .filter((line) => line.startsWith('| ') && !/^\|\s*(Rule|---)/.test(line));
const ruleKeys = (source) => ruleRows(source)
  .map((line) => line.match(/<a name="(rule-[a-z0-9-]+)"><\/a>/)?.[1]);
const indexRuleKeys = (index) => [...index.matchAll(/\]\(\.\.\/enforced-rules\.md#([^)]+)\)/g)]
  .map((match) => match[1]);
const practiceRuleKeys = (source) => [...source.matchAll(/\[(?:current )?register row\]\(\.\.\/enforced-rules\.md#(rule-[^)]+)\)/g)]
  .map((match) => match[1]);
const normalizeRuleText = (value) => value.toLowerCase().replace(/`/g, '').replace(/[^a-z0-9]+/g, ' ').trim();
const ruleMatchesWithoutTextualPrefix = [
  ['bash-double-expanded-array-subscript: Dynamic array references passed to Bash builtins', 'rule-bash-double-expanded-array-subscript'],
  ['A new numbered ADR uses a number absent from origin/main', 'rule-51f21503efd5'],
  ['Every agent stage names its default Matt skill', 'rule-1ea5793b1a3f'],
  ['Every engine PR merge route reaches the same', 'rule-84df4b0de7f9'],
  ['Engine-owned resolved-config changes enter a pin', 'rule-56b1c88bacf5'],
  ['Public text excludes customer names', 'rule-43c12b1274c2'],
  ['A non-test engine file may not add a literal', 'rule-f9ed569fe4b6'],
  ['Fresh-agent missing-doc and missing-guard results', 'rule-dd159b1ac789'],
  ['When origin/main moves, the CI admission station runs git merge-tree', 'rule-3ac8688fef95'],
  ["The merge lane holds an eligible PR while its live Luna run's wrapper", 'rule-d754b4ecb227'],
  ['Decide-only ruling preflight', 'rule-2ae3b6272532'],
  ['The issue loop dispatches bounded concurrent batches', 'rule-e3df5e416a9b'],
  ['A [skip ci] commit is refused by direct-main admission', 'rule-1df9664bd1e9'],
  ['Landing paths enforce prompt template byte budgets', 'rule-083b79ee60b3'],
  ['Retro automated checks need a source-event match and ten silent successful sessions before folding', 'rule-62c3c10610e6'],
  ['Retro automated checks need a source-event match, ten silent successful sessions, and candidate-specific retro', 'rule-26645ce5690a'],
  ['A pipeline unit never changes the protected paths', 'rule-d22e915064e7'],
  ['With ZF_COORD=on, a host may acquire a claim', 'rule-1271d80cfebb'],
  ['With ZF_COORD=on, shared ticket mutations require', 'rule-01f990d767f8'],
  ['With ZF_COORD=on, the unit loop acquires a verified writer claim', 'rule-04f77d839b29'],
  ['Roadmap title matching ignores issue-body text', 'rule-c71f5239d2d6'],
  ['Completed Actions job logs are fetched once', 'rule-bfc54f7571d2'],
  ['New shellcheck, TypeScript, ESLint and Python suppression directives', 'rule-034a54bfff55'],
  ['Advisor and triage batch loops continue after per-ticket failures', 'rule-9d00151c0810'],
  ['Scheduler library EXIT traps chain previous handlers', 'rule-eb05fc17a078'],
  ['Ratchet and lesson-lint refusals state the finding', 'rule-894906b00a5e'],
  ['Scheduler-only calls to engine library functions use a scheduler-preloaded module', 'rule-2903bdee7594'],
  ['Evals never gate a merge, but a regression on a delivered input', 'rule-1d907a97537b'],
  ['Before an engine version becomes live, paired eval compares', 'rule-1e305922bea4'],
  ['A review skips only when every changed path has an escape suite', 'rule-d44336f28bf3'],
  ['A test file may not extract functions by source text ranges', 'rule-ddc7874edf54'],
  ['After a PINNED pass, the configured shared tool clone is fetched', 'rule-7569a3964184'],
  ["An advisor quarantine's grace lift requires a canary provider job", 'rule-c9c7cbea043c'],
  ['A unit in needs-human returns to supervisor-review when its OPEN issue loses needs-info', 'rule-n1718-needs-human-reentry'],
  ['The unit stage table matches its model', 'rule-77f2389af5f2'],
];
const exactPracticeRuleKeys = new Set(['rule-n2136-pin-state-no-vecta-writes']);
const ruleDetails = (source) => ruleRows(source).map((line) => {
  const match = line.match(/<a name="(rule-[a-z0-9-]+)"><\/a>\s*([^|]+)/);
  assert.ok(match, line);
  return { key: match[1], description: match[2].trim() };
});
const expectedRuleKey = (practice, rules, usedOverrides) => {
  const normalizedPractice = normalizeRuleText(practice);
  const overrides = ruleMatchesWithoutTextualPrefix.filter(([prefix]) => normalizedPractice.startsWith(normalizeRuleText(prefix)));
  assert.ok(overrides.length <= 1, practice);
  if (overrides.length === 1) {
    usedOverrides.add(overrides[0][0]);
    return overrides[0][1];
  }
  const matches = rules.filter(({ description }) => normalizeRuleText(description).startsWith(normalizedPractice));
  assert.equal(matches.length, 1, `${practice} must match one enforced rule description`);
  return matches[0].key;
};
const assertRuleLinks = (source, index, requiredKeys = ruleKeys(source)) => {
  const keys = ruleKeys(source);
  const links = indexRuleKeys(index);
  assert.equal(keys.filter(Boolean).length, keys.length);
  assert.equal(new Set(keys).size, keys.length);
  for (const key of requiredKeys) {
    assert.equal(links.filter((link) => link === key).length, 1, key);
  }
  assert.ok(links.every((key) => keys.includes(key)));
};
const assertPracticeRuleLinks = (source, rows) => {
  const rules = ruleDetails(source);
  const linkedRows = rows.filter(([, , reference]) => reference.includes('enforced-rules.md#'));
  const usedOverrides = new Set();
  for (const [practice, , reference] of linkedRows) {
    const keys = practiceRuleKeys(reference);
    assert.ok(keys.length > 0, practice);
    const expected = expectedRuleKey(practice, rules, usedOverrides);
    for (const key of keys) assert.equal(key, expected, practice);
    if (exactPracticeRuleKeys.has(expected)) {
      assert.equal(practice, rules.find(({ key }) => key === expected)?.description, practice);
    }
  }
  assert.equal(usedOverrides.size, ruleMatchesWithoutTextualPrefix.length);
};
const insertBeforeRule = (source, key, row) => {
  const lines = source.split(/\r?\n/);
  const position = lines.findIndex((line) => line.includes(`<a name="${key}"></a>`));
  assert.notEqual(position, -1, key);
  lines.splice(position, 0, row);
  return lines.join('\n');
};
const git = (directory, ...args) => execFileSync('git', ['-C', directory, ...args], { encoding: 'utf8' });

test('the practices index covers its source rules, lints, and links', () => {
  const index = renderPractices(repo);
  const adrIndex = renderAdrIndex(repo);
  const committedIndex = readFileSync(indexPath, 'utf8');
  assert.match(committedIndex, /\[practice fragments\]\(practices\.d\/\)/);
  assert.doesNotMatch(committedIndex, /^## Additional practices$/m);
  const indexDir = path.dirname(indexPath);
  const agentsPath = path.join(repo, 'AGENTS.md');
  const agents = readFileSync(agentsPath, 'utf8');
  const enforcedPath = path.join(repo, 'docs/enforced-rules.md');
  const enforced = readFileSync(enforcedPath, 'utf8');
  const rows = index.split(/\r?\n/)
    .filter((line) => line.startsWith('|') && !/^\|\s*(Practice|---)/.test(line))
    .map((line) => line.split('|').slice(1, -1).map((cell) => cell.trim()));
  const fragmentsDir = path.join(repo, 'docs/agents/practices.d');
  const fragmentFiles = readdirSync(fragmentsDir).filter((file) => file.endsWith('.md') && file !== 'README.md');
  const scheduledFullSuitePractice = readFileSync(path.join(fragmentsDir, 'issue-3848-periodic-main-engine-full-suite.md'), 'utf8');
  assert.match(scheduledFullSuitePractice, /Every six hours, the main schedule runs all eight shards/);
  assert.match(scheduledFullSuitePractice, /scheduled red publishes failed test files and the last-full-green-to-current commit range/);
  const links = [...index.matchAll(/\[[^\]]+\]\(([^)]+)\)/g)].map((match) => match[1]);
  const sourceAnchors = links
    .map((href) => {
      const [file, anchor] = href.split('#');
      if (!file || !anchor) return null;
      return [path.resolve(indexDir, file), anchor];
    })
    .filter(Boolean);
  const sourceCounts = (target) => new Map(sourceAnchors
    .filter(([file]) => file === target)
    .map(([, anchor]) => [anchor, sourceAnchors.filter(([file, sourceAnchor]) => file === target && sourceAnchor === anchor).length]));
  const agentLines = agents.split(/\r?\n/)
    .map((line, index) => [line, index + 1])
    .filter(([line]) => line.startsWith('- ') || /^(?:Goal:|Factory terms are|Work here follows|The skill files|This repository is public|Use `bash tools\/merge-pr\.sh|A merge requires|GitHub issues,|The five canonical role names|Single-context\.|Code and tests enforce)/.test(line))
    .map(([, line]) => line);
  assert.equal((agents.match(/docs\/agents\/practices\.md/g) ?? []).length, 1);
  assert.ok(rows.length > 0);
  assert.ok(rows.every((row) => row.length === 3 && row.every(Boolean)));
  assert.equal(new Set(rows.map(([practice]) => practice)).size, rows.length);
  for (const file of fragmentFiles) {
    const practice = readFileSync(path.join(fragmentsDir, file), 'utf8').match(/^\|\s*([^|]+?)\s*\|/m)?.[1]?.trim();
    assert.ok(practice, file);
    assert.equal(rows.filter(([name]) => name === practice).length, 1, file);
  }
  assert.ok(rows.every(([, enforcement]) => /^(?:advisory|gap):/i.test(enforcement) || /\b(?:test|lint|ratchet|hook|skill|gate):/i.test(enforcement)));
  for (const [practice, enforcement] of rows) {
    const checkPaths = [...enforcement.matchAll(/\b(?:test|lint|ratchet):\s*`([^`]+)`/gi)];
    const hasCheckPath = checkPaths.some(([, file]) => existsSync(path.resolve(repo, file)));
    assert.ok(
      /^advisory:/i.test(enforcement) || hasCheckPath,
      `${practice} must name an existing check path or be marked advisory`,
    );
  }
  assert.ok(rows.every(([, , source]) => source.includes('](')));

  for (const line of agentLines) assert.equal(sourceCounts(agentsPath).get(`L${line}`), 1, `AGENTS.md line ${line}`);
  assertRuleLinks(enforced, index);
  assertPracticeRuleLinks(enforced, rows);

  for (const adr of readdirSync(path.join(repo, 'docs/adr')).filter((file) => file.endsWith('.md') && file !== 'index.md')) {
    assert.match(adr, /^(?:\d{4}-|issue-\d+-)[a-z0-9-]+\.md$/);
    assert.equal(links.filter((href) => path.resolve(indexDir, href.split('#')[0]) === path.join(repo, 'docs/adr', adr)).length, 1, adr);
    assert.equal([...adrIndex.matchAll(/\]\(([^)#]+)(?:#[^)]*)?\)/g)].filter(([, href]) => path.resolve(repo, 'docs/adr', href) === path.join(repo, 'docs/adr', adr)).length, 1, adr);
  }

  const lintSource = readFileSync(path.join(repo, 'engine/lesson-lints.mjs'), 'utf8');
  const identities = new Set([
    ...lessonLints.flatMap(({ lesson, classTag }) => [lesson, classTag]),
    ...[...lintSource.matchAll(/classTag: '([^']+)'/g)].map((match) => match[1]),
    ...[...readFileSync(path.join(repo, 'engine/supervisor-hold-lesson-lint.mjs'), 'utf8').matchAll(/const classTag = '([^']+)'/g)].map((match) => match[1]),
    ...[...readFileSync(path.join(repo, 'lessons/RULES.md'), 'utf8').matchAll(/\*\*(V\d+)\*\*/g)].map((match) => match[1]),
    'V930',
  ]);
  for (const identity of identities) {
    assert.equal(rows.filter((row) => row.join(' ').includes(identity)).length, 1, identity);
  }

  for (const href of links) {
    if (/^(?:https?:|mailto:)/.test(href)) continue;
    const file = href.split('#')[0];
    assert.ok(file && existsSync(path.resolve(indexDir, file)), href);
  }

  for (const [, enforcement] of rows) {
    if (/^gap:/i.test(enforcement)) continue;
    for (const [, file] of enforcement.matchAll(/`([^`]+)`/g)) {
      assert.ok(existsSync(path.resolve(repo, file)), file);
    }
  }

  for (const [practice, enforcement, source] of rows.filter(([, enforcement]) => /\bgap\b/i.test(enforcement))) {
    assert.match(`${enforcement} ${source}`, /https:\/\/github\.com\/ZenoWangzy\/zenoforge\/issues\/\d+/i, practice);
  }
});

test('two independent rule row insertions keep every practices index link valid', () => {
  const index = renderPractices(repo);
  const enforcedPath = path.join(repo, 'docs/enforced-rules.md');
  const enforced = readFileSync(enforcedPath, 'utf8');
  const keys = ruleKeys(enforced);
  const fixture = insertBeforeRule(
    insertBeforeRule(
      enforced,
      keys[10],
      '| <a name="rule-fixture-alpha"></a> Fixture rule alpha | fixture alpha |',
    ),
    keys[50],
    '| <a name="rule-fixture-beta"></a> Fixture rule beta | fixture beta |',
  );

  assert.equal(ruleKeys(fixture).length, keys.length + 2);
  assertRuleLinks(fixture, index, keys);
});

test('an enforced rules union merge drops the base row when a neighboring rule is added', () => {
  const fixture = mkdtempSync(path.join(tmpdir(), 'zf-enforced-rules-merge-'));
  const repoPath = path.join(fixture, 'repo');
  const docsPath = path.join(repoPath, 'docs');
  const rulesPath = path.join(docsPath, 'enforced-rules.md');
  const ruleA = '| <a name="rule-fixture-a"></a> Rule A | fixture |';
  const ruleAprime = '| <a name="rule-fixture-a"></a> Rule A prime | fixture |';
  const ruleB = '| <a name="rule-fixture-b"></a> Rule B | fixture |';
  const before = '| <a name="rule-fixture-before"></a> Before | fixture |';
  const after = '| <a name="rule-fixture-after"></a> After | fixture |';
  const source = (rule) => [
    '| Rule | Enforcer |',
    '| --- | --- |',
    before,
    rule,
    after,
    '',
  ].join('\n');

  mkdirSync(docsPath, { recursive: true });
  try {
    git(repoPath, 'init', '-q', '-b', 'main');
    git(repoPath, 'config', 'user.name', 'Fixture');
    git(repoPath, 'config', 'user.email', 'fixture@example.test');
    writeFileSync(path.join(repoPath, '.gitattributes'), 'docs/enforced-rules.md merge=rule-rows\n');
    writeFileSync(rulesPath, source(ruleA));
    git(repoPath, 'add', '.');
    git(repoPath, 'commit', '-q', '-m', 'base rule row');
    execFileSync('bash', [path.join(repo, 'tools/configure-enforced-rules-merge.sh'), repoPath]);

    git(repoPath, 'checkout', '-q', '-b', 'agent/reword');
    writeFileSync(rulesPath, source(ruleAprime));
    git(repoPath, 'add', 'docs/enforced-rules.md');
    git(repoPath, 'commit', '-q', '-m', 'reword rule row');

    git(repoPath, 'checkout', '-q', 'main');
    writeFileSync(rulesPath, source(`${ruleA}\n${ruleB}`));
    git(repoPath, 'add', 'docs/enforced-rules.md');
    git(repoPath, 'commit', '-q', '-m', 'add neighboring rule row');

    git(repoPath, 'checkout', '-q', 'agent/reword');
    git(repoPath, 'merge', '--no-edit', 'main');
    const mergedRows = readFileSync(rulesPath, 'utf8')
      .split(/\r?\n/)
      .filter((line) => line.startsWith('| <a name="rule-fixture-'));

    assert.deepEqual(mergedRows, [before, ruleAprime, ruleB, after]);
  } finally {
    rmSync(fixture, { recursive: true, force: true });
  }
});
