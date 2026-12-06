# Advisor tick state scans use one interpreter process
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Scan state JSON files in one Python process for provider-job ids and pending advisor verdicts. Preserve each caller's match condition, skip unreadable or malformed files, and keep numeric ordering.
> **Do not:** spawn `jq` once for every state file during each advisor tick, or make one corrupt file abort the full state scan.
> **Rejected:** slurp every file into one `jq` invocation, because a single malformed file would make all other state unreadable.
> **Consequences:** Each scan still reads the state directory, but it avoids thousands of per-file process launches. The advisor tick calls these scans after candidate selection and before batch launch.
> **Terms:** advisor tick, state scan, provider job, pending verdict

See [issue #2075](https://github.com/ZenoWangzy/zenoforge/issues/2075).
