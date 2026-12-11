---- MODULE DirectPending ----
\* Issue #3518: direct-main landing request (engine/land-queue.sh, queue_direct_*) against queue_recover_direct_pending (engine/land-queue-direct.sh).
\*   L  = bash engine/land-direct-main.sh run without ZF_LAND_RESULT_DIR (no --enqueue): reserve, push, direct-landed
\*   R  = queue_recover -> queue_recover_direct_pending
\* Actions are split where the code releases the world: scan (1027-1030), fetch (1038-1042), allocator.lock recheck (1043-1063).
\* PidIsLander: land_register_post_push_range passes the lander's own "$$" and its start ticks. Before the fix it passed "$BASHPID"
\*   and a start-ticks read INSIDE $(...) subshells (land-direct-main.sh:243, 259-260 on origin/main 41587822), a dead subshell: FALSE.
\* Line numbers below are those of origin/main 41587822, before the move of the recovery functions to land-queue-direct.sh.
EXTENDS Naturals

CONSTANTS
  PidIsLander,      \* the lander_pid/lander_start_ticks in the request name the live lander (FALSE = before the fix)
  RecheckUnderLock, \* recovery rechecks pid and state after taking allocator.lock (code: TRUE, 1049-1058)
  CheckAncestor     \* recovery decides landed vs cancelled from origin/main containing head (code: TRUE, 1059)

VARIABLES dstate, lphase, lalive, pushed, rphase, seenMain, gen, scanGen  \* gen: which lander (pid, start ticks) the request records
vars == <<dstate, lphase, lalive, pushed, rphase, seenMain, gen, scanGen>>

TypeOK == /\ dstate \in {"none", "pending", "landed", "cancelled"}
          /\ lphase \in {"idle", "reserved", "pushed", "done", "refused", "dead"}
          /\ lalive \in BOOLEAN /\ pushed \in BOOLEAN
          /\ rphase \in {"idle", "scanned", "fetched"} /\ seenMain \in BOOLEAN /\ gen \in 0..3 /\ scanGen \in 0..3

Init == /\ dstate = "none" /\ lphase = "idle" /\ lalive = TRUE /\ pushed = FALSE
        /\ rphase = "idle" /\ seenMain = FALSE /\ gen = 0 /\ scanGen = 0

\* queue_lander_process_matches (1016-1021): pid live and start ticks equal.
Matches == PidIsLander /\ lalive

\* queue_direct_reserve (628-706): request file written with state direct-pending-push (691, 696).
LReserve == /\ lphase = "idle" /\ dstate = "none"
            /\ dstate' = "pending" /\ lphase' = "reserved" /\ gen' = 1
            /\ UNCHANGED <<lalive, pushed, rphase, seenMain, scanGen>>

\* land_direct_main_push: land_git_network push origin HEAD:main (land-direct-main-push.sh).
LPush == /\ lphase = "reserved"
         /\ pushed' = TRUE /\ lphase' = "pushed"
         /\ UNCHANGED <<dstate, lalive, rphase, seenMain, gen, scanGen>>

\* queue_direct_landed (708-740): accepts direct-pending-push or landed, else return 2 (715); the lander then exits 1 (push.sh).
LAck == /\ lphase = "pushed"
        /\ IF dstate \in {"pending", "landed"}
              THEN dstate' = "landed" /\ lphase' = "done"
              ELSE UNCHANGED dstate /\ lphase' = "refused"
        /\ lalive' = FALSE
        /\ UNCHANGED <<pushed, rphase, seenMain, gen, scanGen>>

\* lander killed (unit stop, host crash) anywhere between reserve and ack.
LCrash == /\ lphase \in {"reserved", "pushed"}
          /\ lphase' = "dead" /\ lalive' = FALSE
          /\ UNCHANGED <<dstate, pushed, rphase, seenMain, gen, scanGen>>

\* A retry lander reserves the same base..head: queue_direct_reserve finds the pending request, its recorded lander is dead,
\* and rewrites lander_pid/lander_start_ticks under allocator.lock (642-666).
LTakeover == /\ lphase = "dead" /\ dstate = "pending" /\ gen < 3
             /\ lphase' = "reserved" /\ lalive' = TRUE /\ gen' = gen + 1
             /\ UNCHANGED <<dstate, pushed, rphase, seenMain, scanGen>>

\* queue_recover_direct_pending 1027-1030: state direct-pending-push and lander does not match.
RScan == /\ rphase = "idle" /\ dstate = "pending" /\ ~Matches
         /\ rphase' = "scanned" /\ scanGen' = gen   \* scan_pid / scan_ticks (1031-1032)
         /\ UNCHANGED <<dstate, lphase, lalive, pushed, seenMain, gen>>

\* queue_fetch_main (1038) then origin/main read (1042), both before allocator.lock (1043).
RFetch == /\ rphase = "scanned"
          /\ seenMain' = pushed /\ rphase' = "fetched"
          /\ UNCHANGED <<dstate, lphase, lalive, pushed, gen, scanGen>>

\* flock allocator.lock, recheck (1049-1058), then 1059-1062 landed or cancelled.
RDecide == /\ rphase = "fetched"
           /\ rphase' = "idle"
           /\ IF RecheckUnderLock /\ ~(dstate = "pending" /\ gen = scanGen /\ ~Matches)
                 THEN UNCHANGED <<dstate, seenMain>>
                 ELSE IF (seenMain \/ ~CheckAncestor)
                         THEN dstate' = (IF dstate \in {"pending", "landed"} THEN "landed" ELSE dstate) /\ UNCHANGED seenMain
                         ELSE dstate' = (IF dstate = "pending" THEN "cancelled" ELSE dstate) /\ UNCHANGED seenMain
           /\ UNCHANGED <<lphase, lalive, pushed, gen, scanGen>>

Next == LReserve \/ LTakeover \/ LPush \/ LAck \/ LCrash \/ RScan \/ RFetch \/ RDecide \/ UNCHANGED vars  \* stutter: terminal states are not deadlocks
Spec == Init /\ [][Next]_vars

\* A request cancelled as "interrupted before push reached origin/main" while the commit is on origin/main.
CancelNeverPushed == dstate = "cancelled" => ~pushed
\* A request landed although nothing reached origin/main.
LandedImpliesPushed == dstate = "landed" => pushed
\* The live lander is never told its own request is not pending after its push.
LanderAckAccepted == lphase # "refused"
====
