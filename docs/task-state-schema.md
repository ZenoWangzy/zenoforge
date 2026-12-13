# Task state schema

The task store lives at `$AGENT_HOME/task-state/<task id>/`. Each task has one current `task.json` record and an `events.jsonl` history. Records use `schema_version: 1`; readers refuse other versions. Unknown fields are additive and ignored.

`task.json` contains `id`, `goal`, `done_when`, `owner`, `stage`, `blocker`, and `next_step`. A task is active until its stage is `done` or `cancelled`. The event log contains `handoff` records (`from`, `to`, `reason`, `next_step`) and `decision` records (`decision`, `by`, `why`); event order is append order.

Run `node engine/task-state.mjs resume "$AGENT_HOME/task-state" [key]` to print the active tasks with their latest handoff and decision. With a key, only the tasks whose id equals the key or prefixes it (`<id>-`) are printed when any match. Output stops at 64 KiB and ends with a count of the tasks not shown. An empty store prints `No active tasks.`. `engine/bin/luna` runs this command with its run key for each new session and prepends the result to the agent prompt, so recovery does not depend on a previous session id.
