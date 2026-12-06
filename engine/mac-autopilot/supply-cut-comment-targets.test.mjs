import assert from 'node:assert/strict';
import {mkdtempSync, mkdirSync, writeFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';
import {filterCommentRemovalTickets} from './supply-cut-comment-targets.mjs';

test('supply cut files only proposals that target counted source comments', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'supply-cut-comments-'));
  t.after(() => rmSync(root, {recursive: true, force: true}));
  mkdirSync(join(root, 'engine'), {recursive: true});
  const heredocTarget = '# Incident 2026-11-09: fixture history';
  const realCommentTarget = '# Incident 2026-11-09: fixture history';
  writeFileSync(join(root, 'engine', 'heredoc.sh'), `cat <<'NOTE'\n${heredocTarget}\nNOTE\nprintf '%s\\n' done\n`);
  writeFileSync(join(root, 'engine', 'comment.sh'), `${realCommentTarget}\nprintf '%s\\n' done\n`);
  const proposal = (file, target) => ({
    title: `Remove the dated test note from ${file}`,
    body: `## Why\nRemove historical text from the fixture.\n\n## Scope\nUse .agents/skills/delete-comment to remove one source comment.\n\n## Acceptance criteria\n- [ ] The target line is absent.\n  Judge: ! rg -Fq '${target}' ${file}\n- [ ] The diff is comment-only.\n  Judge: node tools/comment-ratchet.mjs --proof origin/main`,
  });
  const regexProposal = proposal('engine/comment.sh', realCommentTarget);
  regexProposal.body = regexProposal.body.replace('rg -Fq', 'rg -q');
  const compoundProposal = proposal('engine/comment.sh', realCommentTarget);
  compoundProposal.body = compoundProposal.body.replace(
    `! rg -Fq '${realCommentTarget}' engine/comment.sh`,
    `! rg -Fq '${realCommentTarget}' engine/comment.sh && ! rg -Fq '${heredocTarget}' engine/heredoc.sh`,
  );
  const multiPathProposal = proposal('engine/comment.sh', realCommentTarget);
  multiPathProposal.body = multiPathProposal.body.replace(
    `! rg -Fq '${realCommentTarget}' engine/comment.sh`,
    `! rg -Fq '${realCommentTarget}' engine/comment.sh engine/heredoc.sh`,
  );
  const expandedPatternProposal = proposal('engine/comment.sh', realCommentTarget);
  expandedPatternProposal.body = expandedPatternProposal.body.replace(
    `! rg -Fq '${realCommentTarget}' engine/comment.sh`,
    `! rg -Fq "${realCommentTarget}" engine/comment.sh`,
  );
  const unspacedNegationProposal = proposal('engine/comment.sh', realCommentTarget);
  unspacedNegationProposal.body = unspacedNegationProposal.body.replace('! rg', '!rg');
  const tickets = filterCommentRemovalTickets(root, [
    proposal('engine/heredoc.sh', heredocTarget),
    proposal('engine/comment.sh', realCommentTarget),
    regexProposal,
    compoundProposal,
    multiPathProposal,
    expandedPatternProposal,
    unspacedNegationProposal,
  ]);
  assert.deepEqual(tickets.map(({title}) => title), ['Remove the dated test note from engine/comment.sh']);
});
