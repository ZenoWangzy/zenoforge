# Retro lessons without measured gain are withdrawn
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Compare the admitted matcher in equal ten-session windows around admission across engine versions; withdraw the lesson when the after count is positive and at least the before count, then record the counts, sessions and removed paths as a withdrawal event.
> **Do not:** withdraw a lesson before both windows have complete candidate coverage, or when the after count is zero
> **Rejected:** restrict both windows to the admission engine version, because upgrades can prevent the after window from ever filling
> **Terms:** admitted lesson, engine-version provenance, withdrawal event

Automated-check lessons are admitted after an event matcher passes its source and normal-session checks. Each Luna run records the live engine version, and the admission version remains provenance on the lesson and withdrawal event. The verifier applies the same matcher to equal ten-session windows around admission across engine versions. Requiring complete candidate coverage avoids a verdict from partial windows while allowing verification to continue after upgrades. A positive count that does not fall withdraws the lesson. The verifier reapplies a recorded withdrawal after checkout changes, and publishing ignores withdrawn lesson IDs, without changing evaluation cases or unrelated lessons.
