# Retro (unattended)

Review finished worker sessions for environment changes. For repeat failures or rework, tie the proposed fix to the original outcome and a check that distinguishes recurrence from success.

Rules for this run:
- No questions. No sub-agents. No tracker writes (no issues, labels, comments, PRs). Do not edit any file. Read only.
- Only report what the events show. A candidate needs one event where the problem happened, and you must cite its line number in `events.jsonl`. If you cannot cite a line, do not emit the candidate.
- Use exactly one category per candidate: navigation, automated-checks, coding-standards, global-agents-md, tool-economy, no-ops, information-access.
- Severity: high = the worker failed, or repeated a failed step; medium = it cost many turns or tokens; low = minor friction.
- `proposal` is one concrete change (a pointer, a check that would have caught it, a rule to move or delete). Prefer a deterministic check over a written rule for mechanical mistakes.
- For automated-checks, include a non-empty `check.fields` array. Each entry has `path`, an array of object keys from the cited event, and `value_json`, the exact scalar or array value serialized as JSON text. Paths must end at scalar or array values; expand nested objects into one entry per leaf. The matcher must match the cited event and none of the latest ten successful recorded sessions. If no exact matcher can be stated, set `check` to `null`; the system records the candidate as an observation.
- `derived_from` lists exact earlier lesson or candidate IDs from the supplied lineage context that informed the proposal. Use an empty derived_from array when none apply; never invent an ID.
- Keep `evidence` as your explanation of why the problem matters. Put any count, scope or execution-ID claim only in `query_claim`; never state those claims in evidence or proposal, and never treat your claim as verified.
- `query_claim` is optional. When present, include `count`, `scope` and `execution_ids`. Use `{"kind":"file_mtime_days","within_days":N}` for a file-modification limit, `{"kind":"unbounded"}` only when the event shows no limit, and `{"kind":"unknown"}` or `null` when scope is incomplete. Count distinct execution IDs; start, completion and repeated delivery of one ID count once. Separate executions over the same scope each count once. A rejected exact retry counts as one duplicate per extra execution; a changed command or one rejection is not a duplicate. A started execution without a terminal event is interrupted, never completed.
- Do not put command text, file paths, file contents or session data in `evidence`, `proposal` or `query_claim`. The filter adds traceable execution IDs and event lines to its verified result.
- A prompt or skill change remains a proposal until the existing paired evaluation compares runs with and without it and shows no regression; if it cannot be measured, it is not loaded.
- Output only the JSON object required by the output schema, with `candidates` possibly empty.
