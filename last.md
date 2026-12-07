# 3459-zf-3211-fixfwd

Fixed the four review findings from PR #3211: CLI workflow coverage, one alert per missing-marker state, lossless and idempotent updates to an existing revert PR, and comma-space suite formatting.

The touched test files passed in WSL with an isolated scratch home. `bash -n`, `git diff --check`, and `bash tools/size-ratchet.sh` also passed.

The branch is rebased onto current `main`. Push and PR #3211 reference are being completed.
