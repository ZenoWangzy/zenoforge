# Pipeline 优化 tickets：每张 ticket 共用的规则

目标：pipeline 成为持续运转的 software factory。做法：
- 合入不加全局锁，靠合入后测试、发布前测试，加上自动 bisect 和 revert；
- 测试按改动影响来选，结果复用；
- 每个组件有遥测，越过阈值才发事件；
- 小 PR。

pipeline（`engine/*` 加 `docs/agents/issue-pipeline.md`）是唯一、持久的系统。`.scratch` 里的工具是临时的，不要在 `.scratch` 里实现任何机制。

Factory configuration is host-owned in `$AGENT_HOME/factories.json`, with `schema_version: 1` and a `factories` array. Select exactly one record by `ZF_FACTORY_NAME`. Each record contains:

- `name`: 1 to 32 lowercase letters, digits or hyphens, starting with a letter or digit.
- `target_repository`: GitHub `owner/repository` for the target checkout.
- `issue_tracker`: `{ "provider": "github", "repository": "ZenoWangzy/zenoforge" }`.
- `engine_selector`: `stable`, `candidate` or a full lowercase engine SHA.
- `state_root`: a unique absolute host-state directory.
- `control_record`: a path beneath that state root.

A configured registry requires an explicit name and refuses missing, duplicate or malformed records with the factory name in the reason. Configured launch also refuses a checkout or existing worker worktree whose GitHub origin does not match its selected target repository. Without a registry, the single-factory `default` keeps its existing paths. The resolver carries selected values into child processes, and launch and feeder logs include the selected name.

## 开工
- 先读 issue 正文：`gh issue view <N> --json body,title,comments`。
- 先核实问题：在你的 worktree 上（基于当前 origin/main）确认问题仍然存在。已经修好的部分，或者前提不成立的部分，不要改，在报告里写“不适用”，并附 path:line 证据。

## 优化类票：先量基线，每个数都要解释
票里出现性能、耗时、吞吐、成本类结论时（pstack，研究文档 §4.5），开工前读 `$HOME/.zenoforge/engine-live/vendor/pstack/skills/benchmark-checklist/SKILL.md` 与 `$HOME/.zenoforge/engine-live/vendor/pstack/skills/principle-explain-the-number/SKILL.md`，最小要求：
- 先写下要下的结论（一句话，带单位）、基线数、测量命令；基线不成立（收益为 0 或已修好）就按“不适用”报告，不改代码。
- 报告里每个数都说明：瓶颈（limiter）是什么、跑了几次、范围、有没有出错、被测的活是否真的发生了。查不全这几项就判 inconclusive，写明缺哪项。
- 基线后写明 limiter 机制（哪一步、什么操作、占多少）；改法针对该机制，不写"优化一下"。
- 候选顺序：删掉无用工作 > 改结构 > 新增副本。选新增副本须说明前两项为何不行。

## 怎么改
- 做最小的完整改动。复用现有的东西：lib.sh 原语、guarded_pr_merge、deploy-culprit、node_health.py、throughput-metrics、gh-shim、调度器的 footprint 互斥。几行能写完的东西不引入新依赖。
- 不加过度防御：每一个 guard、gate 或检查，都必须对应一条真实发生过的失败。被你改成死代码的部分，直接删掉。
- 代码和文档不一致时，以今天实际在跑的代码为准；文档在同一个改动里修正，只保留一处表述，其他地方用链接，不要复制。
- 不改动任何模型、prompt 或 thinking effort 的配置（这些由维护者配置）。
- 生产：cihost 上的测试负载一律经 `.scratch/bin/cihost-test` 或 `engine/cihost-exec.py` 跑在受上限约束的 slice 里，需要在 cihost 上跑命令时这样做。只有运维负责人可以改 cihost 主机配置。不写生产数据库，不重启生产容器。
- 运行态只读：`~/.zenoforge/checkout/.scratch-supervisor/autopi/` 下的 units.json、config.json、workers 账本等由调度器和 head supervisor 写，你只读。需要重排队、改 cap、改单元状态的，写进报告的 `runtime_requests`，由 supervisor 执行。
- 例外：eval（run-eval.mjs）要调用 codex/zcode，只能在 WSL 本机跑；cihost 上没有这两个 CLI。

## 验证与交付
- 按验收项补齐或更新测试，但不要在本机运行测试文件或套件；只运行 `bash -n`、`node --check`、静态 lint/typecheck。
- 所有目标仓库改动都提交到 topic branch，推送该分支并开/更新 PR，正文写 `Refs #<N>`。PR CI 提供测试收据，merge lane 负责评审、CI 与合并。
- 不得向目标仓库的默认分支直接推送，也不得自行合并 PR 或部署。
- 只有 PR 合并后才关闭 issue；报告记录 PR、head SHA、验收结果与静态检查命令及退出码。
## 报告
- 最终 JSON 报告逐条列出验收项：met、not met 或 not applicable，并附证据（path:line、命令加退出码，或输出文件路径）。另外写明 PR 与 head SHA。
- GitHub REST 预算：每张 ticket ≤200 次调用。核心额度剩余 <1500 时停下来报告。
- commit trailer：Codex 用通用规则里的那条；ZCode 用 "Co-Authored-By: ZCode glm-5.3 <noreply@z.ai>"。
- 完成清单（全部勾上才能报 done）：PR 已合并、验收结果、issue 已按发布状态处理、worktree 已清理。
- 理论下限：<如 CI 25 分钟 + 发布 30 分钟>。ETA 一律写区间，不写单一时间点。
- 自己做，不要派子 agent：子 agent 继承你的模型与 effort，3 天里 72 个 worker 会话派了 78 个，一张票付两份 token 和 CPU。
