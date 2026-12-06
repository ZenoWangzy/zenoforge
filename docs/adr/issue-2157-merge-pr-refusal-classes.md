# Merge-pr refusal classes
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Engine merge refusals emit `refuse:merge-pr:<class>` after their human-readable reason. Classify `could not` and `cannot` reasons as `transient`, a receipt containing only `pending checks:` as `pending`, and every other refusal as `fix`. For a unit-owned PR, the merge lane records the class in its log and unit history; a `fix` refusal invalidates approval, stores the redacted reason as a repair hint, and keeps the unit in `repair-pending` through dispatch despite earlier same-head review approval.
> **Do not:** infer a refusal class from human wording at consumers, treat missing or failed checks as pending, or send `pending`, `transient`, or unclassified refusals to repair.
> **Rejected:** classify every incomplete CI receipt as pending, because missing and failed checks need a fix and the generic fallback does not distinguish missing from pending.
> **Terms:** merge-pr refusal, refusal class, CI receipt, merge lane

The gate writes the class as a separate stderr token so consumers can count causes without parsing the human message. The `pending` class is deliberately narrow: missing, failed, mixed and generic CI receipt refusals remain `fix`. `land-admit.sh`'s head-moved refusal maps to `transient` in the merge lane for consistent reporting, while its distinct `refuse:merge:head-moved:<sha>` token routes the unit to rereview after the PR head changes. Other transient merge races retry on later passes at the same head, at most three times before parking until that head changes. For unit-owned PRs, only `fix` starts a repair; pending checks and ordinary transient merge races remain eligible for a later merge pass.
