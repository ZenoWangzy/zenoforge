# 3526-zf-3259

- A fix-class merge refusal now stays in `repair-pending` across `repair-no-push` events and can leave repair only after a later `repair-delivered` event.
- Added regression coverage for the refused head's earlier same-head approval surviving a no-push retry.
- Updated `rule-n2105-merge-refusal-repair` and the existing PR #3244 body to identify the intentional reversion of PR #3210's `optional_required` exemptions.
- Static checks passed: `bash -n` on both changed shell files, `git diff --check`, `bash tools/size-ratchet.sh`, and `node tools/comment-ratchet.mjs --changed HEAD`. No local test suites or receipts were run; PR CI supplies the receipt after push.
- Detailed root cause, guard and history audit: `REPORT.md`.
- Existing PR: https://github.com/ZenoWangzy/zenoforge/pull/3244.

# 3459-zf-3211-fixfwd

Fixed the four review findings from PR #3211: CLI workflow coverage, one alert per missing-marker state, lossless and idempotent updates to an existing revert PR, and comma-space suite formatting.

The touched test files passed in WSL with an isolated scratch home. `bash -n`, `git diff --check`, and `bash tools/size-ratchet.sh` also passed.

The branch is rebased onto current `main`. PR [#3258](https://github.com/ZenoWangzy/zenoforge/pull/3258) is open and references PR #3211; PR CI is running.
