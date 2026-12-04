# Dispatch pass lease keeps the step lock short
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** A dispatch pass takes a nonblocking pass lease, then releases the dispatch step lock before GitHub calls. The pass lease prevents full ticks, refills and the dispatch station from running overlapping dispatch passes.
> **Do not:** hold the dispatch step lock or scheduler ledger lock across GitHub calls, or wait for a busy pass lease.
> **Rejected:** Use the dispatch step lock as the mutex for the whole pass. Slow GitHub calls would block unrelated scheduler work that needs the step lock.
> **Consequences:** A competing dispatch skips and increments the existing skip count. Other scheduler work can acquire the step lock while GitHub calls are running; detached workers close the inherited pass-lock descriptor.
> **Terms:** unit loop, dispatch pass, dispatch pass lease, step lock, refill

See [issue #2163](https://github.com/ZenoWangzy/zenoforge/issues/2163).
