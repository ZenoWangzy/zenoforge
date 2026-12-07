# 3526-zf-3259

- A fix-class merge refusal now stays in `repair-pending` across `repair-no-push` events and can leave repair only after a later `repair-delivered` event.
- Added regression coverage for the refused head's earlier same-head approval surviving a no-push retry.
- Updated `rule-n2105-merge-refusal-repair` and the existing PR #3244 body to identify the intentional reversion of PR #3210's `optional_required` exemptions.
- Static checks passed: `bash -n` on both changed shell files, `git diff --check`, `bash tools/size-ratchet.sh`, and `node tools/comment-ratchet.mjs --changed HEAD`. No local test suites or receipts were run; PR CI supplies the receipt after push.
- Detailed root cause, guard and history audit: `REPORT.md`.
- Existing PR: https://github.com/ZenoWangzy/zenoforge/pull/3244.
