# Preserve completed pages when GitHub reads fall back to REST
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** After two GraphQL gateway failures, read equivalent issue and PR data through REST. When continuing a paginated search, compare the REST prefix with the pages already returned before using its remaining rows. Record a successful fallback as one successful call-site measurement tagged `fallback`. Preserve retries for other transient reads and record a timeout fault only after the read fails.
> **Do not:** Interpret an opaque GraphQL cursor as a REST page number, treat an incomplete or mismatched read as an empty result, or retry mutations.
> **Rejected:** Append a REST page using a guessed cursor offset; concurrent changes or different ordering could hide or duplicate issues and PRs.
> **Consequences:** Fallback may reread earlier pages and use more REST requests. If continuity or an equivalent result cannot be established, the read remains unavailable.
> **Terms:** GraphQL gateway, REST fallback, pagination continuity, gh call-site measurement
