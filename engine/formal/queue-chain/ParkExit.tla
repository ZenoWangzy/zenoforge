---- MODULE ParkExit ----
EXTENDS Naturals

\* A unit that waits on a predecessor which can never deliver (dep_predecessor_dead, scheduler.d/dependencies-dead-root.sh:2).
\* dep_dead_sweep (scheduler.d/dependencies.sh:639-657) handles it in three steps: the first sweep proves the predecessor dead and
\* asks the arbiter, the second releases the unit once (dep_stop_waiting), and when the worker blocks on the same dead predecessor again
\* the third used to park it with parked_reason dep-dead-repeat, released only when the predecessor is delivered (#3483). Now
\* dep_dead_to_triage (dependencies.sh) sends its ticket to needs-triage with a comment, and a second block goes to to_supervisor.
\* EscalateOnRepeatPark is that exit; FALSE is the old design with only the delivery exit.
CONSTANTS EscalateOnRepeatPark

VARIABLES pred, unit, escalated

vars == <<pred, unit, escalated>>

Init == /\ pred = "live" /\ unit = "proved" /\ escalated = FALSE

Die == /\ pred = "live" /\ pred' = "dead" /\ UNCHANGED <<unit, escalated>>

Deliver == /\ pred = "live" /\ pred' = "delivered" /\ UNCHANGED <<unit, escalated>>

ReleaseDelivered == /\ pred = "delivered" /\ unit \in {"proved", "again", "parked"}
                    /\ unit' = "running" /\ UNCHANGED <<pred, escalated>>

ReleaseOnce == /\ pred = "dead" /\ unit = "proved" /\ unit' = "released" /\ UNCHANGED <<pred, escalated>>

BlockAgain == /\ unit = "released" /\ unit' = "again" /\ UNCHANGED <<pred, escalated>>

ParkRepeat == /\ pred = "dead" /\ unit = "again" /\ unit' = "parked" /\ escalated' = EscalateOnRepeatPark /\ UNCHANGED pred

Next == Die \/ Deliver \/ ReleaseDelivered \/ ReleaseOnce \/ BlockAgain \/ ParkRepeat

Spec == Init /\ [][Next]_vars

ParkedHasExit == unit = "parked" => (pred = "delivered" \/ escalated)
====
