---- MODULE WaitCycle ----
EXTENDS Naturals, FiniteSets

\* Units parked in blocked-external wait on a predecessor issue (blocked_on). With nothing delivered,
\* a cycle of waits has no releasing event unless release_dependency_blocks_pass breaks it:
\*   2-cycle: DEP_BLOCKED_PAIR_COUNTS path, dependencies.sh (unblock_unit, or to_supervisor for the higher issue)
\*   3+ cycle: dep_cycle_handoffs / dep_cycle_visit, the highest issue in the component goes to the arbiter
CONSTANTS Issues, PairBreak, CycleHandoff

VARIABLES blockedOn, ran

vars == <<blockedOn, ran>>

N == Cardinality(Issues)

RECURSIVE Walk(_, _, _)
Walk(f, i, k) == IF k = 0 THEN i ELSE IF f[i] = 0 THEN 0 ELSE Walk(f, f[i], k - 1)

Lens(f, i) == {k \in 1..N : Walk(f, i, k) = i}

OnCycle(f, i) == Lens(f, i) # {}

CycleLen(f, i) == CHOOSE k \in Lens(f, i) : \A j \in Lens(f, i) : k <= j

CycleNodes(f, i) == {j \in Issues : OnCycle(f, j) /\ \E k \in 1..N : Walk(f, i, k) = j}

Chosen(f, i) == CHOOSE m \in CycleNodes(f, i) : \A j \in CycleNodes(f, i) : j <= m

Breaks(f, i) ==
  /\ OnCycle(f, i)
  /\ i = Chosen(f, i)
  /\ \/ CycleLen(f, i) = 2 /\ PairBreak
     \/ CycleLen(f, i) >= 3 /\ CycleHandoff

Init == /\ blockedOn \in [Issues -> Issues \cup {0}]
        /\ \A i \in Issues : blockedOn[i] # i
        /\ ran = FALSE

Pass == /\ ~ran
        /\ blockedOn' = [i \in Issues |-> IF Breaks(blockedOn, i) THEN 0 ELSE blockedOn[i]]
        /\ ran' = TRUE

Spec == Init /\ [][Pass]_vars

EveryCycleBroken == ran => \A i \in Issues : ~OnCycle(blockedOn, i)
====
