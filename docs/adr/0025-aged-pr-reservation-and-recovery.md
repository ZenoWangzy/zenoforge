# Reserve aged PR work before GitHub writes
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Persist a reservation under the scheduler lock before closing an aged PR or replacing its issue. Intake, worker dispatch, CI admission and the merge lane honor that reservation. A waiting reservation stops new admissions and asks existing passes to yield between candidates while the scheduler lock is free. Create a replacement on hold, close the original work, then release it to the runnable lane. Record progress and retry unfinished reservations on the next tick.
> **Do not:** make an aged-PR GitHub write under the scheduler lock, or make a replacement runnable before the original work is retired.
> **Rejected:** Release the scheduler lock and rely on revalidation after the write. Refill can start a PR during its close, and an interrupted create can otherwise leave two runnable issues.
> **Consequences:** A slow in-flight admission can defer reservation to the next tick; the writer turn and PR revalidation briefly defer new admissions. A lost issue-create response is reconciled against the repository's issue list; if the outcome is still uncertain, any extra replacement remains on hold.
> **Terms:** aged PR, scheduler lock, refill, reservation, recovery, issue creation

See [issue #1966](https://github.com/ZenoWangzy/zenoforge/issues/1966) and [PR #1363](https://github.com/ZenoWangzy/zenoforge/pull/1363).
