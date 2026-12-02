# Roadmap placement retries keep one bounded outcome
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Roadmap issue creation stores one atomic per-issue placement outcome under the agent night state. The outcome names the parent and milestone steps, records the incomplete step before returning a failure, and records completion only after both writes succeed.
> **Do not:** Repost a native parent edge from a stale tree or temporary cache, or change the issue's triage or ready label while placement is incomplete.
> **Rejected:** Keep only the per-tick linked and placed ledgers. A temporary cache is removed after create, so a later retry cannot know that the native parent edge already succeeded before a milestone write failed.
> **Consequences:** A retry reads the durable outcome and performs only the incomplete placement write. Each issue has one bounded JSON record; a completed record makes later placement calls no-ops.
> **Terms:** roadmap issue, native parent, milestone, placement outcome, retry

See [issue #2278](https://github.com/ZenoWangzy/zenoforge/issues/2278).
