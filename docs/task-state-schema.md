# Task state schema

The task store lives at `$AGENT_HOME/task-state/<task id>/`. Each task has one current `task.json` record and an `events.jsonl` history. Records use `schema_version: 1`; readers refuse other versions. Unknown fields are additive and ignored.

`task.json` contains `id`, `goal`, `done_when`, `owner`, `stage`, `blocker`, and `next_step`. A task is active until its stage is `done` or `cancelled`. The event log contains `handoff` records (`from`, `to`, `reason`, `next_step`) and `decision` records (`decision`, `by`, `why`); event order is append order.

Run `node engine/task-state.mjs resume "$AGENT_HOME/task-state"` to print all active tasks with their latest handoff and decision. An empty store prints `No active tasks.`. Passing task IDs filters the output; a filtered call with no match prints nothing. `engine/bin/luna` passes the worker key and issue IDs from the key and brief, includes matching task details, and represents other active tasks only by count. When nothing matches, Luna leaves the prompt unchanged.
