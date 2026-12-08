import assert from 'node:assert/strict';
import {mkdtempSync, mkdirSync, symlinkSync, writeFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';
import {ratchetComments} from '../../tools/source-comments.mjs';
import {filterCommentRemovalTickets} from './supply-cut-comment-targets.mjs';

test('supply cut excludes heredoc targets while preserving real comment proposals', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'supply-cut-comments-'));
  t.after(() => rmSync(root, {recursive: true, force: true}));
  mkdirSync(join(root, 'engine'), {recursive: true});
  const target = '# Incident 2026-11-09: fixture history';
  const tsTarget = 'Incident 2026-11-09: fixture history';
  const fixtureTarget = "# 2026-09-16: state_merge's own $filter had to stop going through argv";
  const stubScriptTarget = '# A stable URL without a moving created bound can replay an old failure.';
  const adjacentTarget = '# real source comment beside the fixture';
  const cleanFixtureSource = [
    ...Array.from({length: 257}, () => ''),
    "cat > \"$CLEAN_FIXTURE\" <<'EOF'",
    '',
    fixtureTarget,
    'EOF',
    adjacentTarget,
    "printf '%s\\n' done",
    '',
  ].join('\n');
  const heredocSource = `cat <<'NOTE'\n${target}\nNOTE\nprintf '%s\\n' done\n`;
  const commentSource = `${target}\nprintf '%s\\n' done\n`;
  const mixedSource = `cat <<'NOTE'\n${target}\nNOTE\n${target}\nprintf '%s\\n' done\n`;
  const rangeSource = `cat <<'NOTE'\n${target}\n${target}\nNOTE\n${target}\nprintf '%s\\n' done\n`;
  const stubScriptSource = `cat > "$TEST_DIR/bin/gh" <<'EOF'\n#!/usr/bin/env bash\n${stubScriptTarget}\nEOF\n`;
  const directiveSource = '# shellcheck disable=SC2086\nprintf "$value"\n';
  const ambiguousSource = `const first = 'one target'; /* two target */\nconst second = 'two target'; /* one target */\n`;
  const multilineCommentSource = `/*\n * ${tsTarget}\n */\nconst done = true;\n`;
  const sharedScannerSource = '// scanner kind\n';
  writeFileSync(join(root, 'engine', 'heredoc.sh'), heredocSource);
  writeFileSync(join(root, 'engine', 'comment.sh'), commentSource);
  writeFileSync(join(root, 'engine', 'mixed.sh'), mixedSource);
  writeFileSync(join(root, 'engine', 'ranges.sh'), rangeSource);
  writeFileSync(join(root, 'engine', 'main-release-ready-cache.test.sh'), stubScriptSource);
  writeFileSync(join(root, 'engine', 'jq-arg-safety.test.sh'), cleanFixtureSource);
  writeFileSync(join(root, 'engine', 'directive.sh'), directiveSource);
  writeFileSync(join(root, 'engine', 'ambiguous.mjs'), ambiguousSource);
  writeFileSync(join(root, 'engine', 'multiline.mjs'), multilineCommentSource);
  writeFileSync(join(root, 'engine', 'shared.mjs'), sharedScannerSource);
  symlinkSync('shared.mjs', join(root, 'engine', 'shared.sh'));
  writeFileSync(join(root, 'engine', 'unparseable.sh'), 'if then\n');
  mkdirSync(join(root, 'engine', 'directory.sh'));
  const shellComment = ratchetComments('sh', mixedSource).find(({line}) => line === 4);
  assert.equal(shellComment.text.startsWith('#'), false);
  assert.equal(shellComment.text, target.slice(1));

  const proposal = (title, file, line, judge = `! rg -Fq '${target}' ${file}`) => ({
    title,
    body: `## Why\nRemove one source comment from the fixture.\n\n## Comment targets\n- \`${file}:${line}\`\n\n## Acceptance criteria\n- [ ] The named target line is absent.\n  Judge: ${judge}\n- [ ] The diff is comment-only.\n  Judge: node tools/comment-ratchet.mjs --proof origin/main`,
  });
  const heredocFixtureProposal = proposal(
    'Remove the quoted fixture note from the comment target list',
    'engine/jq-arg-safety.test.sh',
    260,
    "! rg -Fq \"# 2026-09-16: state_merge's own $filter had to stop going through argv\" engine/jq-arg-safety.test.sh",
  );
  heredocFixtureProposal.body = heredocFixtureProposal.body.replace('## Comment targets', '## Comment target');
  heredocFixtureProposal.body = heredocFixtureProposal.body.replace(
    '- `engine/jq-arg-safety.test.sh:260`',
    "- `engine/jq-arg-safety.test.sh:260` — `state_merge's own $filter had to stop going through argv`",
  );
  const adjacentFixtureProposal = proposal(
    'Remove the adjacent fixture source comment',
    'engine/jq-arg-safety.test.sh',
    262,
    "! rg -Fq '# real source comment beside the fixture' engine/jq-arg-safety.test.sh",
  );
  adjacentFixtureProposal.body = adjacentFixtureProposal.body.replace('## Comment targets', '## Comment target');
  const mixedTargetsProposal = proposal('Keep the real target beside heredoc data', 'engine/mixed.sh', 2);
  mixedTargetsProposal.body = mixedTargetsProposal.body.replace(
    '- `engine/mixed.sh:2`',
    '- `engine/mixed.sh:2`\nThe fixture body is test data.\n- `engine/mixed.sh:4`',
  );
  const unresolvedTargetsProposal = proposal('Keep unresolved targets beside heredoc data', 'engine/mixed.sh', 2);
  unresolvedTargetsProposal.body = unresolvedTargetsProposal.body.replace(
    '- `engine/mixed.sh:2`',
    '- `engine/mixed.sh:2`\n- `a.sh:5` and `b.sh:4`',
  );
  const rangeTargetsProposal = proposal('Keep real targets from an unquoted range list', 'engine/ranges.sh', 2);
  rangeTargetsProposal.body = rangeTargetsProposal.body.replace(
    '- `engine/ranges.sh:2`',
    '- engine/ranges.sh:2-3 and :5 — queue row fixture comments',
  );
  const stubScriptHeredocProposal = proposal(
    'Filter the main release cache stub heredoc target',
    'engine/main-release-ready-cache.test.sh',
    3,
    `! rg -Fq '${stubScriptTarget}' engine/main-release-ready-cache.test.sh`,
  );
  const regexProposal = proposal('Keep an unparsed rg proposal', 'engine/comment.sh', 1);
  regexProposal.body = regexProposal.body.replace('rg -Fq', 'rg -q');
  const compoundProposal = proposal('Keep a compound Judge', 'engine/comment.sh', 1);
  compoundProposal.body = compoundProposal.body.replace(
    `Judge: ! rg -Fq '${target}' engine/comment.sh`,
    `Judge: ! rg -Fq '${target}' engine/comment.sh && test -s report.txt`,
  );
  const multiPathProposal = proposal('Keep a multi-path Judge', 'engine/comment.sh', 1);
  multiPathProposal.body = multiPathProposal.body.replace(
    `rg -Fq '${target}' engine/comment.sh`,
    `rg -Fq '${target}' engine/comment.sh engine/heredoc.sh`,
  );
  const expandedPatternProposal = proposal('Keep a double-quoted Judge', 'engine/comment.sh', 1);
  expandedPatternProposal.body = expandedPatternProposal.body.replace(
    `'${target}'`,
    `"${target}"`,
  );
  const unspacedNegationProposal = proposal('Keep an unspaced negation Judge', 'engine/comment.sh', 1);
  unspacedNegationProposal.body = unspacedNegationProposal.body.replace('! rg', '!rg');
  const missingTargetProposal = proposal('Keep a proposal without line targets', 'engine/heredoc.sh', 2);
  missingTargetProposal.body = missingTargetProposal.body.replace(
    `## Comment targets\n- \`engine/heredoc.sh:2\`\n\n`,
    '',
  );
  const multilineCommentProposal = proposal(
    'Keep the real multiline TypeScript comment target',
    'engine/multiline.mjs',
    2,
    `! rg -Fq '${tsTarget}' engine/multiline.mjs`,
  );
  const directiveProposal = proposal(
    'Keep a source comment directive target',
    'engine/directive.sh',
    1,
    `! rg -Fq 'shellcheck disable=SC2086' engine/directive.sh`,
  );
  const ambiguousProposal = proposal(
    'Keep ambiguous same-file target Judges',
    'engine/ambiguous.mjs',
    1,
    `! rg -Fq 'one target' engine/ambiguous.mjs && ! rg -Fq 'two target' engine/ambiguous.mjs`,
  );
  ambiguousProposal.body = ambiguousProposal.body.replace(
    '- `engine/ambiguous.mjs:1`',
    '- `engine/ambiguous.mjs:1`\n- `engine/ambiguous.mjs:2`',
  );
  const shellSymlinkProposal = proposal(
    'Drop data through shell symlink',
    'engine/shared.sh',
    1,
    `! rg -Fq '// scanner kind' engine/shared.sh`,
  );
  const typescriptSymlinkProposal = proposal(
    'Keep a comment through the TypeScript symlink',
    'engine/shared.mjs',
    1,
    `! rg -Fq '// scanner kind' engine/shared.mjs`,
  );
  const unreadableProposal = proposal('Keep an unreadable target', 'engine/directory.sh', 1);
  const unparseableProposal = proposal(
    'Keep an unparseable target',
    'engine/unparseable.sh',
    1,
    `! rg -Fq 'if then' engine/unparseable.sh`,
  );
  const tickets = filterCommentRemovalTickets(root, [
    heredocFixtureProposal,
    adjacentFixtureProposal,
    mixedTargetsProposal,
    unresolvedTargetsProposal,
    rangeTargetsProposal,
    stubScriptHeredocProposal,
    proposal('Drop the heredoc-only target', 'engine/heredoc.sh', 2),
    proposal('Keep the real shell comment target', 'engine/comment.sh', 1),
    proposal('Drop only the heredoc copy in a mixed file', 'engine/mixed.sh', 2),
    proposal('Keep only the comment copy in a mixed file', 'engine/mixed.sh', 4),
    proposal('Keep an unreadable target', 'engine/missing.sh', 1),
    {title: 'Add ordinary acceptance coverage', body: '## Why\nAdd acceptance coverage.\n\n## Acceptance criteria\n- [ ] The report exists.\n  Judge: test -s report.txt'},
    {
      title: 'Remove the comment workaround with a test-only Judge',
      body: '## Why\nRemove a stale comment-based workaround.\n\n## Acceptance criteria\n- [ ] The focused test passes.\n  Judge: node --test engine/example.test.mjs',
    },
    regexProposal,
    compoundProposal,
    multiPathProposal,
    expandedPatternProposal,
    unspacedNegationProposal,
    missingTargetProposal,
    multilineCommentProposal,
    directiveProposal,
    ambiguousProposal,
    shellSymlinkProposal,
    typescriptSymlinkProposal,
    unreadableProposal,
    unparseableProposal,
  ]);
  assert.deepEqual(tickets.map(({title}) => title), [
    'Remove the adjacent fixture source comment',
    'Keep the real target beside heredoc data',
    'Keep unresolved targets beside heredoc data',
    'Keep real targets from an unquoted range list',
    'Keep the real shell comment target',
    'Keep only the comment copy in a mixed file',
    'Keep an unreadable target',
    'Add ordinary acceptance coverage',
    'Remove the comment workaround with a test-only Judge',
    'Keep an unparsed rg proposal',
    'Keep a compound Judge',
    'Keep a multi-path Judge',
    'Keep a double-quoted Judge',
    'Keep an unspaced negation Judge',
    'Keep a proposal without line targets',
    'Keep the real multiline TypeScript comment target',
    'Keep a source comment directive target',
    'Keep ambiguous same-file target Judges',
    'Keep a comment through the TypeScript symlink',
    'Keep an unreadable target',
    'Keep an unparseable target',
  ]);

  const mixedTargets = tickets.find(({title}) => title === 'Keep the real target beside heredoc data');
  assert.match(mixedTargets.body, /- `engine\/mixed\.sh:4`/);
  assert.doesNotMatch(mixedTargets.body, /engine\/mixed\.sh:2/);
  const unresolvedTargets = tickets.find(({title}) => title === unresolvedTargetsProposal.title);
  assert.equal(unresolvedTargets.body, unresolvedTargetsProposal.body);
  const rangeTargets = tickets.find(({title}) => title === 'Keep real targets from an unquoted range list');
  assert.match(rangeTargets.body, /- engine\/ranges\.sh:5 — queue row fixture comments/);
  assert.doesNotMatch(rangeTargets.body, /engine\/ranges\.sh:2-3/);
});
