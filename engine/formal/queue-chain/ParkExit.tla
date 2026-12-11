---- MODULE ParkExit ----
EXTENDS Naturals

\* A unit that waits on a predecessor which can never deliver (dep_predecessor_dead, scheduler.d/dependencies-dead-root.sh:2).
\* dep_dead_sweep (scheduler.d/dependencies.sh:625-642) handles it in three steps: the first sweep proves the predecessor dead and
\* asks the arbiter, the second releases the unit once (dep_stop_waiting), and when the worker blocks on the same dead predecessor again
\* the third parks it with parked_reason dep-dead-repeat. dep_dead_unpark (dependencies.sh:643-661) releases that park only when the
\* predecessor is delivered. EscalateOnRepeatPark is the design where the park also asks the supervisor (to_supervisor) for a ruling.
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
