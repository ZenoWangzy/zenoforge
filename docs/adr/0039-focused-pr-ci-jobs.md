# Focused PR CI reserves macOS coverage for main
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** PR engine-tests runs only the focused selection, spread across at most two Linux suite jobs. The macOS smoke and contract jobs run on main. Main engine-tests shard selection follows ADR 0069.
> **Do not:** start the full suite matrix or unconditional macOS jobs for a PR.
> **Rejected:** Run every platform job on each PR, because runner slots were the measured constraint and these jobs ran even for unrelated changes.
> **Consequences:** A platform-specific regression can first appear on main. The main workflow retains the macOS checks; main verdict availability and shard cost follow ADR 0069, and PR suite queue wait must be observed after the pin.
> **Terms:** focused selection, suite job, job queue wait, main verdict

See [issue #1987](https://github.com/ZenoWangzy/zenoforge/issues/1987). Main engine-tests shard selection is recorded in [ADR 0069](0069-issue-2653-main-push-selected-shards.md).
