# 最后状态

更新时间：2026-12-07 11:56Z。

## Run 观察

- 手动派发 run [47805177767](https://github.com/ZenoWangzy/zenoforge/actions/runs/47805177767) 创建于 10:57Z。观察至 11:56:21Z，状态仍为 `queued`，没有 `conclusion`，共等待 59 分 21 秒；按每 5 分钟查询，并在一小时上限前停止。
- main push run [47781790659](https://github.com/ZenoWangzy/zenoforge/actions/runs/47781790659) 于 11:12:40Z `success`。此前两个等待 run `47789224642`、`47796761217` 分别在更新 push `47796761217`、`47804429691` 到达后被取消。

## 根因与修复

GitHub workflow concurrency 使用共享 `github.ref` 组，默认 pending 槽会被同组新 run 替换。`cancel-in-progress: false` 保护运行中的 run，不保护等待中的 run。修复把 main engine-tests push 改为 per-SHA 组，并让 S12 仅在最近 60 分钟内有已完成 main push verdict 时合并旧 pending run；盲区超过 60 分钟则保留队列。新增对应行为回归测试，HEAD-WATCH 告警继续作为后备。

## PR

- [PR #3248](https://github.com/ZenoWangzy/zenoforge/pull/3248)
- 实现提交 head：`ecc83956140d07bc9964df627590786e4cfed395`
- 没有合并。

## 检查与测试 RC

| 检查 | RC / 状态 |
| --- | --- |
| `bash -n` 涉及的 shell 文件 | 0 |
| `node --check engine/pr-engine-suites.test.mjs` | 0 |
| `node tools/comment-ratchet.mjs --changed origin/main` | 0 |
| `bash tools/size-ratchet.sh` | 0 |
| `git diff --check` | 0 |
| `node engine/public-text-guard.mjs --base origin/main --head HEAD` | 0（本机未配置 private denylist，CI 会执行完整检查） |
| 本地测试套件 | 未运行；按要求交给 PR CI |
| 实现提交上的 PR CI：`select`、`clean-host-install`、`cli` | 通过 |
| 实现提交上的 PR CI：`suites (0)`、`suites (1)`、`guard` | 11:54Z 仍 pending |

PR 修改了 `.github/workflows/engine-tests.yml`。应以 PR 最终 head 的同 SHA `engine-tests` 检查作为测试收据。


## Status carried from origin/main

# 3459-zf-3211-fixfwd

Fixed the four review findings from PR #3211: CLI workflow coverage, one alert per missing-marker state, lossless and idempotent updates to an existing revert PR, and comma-space suite formatting.

The touched test files passed in WSL with an isolated scratch home. `bash -n`, `git diff --check`, and `bash tools/size-ratchet.sh` also passed.

The branch is rebased onto current `main`. PR [#3258](https://github.com/ZenoWangzy/zenoforge/pull/3258) is open and references PR #3211; PR CI is running.
