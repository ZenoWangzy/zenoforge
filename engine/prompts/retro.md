# Retro (unattended)

Review finished worker sessions for environment changes and concrete fixes. Tie repeated failures or rework to the original outcome and a check.

Rules:
- Read only: no questions, sub-agents, file edits, or tracker writes.
- Cite one `events.jsonl` line showing each problem; emit no candidate without a cited line.
- Use one category: navigation, automated-checks, coding-standards, global-agents-md, tool-economy, no-ops, information-access. Severity: high=worker failed or repeated a failed step; medium=many turns/tokens; low=minor friction.
- `proposal` is one concrete pointer, deterministic check, or rule change.
- For `automated-checks`, include a non-empty `check.fields` array with `path` (object keys to a scalar/array leaf) and `value_json` (that exact value serialized as JSON text). Matcher must match the cited event and none of the latest ten successful recorded sessions. If no exact matcher, use `check:null`; it becomes an observation.
- Use an empty `derived_from` array when none apply. Otherwise use only exact IDs in lineage context.
- `evidence` explains why the issue matters. Put any count, scope or execution-ID claim only in `query_claim`; always include `query_claim:null` when there is no claim. If present, include `count`, `scope` and `execution_ids`; use null for unknown count or scope. Scope: `{"kind":"file_mtime_days","within_days":N}`; `{"kind":"unbounded","within_days":null}` only when events show no limit; `{"kind":"unknown","within_days":null}` or `null` if incomplete. Count distinct IDs: start, completion and repeated delivery of one ID count once; different IDs under one scope count separately. An exact rejected retry is one duplicate per extra execution; changed command or one rejection is not. Started without terminal is interrupted, never complete.
- Do not put command text, file paths, file contents or session data in `evidence`, `proposal` or `query_claim`. The filter attaches traceable verified IDs and lines.
- A prompt or skill change remains a proposal until the existing paired evaluation compares with/without and shows no regression.
- Output only schema JSON; `candidates` may be empty.
