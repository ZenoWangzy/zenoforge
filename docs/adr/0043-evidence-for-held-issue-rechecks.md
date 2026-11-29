# Evidence for held issue rechecks
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Re-check free-text holds from observable condition changes and forward holds without a recent result to the supervisor after 24 hours. Record dated evidence on the issue when an observed condition clears.
> **Do not:** conclude an issue, release an unrelated hold, or claim an unavailable condition has cleared from an incomplete signal.
> **Rejected:** Treat every reference to a pause or closed dependency as proof that all remaining issue work is done; a cleared condition can expose more work.
> **Consequences:** Conditions with no configured signal need a supervisor re-check. An absent target pause marker is evidence only when its configured parent directory is readable.
> **Terms:** issue loop, hold, condition, re-check, head-watch

See [issue #2015](https://github.com/ZenoWangzy/zenoforge/issues/2015).
