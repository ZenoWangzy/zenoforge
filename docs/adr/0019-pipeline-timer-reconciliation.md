# Pipeline timer reconciliation runs outside the issue loop
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Engine convergence installs every listed timer not switched off through `unitgen.py`; it enables a timer when its unit file was absent before installation or a failed first-enable attempt is still pending. Pending first-enable state is host-owned and cleared once the timer is active or masked. Existing unit files retain their `is-enabled` state: disabled timers stay disabled unless first-enable state is pending, while enabled but inactive timers are started and reported through the independent supervisor cadence. When a renamed engine template and a unit already named for the destination collide, the destination-named unit wins regardless of input order.
> **Do not:** make timer health depend only on the issue loop, install a hand-written unit, or enable a timer whose switch is `off`.
> **Rejected:** keeping the check only in `run-tick.sh`, because the issue loop can be paused; a second independent implementation, because pin installation and outage repair must share the same list and switch rules.
> **Consequences:** A pin can install and enable newly added unit files immediately without overriding an operator-disabled timer. A failed first enable remains eligible for retry across ticks. The supervisor continues repair and alerting for enabled but inactive timers during issue-loop pauses. Timer reconciliation runs at both cadences and remains idempotent.
> **Terms:** pipeline timer, pin convergence, issue loop, supervisor, unitgen, outage marker
