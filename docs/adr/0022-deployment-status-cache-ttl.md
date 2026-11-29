# Deployment status reads use a bounded cache
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Dashboard and queue-reconcile reads cache production deployment status arrays for 300 seconds by repository and deployment ID.
> **Do not:** cache success forever or share a status snapshot across deployment IDs.
> **Rejected:** caching every status forever, because success can later become inactive; skipping the cache, because refreshes repeatedly read the same deployment statuses.
> **Consequences:** Dashboard and queue-reconcile views can reflect a status change up to five minutes late; each new deployment ID still gets a fresh status read.
> **Terms:** production deployment, deployment ID, status, in-progress, success, inactive, TTL
