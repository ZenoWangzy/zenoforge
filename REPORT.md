# Main engine-tests 盲区复盘

## 原始观测

告警记录：2026-12-07 10:56:22Z，main 连续 140 分钟没有完成的 engine-tests verdict，期间两个较新的 run 被取消。手动派发的 run 是 [47805177767](https://github.com/ZenoWangzy/zenoforge/actions/runs/47805177767)，head 为 `7d0ddf9ea92006b38fc24116ea022593c6de4f31`。

| Run | 事件 | 创建时间 UTC | head SHA | 最终状态 | 更新或取消时间 UTC | Jobs |
| --- | --- | --- | --- | --- | --- | --- |
| [47781790659](https://github.com/ZenoWangzy/zenoforge/actions/runs/47781790659) | push | 08:35:36 | `0d7aeefc158cba262acdc4d13f7fb84cfc3dbff6` | success | 11:12:40 | 已运行 suite shards，最后的 ratchet job 于 11:12 完成 |
| [47789224642](https://github.com/ZenoWangzy/zenoforge/actions/runs/47789224642) | push | 09:22:05 | `a2c8544e54706aa10d183b684b6b1888cf57d9a2` | cancelled | 10:06:32 | 空 |
| [47796761217](https://github.com/ZenoWangzy/zenoforge/actions/runs/47796761217) | push | 10:06:31 | `de302dd883f07afd7bf2d2fb21ccbb4cdd06038a` | cancelled | 10:52:25 | 空 |
| [47804429691](https://github.com/ZenoWangzy/zenoforge/actions/runs/47804429691) | push | 10:52:24 | `7d0ddf9ea92006b38fc24116ea022593c6de4f31` | pending | 10:52:25 | 未开始 |
| [47805177767](https://github.com/ZenoWangzy/zenoforge/actions/runs/47805177767) | workflow_dispatch | 10:57:00 | `7d0ddf9ea92006b38fc24116ea022593c6de4f31` | 11:56:21 仍 queued；无 conclusion | — | 尚未开始 |

两个取消时间分别紧跟下一个 main push run 的创建时间一秒。两个被取消的 run 都没有 jobs。它们在对应提交上的 workflow 定义均按 `github.ref` 共用 main push 并发组，且 push 的 `cancel-in-progress` 为 `false`。

原先已经运行的 [47781790659](https://github.com/ZenoWangzy/zenoforge/actions/runs/47781790659) 最终于 11:12:40Z 成功，多个 suite shard 已执行；因此在告警后继续等待了约 16 分钟才有 main push verdict。手动派发的 [47805177767](https://github.com/ZenoWangzy/zenoforge/actions/runs/47805177767) 在 11:56:21Z 仍处于 queued，创建后 59 分 21 秒没有 terminal conclusion。观察按每 5 分钟进行，并在 60 分钟上限前结束。没有 test job 或失败日志可供列出。

## 编辑前核对的取消路径

以下调用在修改任何实现文件前完成核对。

1. `.github/workflows/engine-tests.yml` 的 workflow 并发组把所有 main push 放在同一个 ref 组。GitHub 默认只保留一个 pending run；新 run 到来时会替换旧 pending run。这个路径与两个取消 run 的时间、事件、空 jobs 和对应 workflow 定义吻合。Push 不会取消正在运行的 run，因为 `cancel-in-progress` 只对 pull request 为真。
2. `engine/mac-autopilot/bell.sh` 的 S12 superseder 通过 `engine/night/main-ci-recovery.sh cancel-run` 取消旧的 main 队列项。当前只读 `.main_runs["CI"]` 和 `.main_runs["Pipeline suites"]`，不处理 engine-tests，因此它不是本次两条 engine-tests run 的取消者。
3. `engine/mac-autopilot/scheduler.d/ci-status.sh:cancel_branch_runs` 只选 `event == pull_request` 的 run。它由分支引用变更、分支单元清理和合并前红测路径调用。
4. `engine/mac-autopilot/scheduler.d/ci-status.sh:ci_cancel_run_once` 由未批准 PR 延迟、PR runner 优先级和 PR WIP 准入调用。它处理 PR run。
5. `engine/night/main-ci-recovery.sh:main_ci_cancel_closed_pr_runs` 只取消不再关联开放 PR 的 pull-request runs。其低层调用是 `main_ci_cancel_run`。`cancel-closed-pr-runs` 在源码中的 runtime 调用方未找到；只找到测试调用。
6. `engine/night/main-ci-recovery.sh` 的 `main_ci_cancel_run` 通过 `guarded_write gh run cancel` 发起取消。该文件注释列出 scheduler、bell、zombie-watch 三类调用者；在 `origin/main` 的源码中，bell 和 `ci-status.sh` 有直接 `cancel-run` 调用，未找到 zombie-watch 的直接调用。
7. `tools/merge-pr.sh:merge_pr_cancel_ci` 是另一个直接 `gh run cancel` 调用。它在合并后按 PR head SHA 取消未完成的 run，不选 main push run。
8. `git grep -n 'cancel-in-progress\|run cancel\|supersede' origin/main` 中与取消相关的可执行入口为上述 workflow、bell S12、`ci-status.sh`、`main-ci-recovery.sh` 和 `tools/merge-pr.sh`。其余匹配为测试、文档或无关的 supersede 业务词。

因此，取消这两条 run 的是 GitHub ref 并发组默认的 pending-run 替换行为。不是 `cancel-in-progress` 主动取消正在运行的 run，也不是 `gh run cancel` 调用。

## prior-art

### Classic variant

这是带有持续新输入的 debounce starvation：共享 ref 组只有一个 pending 槽，新 push 反复替换尚未开始的 run。区分信号是取消没有 jobs，且取消时间紧随下一条 push。

### Experts

- [GitHub Actions concurrency 文档](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency)：默认并发组只保留一个 pending run，新 run 会替换旧 pending run。
- [Lodash debounce 文档](https://lodash.com/docs/4.17.15#debounce)：`maxWait` 给持续调用下的延迟设置上限。该地址目前重定向到新版文档，该文档仍保留此参数的定义。
- [ADR 0070](docs/adr/0070-issue-2992-coalesce-main-engine-tests.md)：更新后的 per-SHA 与 max-wait 决策，以及不得取消正在运行 run 的约束。

### Mental model

main 的完成 verdict 是反馈传感器。只保留最新 pending run 会压缩正常的短期 push burst，但若传感器超过 60 分钟没有新 verdict，继续替换唯一等待项会让反馈一直缺席。60 分钟后至少保留一个可完成的 main run；HEAD-WATCH 告警继续提示异常。

### Mature solutions

- 采用 GitHub 提供的 per-SHA 并发组，避免平台在 pending 槽中无条件替换 main push run。
- 采用 Lodash `maxWait` 的行为形状：有近期完成 verdict 时允许 superseder 合并旧 pending run；缺少 60 分钟内完成的 verdict 时保留 main engine-tests 队列。
- 不采用 GitHub `queue: max` 作为单独保护。该队列最多保留 100 个 pending run，满队列仍会取消新 run。

### Community practice

使用 [GitHub per-SHA 并发组](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency) 加仓库现有的 S12 superseder。Superseder 依据最近完成 verdict 和可验证的 run 状态决定是否合并等待项。

### Decision

把 main engine-tests push 改为 per-SHA workflow group。把 `engine-tests` 主线 run 列表加入 scheduler 快照。S12 在最近完成的成功或失败 verdict 已超过 60 分钟时，不取消任何 main engine-tests run；在 60 分钟内仍可取消被更新 pending push 取代的祖先 run。PR 与候选 dispatch 仍按各自身份分组。增加覆盖盲区超过 60 分钟且有新 push 的行为测试。

## 根因与保护

根因是 GitHub ref concurrency 默认只保留一个 pending run。它没有检查 main 最近是否有完成 verdict。把 `cancel-in-progress` 设为 false 只能保护已开始执行的 run，不能保护唯一 pending run。

保护由 per-SHA workflow 组和 60 分钟 max-wait superseder 共同提供。自动 superseder 只在存在近期完成 verdict 时合并旧等待项；超过 60 分钟时保留队列。HEAD-WATCH 的 MAIN-CI-BLIND 告警作为后备信号保留。

## 已有工作与裁定核对

- History rows 3038 `zf-main-ci-supersede`、3105 `zf-mainci-pending` 和 3132 `head-ci-mainqueue` 均已关闭；#2962 已采用 per-SHA group；当前没有覆盖此问题的 open queue row。
- 已核对 rulings `tool_does_it_not_refusal_2026_12_07`、`zenoforge_resumed_2026_12_07`、`factory_efficiency_2026_11_07`。

## 验证记录

| 检查 | RC | 结果 |
| --- | --- | --- |
| `gh run view 47805177767 --json status,conclusion,createdAt,updatedAt,headSha,url` | 0 | 截至 11:56:21Z 仍 queued，无 conclusion；59 分 21 秒观察后停止 |
| `bash -n engine/mac-autopilot/bell.sh engine/mac-autopilot/runtime-env.sh engine/mac-autopilot/scheduler.d/health-release.sh engine/mac-autopilot/bell.test.sh engine/mac-autopilot/bell-drift-sigs.test.sh engine/pr-ci-gate-paths.test.sh` | 0 | shell 语法检查通过 |
| `node --check engine/pr-engine-suites.test.mjs` | 0 | JavaScript 语法检查通过 |
| `node tools/comment-ratchet.mjs --changed origin/main` | 0 | `comment-ratchet ok`；改动代码未增加注释 |
| `git diff --check` | 0 | 通过 |
| `bash tools/size-ratchet.sh` | 0 | `size-ratchet ok` |
| `node engine/public-text-guard.mjs --base origin/main --head HEAD` | 0 | 文本规则通过；本机未配置 private denylist，完整 denylist 由 PR CI 检查 |
| 本地测试套件（首次实现提交） | 未运行 | 那一轮的测试状态是历史记录；本轮红测修复的指定文件见下文 |

## PR 与 CI

- PR：[https://github.com/ZenoWangzy/zenoforge/pull/3248](https://github.com/ZenoWangzy/zenoforge/pull/3248)。实现提交 head：`ecc83956140d07bc9964df627590786e4cfed395`。后续提交只记录观察与交付状态，不改实现。
- 在实现提交 `ecc8395` 上，PR CI 的 `select`、`clean-host-install`、`cli` 均通过；engine suite jobs `suites (0)`、`suites (1)` 与 `guard` 当时仍 pending。这是该时点的状态，本轮红测见下文。此 PR 未合并。

## PR #3248 红测修复

### CI 与 main 对照

- PR head `368d19d00c9ba8a4aa924625f8911594dc55b32b` 的 engine-tests run `47815984107`、job `146620442212` 报告两个失败文件：`engine/mac-autopilot/bell.test.sh`、`engine/practices-index.test.mjs`。
- main control run `47819455357` 在 SHA `789389df2743c29fdf0019d5cd7b9d7b419f182d` 成功。它选中了并通过 `engine/practices-index.test.mjs`；它没有选择 `engine/mac-autopilot/bell.test.sh`。因此 control 没有报告同一失败；bell 文件在该 control 中没有结果，也没有在 main 上本地运行测试。

### 根因与修复

- bell 的新 S12 fixture 给旧等待 run 与替代 run 设置了相同的 `createdAt`。superseder 只取消严格早于替代 run 的记录，所以 fixture 没有证明替代关系。fixture 现在给等待项提供不同时间、提供 main 分支身份，并在场景结束后恢复原 CI run snapshot；所有原有断言保留。
- 两条 practices 描述与对应 enforced-rule 描述存在措辞差异（缺少 `concurrency`、`per-SHA` 与 `exact-SHA` 不一致）。现已对齐描述，规则和断言保持不变。

### 本轮验证

| 命令 | RC | 结果 |
| --- | --- | --- |
| `npm ci` | 0 | 安装测试依赖 |
| `WSL_TEST_LOAD_OK=red-pr-fix bash engine/mac-autopilot/bell.test.sh`（最终运行） | 0 | `bell.test.sh: PASS` |
| `WSL_TEST_LOAD_OK=red-pr-fix node --test engine/practices-index.test.mjs`（最终运行） | 0 | 两个子测试通过 |
| `bash -n engine/mac-autopilot/bell.test.sh engine/mac-autopilot/bell.sh engine/mac-autopilot/runtime-env.sh engine/mac-autopilot/scheduler.d/health-release.sh engine/mac-autopilot/bell-drift-sigs.test.sh` | 0 | Shell 语法通过 |
| `node --check engine/pr-engine-suites.test.mjs` | 0 | JavaScript 语法通过 |
| `node tools/comment-ratchet.mjs --changed origin/main` | 0 | 改动没有增加代码注释 |
| `bash tools/size-ratchet.sh` | 0 | `size-ratchet ok` |
| `node engine/public-text-guard.mjs --base origin/main --head HEAD` | 0 | 本机未配置 private denylist；public-text 检查通过 |
| `node engine/focused-test-paths.mjs --range origin/main HEAD` | 0 | 输出有覆盖的测试路径，没有缺少 focused test 的提示 |
| `git diff --check` | 0 | 通过 |

诊断阶段的同一整文件命令曾分别返回：`bell.test.sh` rc 1（先是相同 `createdAt`，再是 fixture 没有恢复）；`practices-index.test.mjs` rc 1（rule text 少了 `concurrency`）。修正后表中的最终整文件运行均为 rc 0。

最终提交 SHA 与 push 后状态记录在 PR #3248 的 Evidence 中。未运行其他测试文件或 main 测试；PR CI 是精确 head 的收据。


---

# Fix-forward report: PR #3211 review findings

## Pre-edit caller audit

Caller search used `git grep` from this clone before implementation edits.

- `tools/pin-fail-triage.sh` is called by `tools/auto-pin.sh:303`. Its end-to-end fixture is `tools/pin-fail-triage.test.sh`; related copies or path rules appear in `engine/auto-pin-zero-vecta-writes.test.sh:108`, `engine/auto-pin.test.sh:21`, `engine/focused-test-paths.mjs:34`, `engine/focused-test-paths.test.mjs:225`, and `engine/merge-pr-helper.test.sh` (path fixtures).
- `tools/main-red-revert.sh` is called by `tools/pin-fail-triage.sh:77`. It is exercised by `tools/main-red-revert.test.sh` and copied or invoked by `tools/pin-fail-triage.test.sh`; path rules appear in `engine/focused-test-paths.mjs:34` and `engine/focused-test-paths.test.mjs:225`. `engine/sweep-merges.sh` refers to main-red revert PRs by name but does not call this script.
- `load_failure_context` is local to `tools/main-red-revert.sh`; its only call is at line 571.

The current task is queue row `3459-zf-3211-fixfwd`. Its named review is the saved review for merged PR #3211. The review's four findings are CLI workflow coverage, a silent missing-marker deferral, repeat edits and opened alerts for an existing revert PR, and suite-list spacing.

## prior-art

### Classic variant

This combines idempotent event notification with lossless updates to a shared record. The signal is repeated execution against the same missing marker or existing PR. The formatting issue is a separate Bash array-join misunderstanding.

### Experts

- GNU Bash Reference Manual, [Arrays](https://www.gnu.org/software/bash/manual/html_node/Arrays.html), documents that a quoted `${array[*]}` joins with only the first character of `IFS`.
- GitHub CLI manual, [`gh pr view`](https://cli.github.com/manual/gh_pr_view), supports reading a PR body as JSON for a conditional update.
- John Lunney and Sue Lueder, Google SRE's [Postmortem Culture](https://sre.google/sre-book/postmortem-culture/), describe recording root causes and preventive actions after failures.

### Mental model

Treat a missing marker and the automatic-revert PR as observed state. Emit an alert when the relevant state changes. Keep validated PR context by appending a new record only when that run's context is absent. Format suite lists explicitly.

### Mature solutions

- **Adapt:** `MAIN-RED-WAIT-NEWER` already stores the last alert state and suppresses identical repeats; the pin triage uses a small marker-state file for the same transition rule.
- **Adopt:** `gh pr view --json body --jq .body` supplies the existing PR body; the script preserves it and adds context only when it is new.
- **Adopt:** Bash `printf` with an explicit `, ` separator replaces the incorrect multi-character `IFS` join.
- **Adapt:** The CLI workflow already has a `workflow_dispatch` trigger and the implementation forwards the selected workflow. End-to-end fixtures now lock that behavior down.

### Community practice

The SRE postmortem guidance informs the record and prevention: tests preserve the failure shape, and the rule row names the behavior they enforce. Its incident-reporting analogy ends at the code-level prevention used here.

### Decision

Keep the CLI behavior and add end-to-end coverage. Deduplicate missing-marker alerts by observed state, preserve existing revert PR content while appending distinct validated context, emit alerts on PR opening or context change, and join suites explicitly. These local regressions have direct test seams, so no broader lint or architecture change was needed.

## Work log

### Findings

- The CLI workflow handoff already preserved `cli-tests`; added tests now verify pin-triage failure context and main-red main-run lookup, verdict lookup, and dispatch all retain the selected workflow.
- Missing or malformed `PIN-ON-RED` context still prints the deferral each tick, while the alert file records one alert for each transition into an unmatched state. A valid marker records the resolved state.
- Reusing a revert PR reads and preserves its body, appending a new validated failure context only when needed. The alert says `opened` for a new PR and `updated` only when new context is recorded; unchanged state produces no new alert.
- A second run for the same culprit with a distinct failure context appends the new run and emits one update alert; repeating that context stays quiet.
- Multiple failed suites are joined with comma-space separators.

### Reproduction

- Before the pin-triage fix, `HOME=<isolated scratch home> bash tools/pin-fail-triage.test.sh` failed with `missing marker deferral did not alert`.
- Before the suite-format fix, `HOME=<isolated scratch home> bash tools/main-red-revert.test.sh` failed at `(at) failed suites are separated by comma and space`; the observed context was `engine/mac-autopilot/scheduler.test.sh,tools/second.test.sh`.
- Before the PR reuse fix, the main-red suite failed at the body-preservation assertion and both repeated-alert assertions.

### Verification

- `HOME=<isolated scratch home> bash tools/pin-fail-triage.test.sh` — passed.
- `HOME=<isolated scratch home> bash tools/main-red-revert.test.sh` — passed, including retention of the first run context when a distinct context is appended and deduplicated.
- `bash -n` on both scripts and both test files — passed.
- `git diff --check` — passed.
- `bash tools/size-ratchet.sh` — passed.

### Root cause

The missing-marker branch exited after stdout only. PR reuse rewrote the whole body and always reused the `opened` alert wording. Bash's `${array[*]}` join used the first `IFS` character, which was the comma.

### Proof

The two whole-file test commands above are the judge. The pin-triage test now exercises repeated missing-marker deferrals and CLI workflow context; the main-red test exercises CLI run and dispatch routing, multiple-suite formatting, and repeated existing-PR state.

### Guard

Both touched shell test files enforce these behaviors. The main-red failure-context practice and enforced-rule row now list the workflow, alert, body-preservation, and suite-format rules.

### Delivery

Pushed branch `agent/zf-3211-fixfwd` and opened [PR #3258](https://github.com/ZenoWangzy/zenoforge/pull/3258), referencing source PR #3211. PR CI started; its three reported checks were pending when recorded.
