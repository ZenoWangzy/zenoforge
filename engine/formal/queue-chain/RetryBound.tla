---- MODULE RetryBound ----
EXTENDS Naturals

\* Three retry loops on one unit, each with a counter and a cap in the code:
\*   recut: route_to_recut / recut_loop_limit_reached / recut_loop_hold (engine/lib.d/recut.sh)
\*   self_fix: self_check_harvest counts self_check_fixes (engine/mac-autopilot/scheduler.d/self-check.sh)
\*   repair: repair_cap_admission (engine/mac-autopilot/scheduler.d/stop-loss.sh)
\* steps bounds the run so a broken variant, which has no cap, still has a finite state space.
CONSTANTS RecutLimit, RecutCheck, FixLimit, FixCheck, RepairCap, RepairCapCheck, Horizon

VARIABLES recut, held, fixes, repairs, hardEsc, hardAtt, sup, steps

vars == <<recut, held, fixes, repairs, hardEsc, hardAtt, sup, steps>>

Init == /\ recut = 0 /\ held = FALSE /\ fixes = 0
        /\ repairs = 0 /\ hardEsc = FALSE /\ hardAtt = 0 /\ sup = FALSE
        /\ steps = 0

Tick == steps' = steps + 1

RouteRecut ==
  /\ ~held
  /\ IF RecutCheck /\ recut + 1 >= RecutLimit
       THEN held' = TRUE /\ recut' = recut
       ELSE held' = held /\ recut' = recut + 1
  /\ UNCHANGED <<fixes, repairs, hardEsc, hardAtt, sup>>
  /\ Tick

HoldExpires ==
  /\ held
  /\ held' = FALSE
  /\ UNCHANGED <<recut, fixes, repairs, hardEsc, hardAtt, sup>>
  /\ Tick

RecutRuling ==
  /\ (recut > 0 \/ held)
  /\ recut' = 0 /\ held' = FALSE
  /\ UNCHANGED <<fixes, repairs, hardEsc, hardAtt, sup>>
  /\ Tick

SelfFix ==
  /\ (~FixCheck \/ fixes < FixLimit)
  /\ fixes' = fixes + 1
  /\ UNCHANGED <<recut, held, repairs, hardEsc, hardAtt, sup>>
  /\ Tick

ReviewReset ==
  /\ fixes > 0
  /\ fixes' = 0
  /\ UNCHANGED <<recut, held, repairs, hardEsc, hardAtt, sup>>
  /\ Tick

PlainStart ==
  /\ repairs' = repairs + 1
  /\ hardAtt' = IF hardEsc THEN hardAtt + 1 ELSE hardAtt
  /\ UNCHANGED <<recut, held, fixes, hardEsc, sup>>
  /\ Tick

HardStart ==
  /\ repairs' = repairs + 1
  /\ hardEsc' = TRUE
  /\ hardAtt' = hardAtt + 1
  /\ UNCHANGED <<recut, held, fixes, sup>>
  /\ Tick

ToSupervisor ==
  /\ sup' = TRUE
  /\ UNCHANGED <<recut, held, fixes, repairs, hardEsc, hardAtt>>
  /\ Tick

RepairStart ==
  /\ ~sup
  /\ \/ ~RepairCapCheck /\ PlainStart
     \/ RepairCapCheck /\ repairs < RepairCap /\ PlainStart
     \/ RepairCapCheck /\ repairs >= RepairCap /\ ~(hardEsc /\ hardAtt > 0) /\ (HardStart \/ ToSupervisor)
     \/ RepairCapCheck /\ repairs >= RepairCap /\ hardEsc /\ hardAtt > 0 /\ ToSupervisor

SupervisorRuling ==
  /\ (repairs > 0 \/ sup)
  /\ repairs' = 0 /\ hardEsc' = FALSE /\ hardAtt' = 0 /\ sup' = FALSE
  /\ UNCHANGED <<recut, held, fixes>>
  /\ Tick

Next == RouteRecut \/ HoldExpires \/ RecutRuling \/ SelfFix \/ ReviewReset \/ RepairStart \/ SupervisorRuling

Spec == Init /\ [][Next]_vars

StepBound == steps <= Horizon

RecutBounded == recut < RecutLimit
SelfFixBounded == fixes <= FixLimit
RepairBounded == repairs <= RepairCap + 1
====
