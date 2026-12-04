# PR CI wall percentiles require five samples
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Write PR CI wall p50 and p90 to `ci-spend.json` only when at least five completed `pull_request` or `pull_request_target` runs have valid timestamps; below five, the sampler prints observed percentiles for diagnosis while the scorecard receives null values.
> **Do not:** treat low-sample sampler output as a scorecard value or include push runs in the PR sample.
> **Terms:** PR CI wall time, p50, p90, sample threshold
