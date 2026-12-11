---- MODULE LandQueue ----
\* Land queue request (engine/land-queue.sh) under queue_run (one per ticket, in a systemd unit) and queue_recover (a periodic tick).
\* Issue #3519: origin/main unreadable after the lander pushed must leave the request unknown (queued for retry), never failed.
\* Line numbers in the comments are those of origin/main 41587822, before the fix; the fix is queue_push_possible in
\* engine/land-queue-direct.sh and its three uses in queue_run and queue_retry_transient_lander_failure.
EXTENDS Naturals, FiniteSets

CONSTANTS
  Procs,              \* queue_run processes that systemd could start for the ticket (unit name zf-land-direct-main-<ticket>)
  Recs,               \* queue_recover processes
  MaxCrash,           \* unit killed / host crash, anywhere
  MaxAttempts,        \* QUEUE_TRANSIENT_MAX_ATTEMPTS (code default 3)
  MaxFetchFail,       \* bound on failed origin/main fetches
  MaxStarts,          \* saturation of the unit-start counter (informational only)
  UseFlock,           \* flock -n on request.lock (1647-1648)
  UseUnitUniq,        \* systemd-run --unit refuses a second live unit of the same name (509)
  RecoverOn,          \* a recover tick exists at all
  RecoverRechecks,    \* FIX: recover rereads state and request.lock before its unconditional queued write (code today: FALSE)
  TrustRange,         \* mutant: recover completes on a range file without checking origin/main
  ExhaustKeepsPushed, \* the fix in queue_retry_transient_lander_failure: retries never run out into failed while the range file exists
  FailWhenUnverified  \* TRUE = before the fix: an unreadable origin/main ends in failed. FALSE = the fix: while the range file says a push may have landed (queue_push_possible), no failed verdict

VARIABLES st, rp, tr, range, pushed, attempts, flock, rc, rcSeen, crashes, ffails, starts
vars == <<st, rp, tr, range, pushed, attempts, flock, rc, rcSeen, crashes, ffails, starts>>

Phases == {"idle", "claimed", "locked", "prerun", "fetch1", "rangechk", "lander0", "lander1", "lander2",
           "vfetch", "concl", "failing"}
TypeOK == /\ st \in {"queued", "running", "landed", "failed"}
          /\ rp \in [Procs -> Phases] /\ tr \in [Procs -> BOOLEAN]
          /\ range \in BOOLEAN /\ pushed \in BOOLEAN /\ attempts \in 0..MaxAttempts
          /\ flock \in Procs \cup {"none"}
          /\ rc \in [Recs -> {"idle", "read", "checked", "requeue", "start", "rconcl"}]
          /\ rcSeen \in [Recs -> {"queued", "running"}]

Init == /\ st = "queued"                                   \* queue_enqueue 597
        /\ \E p \in Procs: rp = [q \in Procs |-> IF q = p THEN "claimed" ELSE "idle"]   \* queue_start_unit 616 / 509
        /\ tr = [p \in Procs |-> FALSE] /\ range = FALSE /\ pushed = FALSE /\ attempts = 0 /\ flock = "none"
        /\ rc = [r \in Recs |-> "idle"] /\ rcSeen = [r \in Recs |-> "queued"]
        /\ crashes = 0 /\ ffails = 0 /\ starts = 1

UnitAlive == \E p \in Procs: rp[p] # "idle"
Release(p) == flock' = IF flock = p THEN "none" ELSE flock
Exit(p) == rp' = [rp EXCEPT ![p] = "idle"] /\ Release(p)

\* queue_run 1647-1648: exec request.lock, flock -n or return 0.
Claim(p) == /\ rp[p] = "claimed"
            /\ IF UseFlock /\ flock # "none"
                  THEN Exit(p)
                  ELSE rp' = [rp EXCEPT ![p] = "locked"] /\ flock' = IF UseFlock THEN p ELSE flock
            /\ UNCHANGED <<st, tr, range, pushed, attempts, rc, rcSeen, crashes, ffails, starts>>

\* 1649: state must be queued, else return 0.
PrecheckQ(p) == /\ rp[p] = "locked"
                /\ IF st = "queued" THEN rp' = [rp EXCEPT ![p] = "prerun"] /\ UNCHANGED flock ELSE Exit(p)
                /\ UNCHANGED <<st, tr, range, pushed, attempts, rc, rcSeen, crashes, ffails, starts>>

\* 1669: queue_update_request running (unconditional write).
WriteRunning(p) == /\ rp[p] = "prerun"
                   /\ st' = "running" /\ rp' = [rp EXCEPT ![p] = "fetch1"]
                   /\ UNCHANGED <<tr, range, pushed, attempts, flock, rc, rcSeen, crashes, ffails, starts>>

\* Terminal and retry writers used by several steps. Each is one jq+mv write; the process exits in a later step.
GoFail(p) == st' = "failed" /\ rp' = [rp EXCEPT ![p] = "failing"] /\ UNCHANGED flock              \* queue_update_request failed (1320)
GoLanded(p) == st' = "landed" /\ rp' = [rp EXCEPT ![p] = "concl"] /\ UNCHANGED flock              \* queue_complete_request 984
\* rg = the range file as queue_push_possible reads it when the retry function runs. Exhausted: queue_failure 1385, except
\* (fix) while a push may have landed.
GoRetry(p, rg) == IF attempts + 1 >= MaxAttempts /\ ~(ExhaustKeepsPushed /\ rg)
                 THEN GoFail(p) /\ attempts' = (IF attempts < MaxAttempts THEN attempts + 1 ELSE attempts)
                 ELSE st' = "queued" /\ attempts' = (IF attempts < MaxAttempts THEN attempts + 1 ELSE attempts) /\ Exit(p)                       \* 1393 state=queued

\* 1680-1688: queue_fetch_main_with_retry (1 attempt by default).
Fetch1Ok(p) == /\ rp[p] = "fetch1" /\ rp' = [rp EXCEPT ![p] = "rangechk"]
               /\ UNCHANGED <<st, tr, range, pushed, attempts, flock, rc, rcSeen, crashes, ffails, starts>>
Fetch1Fail(p, transient) ==
  /\ rp[p] = "fetch1" /\ ffails < MaxFetchFail /\ ffails' = ffails + 1
  /\ IF transient \/ (~FailWhenUnverified /\ range)
        THEN GoRetry(p, range)                            \* 1682 queue_main_unavailable; fix: also when the range file exists
        ELSE GoFail(p) /\ UNCHANGED attempts              \* 1685 queue_failure "origin/main fetch refused"
  /\ UNCHANGED <<tr, range, pushed, rc, rcSeen, crashes, starts>>

\* 1691-1700: a retried request whose range head is already on origin/main completes; otherwise the range is removed.
RangeChk(p) == /\ rp[p] = "rangechk"
               /\ IF range /\ pushed THEN GoLanded(p) /\ UNCHANGED range
                  ELSE rp' = [rp EXCEPT ![p] = "lander0"] /\ range' = FALSE /\ UNCHANGED <<st, flock>>
               /\ UNCHANGED <<tr, pushed, attempts, rc, rcSeen, crashes, ffails, starts>>

\* land-direct-main.sh: land_register_post_push_range writes results/<ticket>/range (250-253) before the push (push.sh:29).
LRange(p) == /\ rp[p] = "lander0" /\ range' = TRUE /\ rp' = [rp EXCEPT ![p] = "lander1"]
             /\ UNCHANGED <<st, tr, pushed, attempts, flock, rc, rcSeen, crashes, ffails, starts>>
LPush(p) == /\ rp[p] = "lander1" /\ pushed' = TRUE /\ rp' = [rp EXCEPT ![p] = "lander2"]
            /\ UNCHANGED <<st, tr, range, attempts, flock, rc, rcSeen, crashes, ffails, starts>>

\* Lander exit (1707-1715): ok after a push completes the request; a nonzero exit may happen at any phase, including
\* after the push (land-direct-main-push.sh: land_coord_lane_release || exit 3; dispatch_status exit; lost push ack).
\* tr = queue_lander_failure_is_transient (1725), read from the lander log only.
LEnd(p, ok, transient) ==
  /\ rp[p] \in {"lander0", "lander1", "lander2"}
  /\ IF ok THEN rp[p] = "lander2" /\ GoLanded(p) /\ UNCHANGED tr
     ELSE rp' = [rp EXCEPT ![p] = "vfetch"] /\ tr' = [tr EXCEPT ![p] = transient] /\ UNCHANGED <<st, flock>>
  /\ UNCHANGED <<range, pushed, attempts, rc, rcSeen, crashes, ffails, starts>>

\* 1727-1742 verification fetch OK: head on origin/main -> landed (1738); else 1759-1765 retry or fail (result dir removed).
VFetchOk(p) == /\ rp[p] = "vfetch"
               /\ IF pushed THEN GoLanded(p) /\ UNCHANGED <<attempts, range>>
                  ELSE /\ range' = FALSE
                       /\ IF tr[p] THEN GoRetry(p, FALSE) ELSE GoFail(p) /\ UNCHANGED attempts   \* the result dir is removed first (1759), so no range evidence
               /\ UNCHANGED <<tr, pushed, rc, rcSeen, crashes, ffails, starts>>
\* 1743-1749 verification fetch failed: transient -> retry (1745), else queue_failure (1748) although origin/main is unread.
VFetchFail(p) == /\ rp[p] = "vfetch" /\ ffails < MaxFetchFail /\ ffails' = ffails + 1
                 /\ IF tr[p] \/ (~FailWhenUnverified /\ range)    \* fix: a pushed request (range file) is retried, not failed
                       THEN GoRetry(p, range)
                       ELSE GoFail(p) /\ UNCHANGED attempts
                 /\ UNCHANGED <<tr, range, pushed, rc, rcSeen, crashes, starts>>

\* 1711 / 1696: queue_conclude_landed removes results/<ticket> (1010); then the unit exits.
Conclude(p) == /\ rp[p] = "concl" /\ range' = FALSE /\ Exit(p)
               /\ UNCHANGED <<st, tr, pushed, attempts, rc, rcSeen, crashes, ffails, starts>>
\* queue_failure after the failed write: inbox append, dead-hand registration (1321-1327); then exit.
FailExit(p) == /\ rp[p] = "failing" /\ Exit(p)
               /\ UNCHANGED <<st, tr, range, pushed, attempts, rc, rcSeen, crashes, ffails, starts>>

\* unit stopped or host crash at any point: no state write.
Crash(p) == /\ rp[p] # "idle" /\ crashes < MaxCrash /\ crashes' = crashes + 1 /\ Exit(p)
            /\ UNCHANGED <<st, tr, range, pushed, attempts, rc, rcSeen, ffails, starts>>

StepProc(p) == \/ Claim(p) \/ PrecheckQ(p) \/ WriteRunning(p) \/ Fetch1Ok(p) \/ Fetch1Fail(p, TRUE) \/ Fetch1Fail(p, FALSE)
               \/ RangeChk(p) \/ LRange(p) \/ LPush(p)
               \/ LEnd(p, TRUE, FALSE) \/ LEnd(p, FALSE, TRUE) \/ LEnd(p, FALSE, FALSE)
               \/ VFetchOk(p) \/ VFetchFail(p) \/ Conclude(p) \/ FailExit(p)

\* ---- queue_recover (1825-1960), one request, split at its real boundaries ----
\* 1925: state read for the request (jq in a process substitution).
RcRead(r) == /\ RecoverOn /\ rc[r] = "idle" /\ st \in {"queued", "running"}
             /\ rc' = [rc EXCEPT ![r] = "read"] /\ rcSeen' = [rcSeen EXCEPT ![r] = st]
             /\ UNCHANGED <<st, rp, tr, range, pushed, attempts, flock, crashes, ffails, starts>>
\* 1938: systemctl is-active.
RcActive(r) == /\ rc[r] = "read"
               /\ rc' = [rc EXCEPT ![r] = IF UnitAlive THEN "idle" ELSE "checked"]
               /\ UNCHANGED <<st, rp, tr, range, pushed, attempts, flock, rcSeen, crashes, ffails, starts>>
\* 1939-1948: only a running request goes through queue_recover_landed_push (1070-1090): range file, fetch, ancestor check.
RcPush(r) == /\ rc[r] = "checked"
             /\ IF rcSeen[r] = "running"
                   THEN \E fetchOk \in BOOLEAN:
                          IF range /\ fetchOk /\ (pushed \/ TrustRange)
                             THEN st' = "landed" /\ rc' = [rc EXCEPT ![r] = "rconcl"]      \* 1088 queue_complete_request
                             ELSE rc' = [rc EXCEPT ![r] = "requeue"] /\ UNCHANGED st       \* returns 0, RECOVERED=0
                   ELSE rc' = [rc EXCEPT ![r] = "start"] /\ UNCHANGED st
             /\ UNCHANGED <<rp, tr, range, pushed, attempts, flock, rcSeen, crashes, ffails, starts>>
RcConcl(r) == /\ rc[r] = "rconcl" /\ range' = FALSE /\ rc' = [rc EXCEPT ![r] = "idle"]   \* 1942 queue_conclude_landed
              /\ UNCHANGED <<st, rp, tr, pushed, attempts, flock, rcSeen, crashes, ffails, starts>>
\* 1949: queue_update_request queued, unconditional (it never rereads the state, takes no request.lock).
RcRequeue(r) == /\ rc[r] = "requeue"
                /\ IF RecoverRechecks /\ ~(st = rcSeen[r] /\ flock = "none")
                      THEN rc' = [rc EXCEPT ![r] = "idle"] /\ UNCHANGED st
                      ELSE st' = "queued" /\ rc' = [rc EXCEPT ![r] = "start"]
                /\ UNCHANGED <<rp, tr, range, pushed, attempts, flock, rcSeen, crashes, ffails, starts>>
\* 1954 queue_start_unit: returns 0 when the unit is active (487); systemd-run refuses a duplicate unit name (509).
RcStart(r) == /\ rc[r] = "start"
              /\ IF (UseUnitUniq => ~UnitAlive) /\ \E p \in Procs: rp[p] = "idle"
                    THEN \E p \in Procs: /\ rp[p] = "idle" /\ rp' = [rp EXCEPT ![p] = "claimed"] /\ starts' = IF starts < MaxStarts THEN starts + 1 ELSE starts
                    ELSE UNCHANGED <<rp, starts>>
              /\ rc' = [rc EXCEPT ![r] = "idle"]
              /\ UNCHANGED <<st, tr, range, pushed, attempts, flock, rcSeen, crashes, ffails>>
StepRec(r) == RcRead(r) \/ RcActive(r) \/ RcPush(r) \/ RcConcl(r) \/ RcRequeue(r) \/ RcStart(r)

Next == \/ \E p \in Procs: StepProc(p) \/ Crash(p)
        \/ \E r \in Recs: StepRec(r)
        \/ UNCHANGED vars   \* stutter: terminal states are not deadlocks

Fair == /\ \A p \in Procs: WF_vars(StepProc(p))
        /\ \A r \in Recs: WF_vars(StepRec(r))
Spec == Init /\ [][Next]_vars
LiveSpec == Spec /\ Fair

\* ---- properties ----
LanderCount == Cardinality({p \in Procs: rp[p] \in {"lander0", "lander1", "lander2"}})
AtMostOneLander == LanderCount <= 1
\* a landed request is never written back to queued/running/failed (re-landing a landed ticket)
LandedAbsorbing == [][st = "landed" => st' = "landed"]_vars
\* a failed request stays failed (the only exits are the operator commands requeue-failed-transient / requeue-completed-rebase, not modeled)
FailedAbsorbing == [][st = "failed" => st' = "failed"]_vars
\* a request whose head is on origin/main is not recorded failed
NoFalseFailed == st = "failed" => ~pushed
\* a landed request has its head on origin/main
LandedImpliesPushed == st = "landed" => pushed
\* state constraint for the large informational cfg: at most MaxStarts-1 unit starts (a bound, not a code limit)
StartBound == starts < MaxStarts
Terminal == st \in {"landed", "failed"}
EventuallyTerminal == <>[]Terminal
====
