# Release lane acquisition waits through lease takeover
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** The release service defaults its lane acquisition wait to the configured coordination lease duration. `ZF_COORD_RELEASE_LANE_WAIT_SECONDS` remains an explicit override.
> **Do not:** Default the coordinated release lane to fail after one held response; repeated observations of the same claim are needed through the lease window for takeover.
> **Rejected:** Relying on another scheduler tick after a failed acquire; the local release marker delays that retry beyond the observation window.
> **Terms:** release lane, lease takeover, `COORD_LEASE_SECONDS`, `ZF_COORD_RELEASE_LANE_WAIT_SECONDS`

The release service owns its retry loop while it waits for the lane. This keeps observations of a dead holder continuous until the configured lease expires, while the local active-unit check prevents another release service from starting on the same host.

Sources: [issue #1837](https://github.com/ZenoWangzy/zenoforge/issues/1837), [distributed coordination design, section 4.8](../design/DISTRIBUTED.md#48-lanes-events-and-caps)
