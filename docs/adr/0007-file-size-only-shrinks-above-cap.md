# File size only shrinks above the cap
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** A source file over 80,000 bytes may shrink but not grow, and a new file stays at or under 80,000 bytes; `tools/size-ratchet.sh` enforces it.
> **Do not:** grow a source file that is already over 80,000 bytes; add a new file over 80,000 bytes
> **Rejected:** none stated
> **Terms:** enforced rules, size ratchet, cap, shrink, `tools/size-ratchet.sh`

AGENTS.md lists four rules that every change meets. One is that a source file over 80,000 bytes may shrink but not grow, and a new file stays at or under 80,000 bytes, enforced by `tools/size-ratchet.sh`. The script sets `CAP=80000`, measures with `wc -c`, and stores byte baselines in `tools/size-baseline.txt` and `tools/size-baseline.d/`.

## Consequences
- A change that adds bytes to an oversized file fails the ratchet.
- Engine merges also need a green test receipt for the PR head (AGENTS.md, "Engine PR merges"), so this rule sits beside the receipt rule rather than replacing it.

Sources: AGENTS.md#enforced-rules, AGENTS.md#engine-pr-merges, tools/size-ratchet.sh
