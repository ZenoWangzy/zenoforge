# ADR number allocation spans open PRs
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Workers run `node tools/next-adr-number.mjs` to allocate one number above the highest numbered ADR on `origin/main` and in every open PR.
> **Do not:** choose the next ADR number by scanning `origin/main` alone or use a shared mutable counter.
> **Rejected:** renumber a colliding ADR during merge, because workers can choose a free number before opening their PR.
> **Terms:** ADR number, allocator, open PR, `origin/main`

The allocator reads the repository's numbered ADR paths and open PR file lists through the authenticated GitHub CLI. It prints a four-digit number for the worker to use in the new ADR filename, so concurrent workers see each other's claims before they open PRs.
