# ADR 0021: PR failed and cancelled runner share uses job time
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Measure failed and cancelled PR CI runner time as the share of all PR CI runner time, using `pull_request` and `pull_request_target` jobs. Keep the healthy bound at 20%; use 100%, the metric's maximum, as the unhealthy bound.
> **Do not:** count non-PR workflows, or round job time to whole minutes before aggregating.
> **Rejected:** count a failed workflow as wholly wasted; successful jobs in that workflow still consume useful runner time.
> **Consequences:** `ci_spend.py` reports the share from per-job runner seconds; values above 20% remain visible in the scorecard even when they are below 100%.
> **Terms:** PR CI, runner minutes, failed job, cancelled job, node health
