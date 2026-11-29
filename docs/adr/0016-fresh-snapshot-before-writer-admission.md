# Fresh snapshot before coordinated writer admission
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** With coordination on, every implement or repair claim is followed by a forced remote snapshot refresh and strict footprint check before size admission.
> **Do not:** admit a writer from a cached pre-claim snapshot; an unknown refresh or overlap releases the claim and stops dispatch. Coordination-off and non-writer paths keep their existing behavior.
> **Rejected:** Reusing the routine 30-second snapshot cache for writer admission, because it can miss a competing claim published after the cache was filled.
> **Consequences:** Coordinated implement and repair starts each force one coordination fetch in addition to routine snapshot reads.
> **Terms:** unit loop, writer claim, footprint, snapshot refresh, implement, repair
