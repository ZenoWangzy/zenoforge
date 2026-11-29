# Share the scheduler model override with triage
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** The unit loop publishes its `CODEX_MODEL` value in its per-target runtime directory. The issue loop reads it for triage only while the publisher's process identity and host boot still match, and forwards it to the transient triage unit.
> **Do not:** source the snapshot as shell, use a stale snapshot, or change the system-wide service environment.
> **Rejected:** separate overrides on the two services, which leave triage on the old model when only the scheduler is changed; a global service-manager setting, which affects unrelated units.
> **Consequences:** A restart publishes the new value, including an empty value when the override is removed. Both loops must use the same per-target runtime directory.
> **Terms:** unit loop, issue loop, model override, detached worker
