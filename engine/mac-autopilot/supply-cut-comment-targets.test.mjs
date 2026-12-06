import assert from 'node:assert/strict';
import {mkdtempSync, mkdirSync, writeFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';
import {ratchetComments} from '../../tools/source-comments.mjs';
import {filterCommentRemovalTickets} from './supply-cut-comment-targets.mjs';

test('supply cut skips only comment proposals whose named lines are excluded by the scanner', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'supply-cut-comments-'));
  t.after(() => rmSync(root, {recursive: true, force: true}));
  mkdirSync(join(root, 'engine'), {recursive: true});
  const target = '# Incident 2026-11-09: fixture history';
  const heredocSource = `cat <<'NOTE'\n${target}\nNOTE\nprintf '%s\\n' done\n`;
  const commentSource = `${target}\nprintf '%s\\n' done\n`;
  const mixedSource = `cat <<'NOTE'\n${target}\nNOTE\n${target}\nprintf '%s\\n' done\n`;
  writeFileSync(join(root, 'engine', 'heredoc.sh'), heredocSource);
  writeFileSync(join(root, 'engine', 'comment.sh'), commentSource);
  writeFileSync(join(root, 'engine', 'mixed.sh'), mixedSource);
  const shellComment = ratchetComments('sh', mixedSource).find(({line}) => line === 4);
  assert.equal(shellComment.text.startsWith('#'), false);
  assert.equal(shellComment.text, target.slice(1));

  const proposal = (title, file, line, judge = `! rg -Fq '${target}' ${file}`) => ({
    title,
    body: `## Why\nRemove one source comment from the fixture.\n\n## Comment targets\n- \`${file}:${line}\`\n\n## Acceptance criteria\n- [ ] The named target line is absent.\n  Judge: ${judge}\n- [ ] The diff is comment-only.\n  Judge: node tools/comment-ratchet.mjs --proof origin/main`,
  });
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
  const tickets = filterCommentRemovalTickets(root, [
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
  ]);
  assert.deepEqual(tickets.map(({title}) => title), [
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
  ]);
});
