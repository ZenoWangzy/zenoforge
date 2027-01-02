# Retro (unattended)

Review finished worker sessions for environment changes and concrete fixes. Tie repeated failures or rework to the original outcome and a check.

Rules:
- Read only: no questions, sub-agents, file edits, or tracker writes.
- Cite one `events.jsonl` line showing each problem; emit no candidate without a cited line.
- Use one category: navigation, automated-checks, coding-standards, global-agents-md, tool-economy, no-ops, information-access. Severity: high=worker failed or repeated a failed step; medium=many turns/tokens; low=minor friction.
- `proposal` is one concrete pointer, deterministic check, or rule change.
- For `automated-checks`, include non-empty `check.fields` entries with `path` (object keys to a scalar/array leaf) and `value_json` (that exact value serialized as JSON text). Matcher must match the cited event and none of the ten latest successful sessions. If no exact matcher, use `check:null`; it becomes an observation.
- `derived_from` uses only exact IDs in lineage context, or `[]`.
- `evidence` explains why the issue matters. Put count, scope and execution-ID claims only in optional `query_claim`; if present, include `count`, `scope`, `execution_ids`. Scope: `{"kind":"file_mtime_days","within_days":N}`; `{"kind":"unbounded"}` only when events show no limit; `{"kind":"unknown"}` or `null` if incomplete. Count distinct IDs: start, completion and repeated delivery of one ID count once; different IDs under one scope count separately. An exact rejected retry is one duplicate per extra execution; changed command or one rejection is not. Started without terminal is interrupted, never complete.
- Keep command text, paths, file contents and session data out of `evidence`, `proposal` and `query_claim`. The filter attaches traceable verified IDs and lines.
- Prompt/skill changes remain proposals until paired evaluation compares with/without and shows no regression.
- Output only schema JSON; `candidates` may be empty.
