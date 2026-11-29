# Pipeline timer reconciliation runs outside the issue loop
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Engine convergence installs every listed timer not switched off through `unitgen.py`; the independent supervisor cadence runs the same reconciliation and records any timer that remains missing or inactive. When a renamed engine template and a unit already named for the destination collide, the destination-named unit wins regardless of input order.
> **Do not:** make timer health depend only on the issue loop, install a hand-written unit, or enable a timer whose switch is `off`.
> **Rejected:** keeping the check only in `run-tick.sh`, because the issue loop can be paused; a second independent implementation, because pin installation and outage repair must share the same list and switch rules.
> **Consequences:** A pin can install and enable newly listed timers immediately, while the supervisor continues repair and alerting during issue-loop pauses. Timer reconciliation runs at both cadences and remains idempotent.
> **Terms:** pipeline timer, pin convergence, issue loop, supervisor, unitgen, outage marker
