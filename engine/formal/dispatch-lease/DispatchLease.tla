---- MODULE DispatchLease ----
\* Claim leases for ONE ticket (issue #3468). Code mapping: ../README.md; each action names the real function it stands for.
EXTENDS Naturals, FiniteSets

CONSTANTS
  Lease,                \* ticks a claim lives without renewal (COORD_LEASE_SECONDS, engine/coord.sh)
  RenewRefusesExpired,  \* coord_renew: a lease past expires_at is expired, never revived
  ExpiryStopsWorker,    \* _coord_expire_locked / coord_on_expire stop the owner's worker before the claim is freed
  ExpiryFrees,          \* coord_reap_expired and coord_acquire free an expired claim
  RollbackOnAbort,      \* an aborted claimant releases every member it took (coord_release_many)
  ReleaseOnExit,        \* launch failure and worker exit release the claim (pipeline_claim_drop, harvest)
  BatchStopsOnDrop,     \* pipeline_batch_claim_keep stops the unit when a member renewal fails (code today: it stops, since #3503)
  CrashBeforeKeep,      \* the claiming process may die after its worker started and before the renewal that confirms the claim
  PreLaunchReconcile    \* coord_reconcile_systemd_workers frees a systemd-worker claim whose unit has not started (renewed 120 s ago or more)

Keys == {"k1", "k2"}
Claimants == {"f", "s", "b"}
NONE == "none"
Targets == [c \in Claimants |-> IF c = "b" THEN Keys ELSE {"k1"}]

VARIABLES
  rec,      \* per key: [owner, ttl]; ttl counts down one per Tick; owner NONE = no claim
  pc,       \* per claimant: its one attempt
  mine,     \* keys the claimant believes it took
  tried,    \* keys the claimant already asked for
  acts,     \* keys its live worker works on (empty = no worker)
  age,      \* per key: ticks an orphaned claim has stayed (saturating)
  revived   \* TRUE once a renewal succeeded on an expired lease

vars == <<rec, pc, mine, tried, acts, age, revived>>

Terminal == {"done", "failed", "aborted"}
Dormant(c) == pc[c] \in Terminal \/ pc[c] = "dead"
Expired(k) == ExpiryFrees /\ rec[k].owner # NONE /\ rec[k].ttl = 0
Live(k) == rec[k].owner # NONE /\ ~Expired(k)
Owned(c) == {k \in Keys : rec[k].owner = c}
Orphan(k) == rec[k].owner # NONE /\ Dormant(rec[k].owner) /\ acts[rec[k].owner] = {}
Renewable(c, k) == rec[k].owner = c /\ (~Expired(k) \/ ~RenewRefusesExpired)
Single(c) == Cardinality(Targets[c]) = 1

Free(r, ks) == [k \in Keys |-> IF k \in ks THEN [owner |-> NONE, ttl |-> 0] ELSE r[k]]
Release(c, ks) == Free(rec, {k \in ks : rec[k].owner = c})
Renewed(ks) == [k \in Keys |-> IF k \in ks THEN [rec[k] EXCEPT !.ttl = Lease] ELSE rec[k]]
KillsWorker(c0) == ExpiryStopsWorker /\ c0 # NONE
AfterKill(c0) == IF KillsWorker(c0) THEN [acts EXCEPT ![c0] = {}] ELSE acts
PcAfterKill(c0) == IF KillsWorker(c0) /\ pc[c0] \in {"launched", "kept"} THEN [pc EXCEPT ![c0] = "dead"] ELSE pc

Init == /\ rec = [k \in Keys |-> [owner |-> NONE, ttl |-> 0]]
        /\ pc = [c \in Claimants |-> "idle"]
        /\ mine = [c \in Claimants |-> {}] /\ tried = [c \in Claimants |-> {}] /\ acts = [c \in Claimants |-> {}]
        /\ age = [k \in Keys |-> 0] /\ revived = FALSE

\* The scheduler tick sweeps (coord_reap_expired, scheduler.sh) before the clock moves on.
Tick == /\ (~ExpiryFrees \/ \A k \in Keys : ~Expired(k))
        /\ rec' = [k \in Keys |-> [rec[k] EXCEPT !.ttl = IF @ > 0 THEN @ - 1 ELSE 0]]
        /\ age' = [k \in Keys |-> IF Orphan(k) THEN (IF age[k] < Lease + 1 THEN age[k] + 1 ELSE Lease + 1) ELSE 0]
        /\ UNCHANGED <<pc, mine, tried, acts, revived>>

\* coord_reap_expired / _coord_expire_locked: stop the owner's worker, then free the claim.
Reap(k) == LET c0 == rec[k].owner IN
  /\ Expired(k)
  /\ rec' = Free(rec, {k}) /\ acts' = AfterKill(c0) /\ pc' = PcAfterKill(c0)
  /\ age' = [age EXCEPT ![k] = 0]
  /\ UNCHANGED <<mine, tried, revived>>

\* coord_acquire (one flock section, expiry inline): held, or taken. A member that is held is dropped.
Acquire(c, k) == LET c0 == rec[k].owner IN
  /\ pc[c] \in {"idle", "acquiring"} /\ k \in Targets[c] \ tried[c]
  /\ IF Live(k)
     THEN /\ tried' = [tried EXCEPT ![c] = @ \cup {k}]
          /\ pc' = [pc EXCEPT ![c] = "acquiring"]
          /\ UNCHANGED <<rec, mine, acts, age, revived>>
     ELSE /\ rec' = [rec EXCEPT ![k] = [owner |-> c, ttl |-> Lease]]
          /\ acts' = AfterKill(c0)
          /\ pc' = [PcAfterKill(c0) EXCEPT ![c] = "acquiring"]
          /\ mine' = [mine EXCEPT ![c] = @ \cup {k}] /\ tried' = [tried EXCEPT ![c] = @ \cup {k}]
          /\ age' = [age EXCEPT ![k] = 0]
          /\ UNCHANGED revived

CloseAcquire(c) == /\ pc[c] = "acquiring" /\ tried[c] = Targets[c]
                   /\ pc' = [pc EXCEPT ![c] = IF mine[c] = {} THEN "aborted" ELSE "claimed"]
                   /\ UNCHANGED <<rec, mine, tried, acts, age, revived>>

\* coord_acquire answers 3 (unreadable claim, unknown state): pipeline_batch_claim_acquire rolls back what it took.
AcquireUnknown(c) == /\ pc[c] \in {"idle", "acquiring"} /\ tried[c] # Targets[c]
                     /\ rec' = IF RollbackOnAbort THEN Release(c, mine[c]) ELSE rec
                     /\ pc' = [pc EXCEPT ![c] = "aborted"] /\ mine' = [mine EXCEPT ![c] = {}]
                     /\ UNCHANGED <<tried, acts, age, revived>>

\* coord_assert_owned before launch (dispatch.sh claim-lost-before-launch, issue-pipeline.sh dispatch, batch confirm loop).
Assert(c) == /\ pc[c] = "claimed"
             /\ IF \A k \in mine[c] : rec[k].owner = c /\ ~Expired(k)
                THEN /\ pc' = [pc EXCEPT ![c] = "asserted"] /\ UNCHANGED <<rec, mine>>
                ELSE /\ rec' = IF RollbackOnAbort THEN Release(c, mine[c]) ELSE rec
                     /\ pc' = [pc EXCEPT ![c] = "aborted"] /\ mine' = [mine EXCEPT ![c] = {}]
             /\ UNCHANGED <<tried, acts, age, revived>>

\* worker start (systemd-run / worker_scope_launch); a launch failure drops the claim.
Launch(c) == /\ pc[c] = "asserted"
             /\ acts' = [acts EXCEPT ![c] = mine[c]] /\ pc' = [pc EXCEPT ![c] = "launched"]
             /\ UNCHANGED <<rec, mine, tried, age, revived>>
LaunchFail(c) == /\ pc[c] = "asserted"
                 /\ rec' = IF ReleaseOnExit THEN Release(c, mine[c]) ELSE rec
                 /\ pc' = [pc EXCEPT ![c] = "failed"] /\ mine' = [mine EXCEPT ![c] = {}]
                 /\ UNCHANGED <<tried, acts, age, revived>>

\* coord_renew after launch (pipeline_claim_keep, pipeline_batch_claim_keep, dispatch.sh coord_renew with pid).
Renewing(c) == {k \in mine[c] : Renewable(c, k)}
Failing(c) == mine[c] \ Renewing(c)
Revives(ks) == \E k \in ks : Expired(k)
KeepOK(c) == /\ pc[c] = "launched" /\ Failing(c) = {}
             /\ rec' = Renewed(Renewing(c)) /\ pc' = [pc EXCEPT ![c] = "kept"]
             /\ revived' = (revived \/ Revives(Renewing(c)))
             /\ UNCHANGED <<mine, tried, acts, age>>
KeepStop(c) == /\ pc[c] = "launched" /\ Failing(c) # {} /\ (Single(c) \/ BatchStopsOnDrop)
               /\ acts' = [acts EXCEPT ![c] = {}] /\ pc' = [pc EXCEPT ![c] = "aborted"]
               /\ rec' = IF RollbackOnAbort THEN Release(c, mine[c]) ELSE rec
               /\ mine' = [mine EXCEPT ![c] = {}]
               /\ UNCHANGED <<tried, age, revived>>
KeepKilled(c) == /\ pc[c] = "launched" /\ Failing(c) # {} /\ ~Single(c) /\ ~BatchStopsOnDrop
                 /\ ExpiryStopsWorker /\ \E k \in Failing(c) : rec[k].owner = c
                 /\ acts' = [acts EXCEPT ![c] = {}] /\ pc' = [pc EXCEPT ![c] = "dead"]
                 /\ rec' = Renewed(Renewing(c)) \* the keys that failed are freed by the expiry that stopped the unit
                 /\ mine' = [mine EXCEPT ![c] = Renewing(c)]
                 /\ UNCHANGED <<tried, age, revived>>
KeepDrop(c) == /\ pc[c] = "launched" /\ Failing(c) # {} /\ ~Single(c) /\ ~BatchStopsOnDrop
               /\ ~(ExpiryStopsWorker /\ \E k \in Failing(c) : rec[k].owner = c)
               /\ rec' = Renewed(Renewing(c)) /\ pc' = [pc EXCEPT ![c] = "kept"]
               /\ mine' = [mine EXCEPT ![c] = Renewing(c)]
               /\ revived' = (revived \/ Revives(Renewing(c)))
               /\ UNCHANGED <<tried, acts, age>>

\* coord_reconcile_*_workers renews the claim of a live worker.
RenewLive(c, k) == /\ k \in acts[c] /\ Renewable(c, k)
                   /\ rec' = Renewed({k}) /\ revived' = (revived \/ Expired(k))
                   /\ UNCHANGED <<pc, mine, tried, acts, age>>

\* a concurrent feeder tick reconciles: the unit is inactive and the claim is old enough, so the claim is released under its claimant.
ReconcileRelease(c) == /\ PreLaunchReconcile /\ c \in {"f", "b"} /\ pc[c] \in {"claimed", "asserted"}
                       /\ rec' = Release(c, mine[c])
                       /\ UNCHANGED <<pc, mine, tried, acts, age, revived>>

\* worker exits: harvest releases the claim (coord_reconcile_scheduler_worker_locked, coord_reconcile_systemd_workers).
Finish(c) == /\ acts[c] # {} /\ pc[c] \in {"kept", "dead"}
             /\ acts' = [acts EXCEPT ![c] = {}]
             /\ rec' = IF ReleaseOnExit THEN Release(c, Owned(c)) ELSE rec
             /\ pc' = [pc EXCEPT ![c] = IF pc[c] = "kept" THEN "done" ELSE "dead"]
             /\ UNCHANGED <<mine, tried, age, revived>>

\* the claiming process dies; its worker (if any) keeps running.
Crash(c) == /\ \/ pc[c] \in {"acquiring", "claimed", "asserted", "kept"}
               \/ CrashBeforeKeep /\ pc[c] = "launched"
            /\ pc' = [pc EXCEPT ![c] = "dead"]
            /\ UNCHANGED <<rec, mine, tried, acts, age, revived>>

Next == \/ Tick
        \/ \E k \in Keys : Reap(k)
        \/ \E c \in Claimants : \/ CloseAcquire(c) \/ AcquireUnknown(c) \/ Assert(c) \/ Launch(c) \/ LaunchFail(c)
                                \/ KeepOK(c) \/ KeepStop(c) \/ KeepKilled(c) \/ KeepDrop(c) \/ ReconcileRelease(c) \/ Finish(c) \/ Crash(c)
        \/ \E c \in Claimants, k \in Keys : Acquire(c, k) \/ RenewLive(c, k)

Spec == Init /\ [][Next]_vars

OneLiveOwner == \A k \in Keys : Cardinality({c \in Claimants : pc[c] \in {"kept", "dead"} /\ k \in acts[c]}) <= 1
ExpiredStaysDead == ~revived
BatchRollsBackWhole == \A c \in Claimants : pc[c] = "aborted" => \A k \in Keys : ~(rec[k].owner = c /\ Live(k))
ClaimedUnitReachesWorkerOrRelease == \A c \in Claimants : pc[c] \in {"done", "failed"} => \A k \in Keys : ~(rec[k].owner = c /\ Live(k))
OrphanClaimBounded == \A k \in Keys : age[k] <= Lease
====
