# GitHub fetch attribution uses the existing measurement window

> **Decision:** When the existing `gh.on` measurement window is enabled, GitHub API calls and bounded Git fetch attempts use the same measurement log. API rows keep the process scope, caller, normalized endpoint, cache state and response bytes; fetch rows add the refspec and packfile bytes observed by `GIT_TRACE_PACKFILE`. The fetcher report ranks scope and caller pairs by downloaded bytes, requests and repeated normalized paths. The read cache defaults to 60 seconds, the dispatch station's normal cadence, and remains capped at 60 seconds. No new daemon or always-on sampler is introduced.
> **Status:** accepted
> **Terms:** GitHub fetch, measurement window, process scope, cache hit, repeated path, packfile bytes

The host traffic monitor already provides destination totals and scope samplers. The repository-side rows fill the process-to-fetcher join during the same opt-in window. A cache hit reports the cached body size for response accounting but contributes zero downloaded bytes to the fetcher report. A Git fetch row measures the packfile payload; protocol overhead remains in the host monitor's destination total.
