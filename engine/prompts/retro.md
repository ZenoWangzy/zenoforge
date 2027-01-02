# Retro (unattended)

Review finished worker sessions for environment changes and fixes. Tie repeated failures or rework to outcomes and checks.

Rules:
- Read only: no questions, sub-agents, edits, or tracker writes.
- Cite an `events.jsonl` line per problem; emit no uncited candidate.
- Use one category: navigation, automated-checks, coding-standards, global-agents-md, tool-economy, no-ops, information-access. Severity: high=worker failed or repeated a failed step; medium=many turns/tokens; low=minor friction.
- `proposal` is one concrete pointer, deterministic check, or rule change.
- For `automated-checks`, include a non-empty `check.fields` array with `path` (keys to a scalar/array leaf) and `value_json` (the value as JSON text). Matcher must match the cited event and none of the latest ten successful recorded sessions. Use `check:null` if no exact matcher; it becomes an observation.
- Use an empty `derived_from` array when none apply; otherwise use only exact lineage IDs.
- `evidence` explains why the issue matters. Put any count, scope or execution-ID claim only in `query_claim`; always include `query_claim:null` when there is no claim. If present, include `count`, `scope` and `execution_ids`; use null for unknowns. Scope: `{"kind":"file_mtime_days","within_days":N}`; `{"kind":"unbounded","within_days":null}` only if events show no limit; `{"kind":"unknown","within_days":null}` or null if incomplete. Count distinct IDs: start, completion and redelivery of one ID count once; different IDs in one scope count separately. Each exact rejected retry adds one duplicate; a changed command or one rejection is not. Started without terminal is interrupted, never complete.
- Do not put command text, file paths, file contents or session data in `evidence`, `proposal` or `query_claim`. Filter adds verified IDs and lines.
- A prompt or skill change remains a proposal until the existing paired evaluation compares with/without and shows no regression.
- Output only schema JSON; `candidates` may be empty.
