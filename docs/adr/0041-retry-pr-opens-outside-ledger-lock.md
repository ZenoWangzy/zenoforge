# Reserve PR-open retries outside the ledger lock
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Reserve an owed PR-open retry in its unit under the ledger lock, retaining the report and first-hold time. Record the retry process and its start identity; other orphan-recovery passes skip a live reservation and may reclaim a dead one. Perform the retry without the ledger lock, and compare the unit and worker state under the lock before each ledger write. Reconcile an uncertain create through the existing open-PR census on the next attempt.
> **Do not:** clear the owed report before the retry completes, run its GitHub calls under the ledger lock, or overwrite a unit that changed during the unlocked work.
> **Rejected:** Release the ledger lock without a reservation. Concurrent orphan sweeps can retry the same PR open while the first create is still in flight.
> **Consequences:** A slow retry does not block other ledger users. An interrupted retry remains recoverable; when process start identity is unavailable, a live process holds the reservation until it exits. A stopped command-capped worker is blocked while its recut is in flight, and the size-recut sweep resumes reconciliation after its owner exits.
> **Terms:** PR open, orphan recovery, scheduler ledger lock, reservation, compare-and-set

See [issue #2020](https://github.com/ZenoWangzy/zenoforge/issues/2020) and [ADR-0030](0030-aged-pr-reservation-and-recovery.md).
