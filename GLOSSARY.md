# Glossary

Factory terms, definitions only. Why a term works the way it does lives in the ADRs (`docs/adr/`); how it is built lives in `docs/architecture.md`.

- **ADR**: a short record of one hard-to-reverse decision in `docs/adr/`, with a Decision, Do-not and Terms header. Used in: `docs/adr/`.
- **Dispatch pass lease**: a reservation that allows only one unit-dispatch pass to run at a time. Used in: `docs/architecture.md`, `docs/adr/0061-issue-2163-dispatch-pending-step-lock-window.md`.
- **Factory identity**: a validated stable name that selects one factory configuration binding its target repository, issue tracker, engine selector, host-state root and control record. Used in: `engine/config.sh`, `engine/factory/launch.sh`, `engine/factory/feeder.sh`, `engine/mac-autopilot/runtime-env.sh`.
- **Flow efficiency (流动效率)**: the portion of an issue's creation-to-closure time covered by evidenced active Worker intervals, with overlapping intervals counted once. Used in: `engine/mac-autopilot/issue_flow.py`.
- **Hotfix**: a unit carrying the `hotfix` label; the model picker tries the `<role>_hotfix` model first for it. Used in: `docs/architecture.md`.
- **Issue loop**: the loop that decides stage changes and labels for issues on each tick of `engine/run-tick.sh`; it never merges. Used in: `docs/architecture.md`, `docs/adr/0001-orchestrator-is-deterministic-code.md`.
- **Lane (direct-main lane)**: the non-product route selected by the target's branch-delivery preflight for documentation or development-system changes; the lander follows that decision to main, and other writes use the PR merge lane. Used in: `docs/architecture.md`.
- **Land-direct-main**: the script `engine/land-direct-main.sh`, which pushes only when the target's branch-delivery preflight reports `lane=direct-main` and retains preflight reconciliation. Used in: `docs/architecture.md`.
- **Pin**: the desired engine commit stored in Zenoforge host state at `$ZF_STATE_HOME/engine-pin` (default `$HOME/.zenoforge/state/engine-pin`); the active pin is the `engine-versions` entry selected by `engine-live`. Used in: `engine/engine-pin.sh`, `tools/pin-vecta.sh`.
- **Power (功率)**: how much of the factory's capacity is in use right now: running workers out of the most workers it can run at this moment, named with the limit that caps it (memory, model quota or ready work). Used in: the dashboard overview (to come).
- **Quick-land**: the one-command path that lands an ordinary change on main with no PR, `tools/quick-land.sh`; code changes need prior art and at least one test. Used in: `AGENTS.md`.
- **Ratchet**: a count that may fall but never rise, enforced by a check, such as file size above the cap or the number of code comments. Used in: `tools/size-ratchet.sh`, `docs/adr/0007-file-size-only-shrinks-above-cap.md`.
- **Receipt**: proof that tests passed for one exact PR head SHA; PR CI supplies merge receipts, while `tools/test-receipt.sh` records manual runs. Used in: `AGENTS.md`.
- **Revert incident class**: the failure signature and source paths attached to a confirmed revert; same-path PRs must add a tested guard before the class closes. Used in: `engine/lib.d/main-red.sh`, `engine/reland-lint.mjs`.
- **Release channel**: a named selection such as `stable` or `candidate` that resolves to the engine revision currently offered on that release path. Used in: `engine/release/channel.sh`.
- **Release train**: the scheduled step that builds and ships what has merged since the last release. Used in: `docs/design/DISTRIBUTED.md`.
- **Station (工位)**: a scheduler pass with its own lock and its own timer, such as CI admission, merge or harvest. Used in: `docs/architecture.md`.
- **Supervisor (主管)**: an interactive agent session that dispatches workers and decides what they do; it is not a worker. Used in: `docs/architecture.md`.
- **Supply cut**: an intake-launched worker that turns recent evidence and unfinished roadmap-epic work into `ready-for-agent` sub-issues. Used in: `engine/mac-autopilot/scheduler.d/supply-cut.sh`, `engine/mac-autopilot/supply-cut.prompt.md`.
- **Tick**: one run of a loop: it decides what happens next, starts detached workers and exits. Used in: `docs/adr/0001-orchestrator-is-deterministic-code.md`.
- **Unit**: one work item the unit loop runs (implement, review, self-fix, land), recorded in the unit ledger. Used in: `docs/architecture.md`.
- **Unit loop**: the loop that runs workers and owns the merge queue. Used in: `docs/architecture.md`.
- **Worker (AI 员工)**: a detached process that runs one agent CLI on one piece of work, started by a tick or by a supervisor, for any repo on any host; agent CLIs run only inside workers, never inside a tick. Avoid: 员工 alone, agent. Used in: `docs/adr/0001-orchestrator-is-deterministic-code.md`, `engine/mac-autopilot/dashboard.html`.
- **Worker round**: one attempt by a Worker to carry out its assigned task; a task may need multiple rounds before completion. Used in: `engine/bin/worker`, `docs/agents/practices.d/issue-3839-worker-round-events.md`.
