# Bound daily traffic baseline history
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Derive traffic thresholds from up to 14 complete UTC days in the latest 30 calendar days, and require seven samples. The cap bounds each scorecard read to 30 daily files and stops old measurements from keeping a baseline active indefinitely.
> **Do not:** scan every retained traffic file or keep a baseline from outside the lookback.
> **Rejected:** scan every existing traffic file to find 14 complete days; gaps would be handled, but scorecard cost would grow with retention and an old sample could keep a baseline active indefinitely.
> **Consequences:** When fewer than seven complete records exist within 30 days, the metric stays measured-only and cannot alert. The current value still requires a complete record from the latest 14 UTC days.
> **Terms:** complete traffic day, traffic baseline, scorecard
