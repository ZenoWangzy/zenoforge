# Independent entries avoid shared index conflicts
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** New ADRs use issue-prefixed filenames and derive index rows from their headers; practices and size baselines use independent per-entry files. The merge lane resolves conflicting additions of distinct health rows on eligible factory-owned branches.
> **Do not:** commit a generated index, reuse the same entry path for unrelated work, or automatically resolve health-row edits or duplicate metric IDs.
> **Rejected:** rely on a repository merge driver for GitHub mergeability, or remove protection from the health standards document.
> **Terms:** ADR, practice, health row, size baseline, merge lane

The existing numbered ADRs and baseline remain readable. New practice fragments link to their ADR; the practices check renders both indexes and verifies each ADR has exactly one link in each. A size fragment overrides the legacy entry for its source path. Numbered ADRs still follow the existing reservation check.

The protected health document remains the source for health rows. On the first conflict confined to that file, the lane accepts only added table rows with different metric IDs on the two sides. Existing ownership and resolution limits apply: the branch must be an agent branch and not supervisor-owned. Other changes follow the ordinary repair path. The lane updates the PR head, clears approval, and returns it for review.
