---------------------------- MODULE EffectIntents ----------------------------
\* U8 (#3520): coordination effect intents, engine/coord/effects.sh with ZF_COORD=on.
\* One shared claim record; runner processes P take turns holding it and run effect_run for one key.
\* Code states: pending, done, unknown, cleared. A done once key past Window stays done in compact form.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS P, IdemKeys, OnceKeys, ProvOnce,
          Window,
          MaxCrash, MaxFail, MaxClose, MaxExpire,
          OperatorOn,
          FixAbsent, FixExit, FixUnknownRetry, FixCleared, PruneOnce,
          RerunDone, PhantomComplete, SkipOwnerCheck, BugType, BugOrder, OperatorAnyClass

Keys == IdemKeys \cup OnceKeys
None == "none"
IStates == {"absent", "pending", "done", "unknown", "cleared"}

VARIABLES claimOwner, intents, order, world, closed, exitSeen, accepted, pc, pk, vis,
          crashes, fails, closes, expiries, badWrite
vars == <<claimOwner, intents, order, world, closed, exitSeen, accepted, pc, pk, vis,
          crashes, fails, closes, expiries, badWrite>>

TypeOK ==
  /\ claimOwner \in P \cup {None}
  /\ intents \in [Keys -> IStates]
  /\ order \in Seq(Keys)
  /\ world \in [Keys -> 0..3]
  /\ closed \in [Keys -> BOOLEAN]
  /\ exitSeen \in [Keys -> BOOLEAN]
  /\ accepted \in [Keys -> Nat]
  /\ pc \in [P -> {"idle", "reconciling", "owned", "begun", "executed", "fin", "dead"}]
  /\ pk \in [P -> Keys \cup {None}]
  /\ vis \in [P -> SUBSET Keys]
  /\ badWrite \in BOOLEAN

Init ==
  /\ claimOwner = None
  /\ intents = [k \in Keys |-> "absent"]
  /\ order = <<>>
  /\ world = [k \in Keys |-> 0]
  /\ closed = [k \in Keys |-> FALSE]
  /\ exitSeen = [k \in Keys |-> FALSE]
  /\ accepted = [k \in Keys |-> 0]
  /\ pc = [p \in P |-> "idle"]
  /\ pk = [p \in P |-> None]
  /\ vis = [p \in P |-> {}]
  /\ crashes = 0 /\ fails = 0 /\ closes = 0 /\ expiries = 0 /\ badWrite = FALSE

\* _effect_write_jq: the 21st done entry leaves the window; an idempotent one is forgotten, a once one stays done in compact form.
WriteDone(k) ==
  LET o1 == Append(SelectSeq(order, LAMBDA x : x # k), k)
      pr == Len(o1) > Window
      dk == Head(o1)
      forget == pr /\ (dk \in IdemKeys \/ PruneOnce)
  IN /\ order' = IF BugOrder THEN order ELSE IF pr THEN Tail(o1) ELSE o1
     /\ intents' = [x \in Keys |-> IF x = k THEN "done" ELSE IF forget /\ x = dk THEN "absent" ELSE intents[x]]

\* reconcile.d result: merge.sh (OPEN retry, closed unknown), comment.sh (marker scan, absent retry), mail.sh (unknown), once gate in effect_reconcile.
RecRes(k) == IF world[k] > 0 THEN "found"
             ELSE IF k \in IdemKeys /\ ~closed[k] THEN "retry"
             ELSE IF k \in ProvOnce /\ FixAbsent /\ (exitSeen[k] \/ ~FixExit) THEN "retry"
             ELSE "unknown"

Sweepable(k) == intents[k] = "pending" \/ (intents[k] = "unknown" /\ FixUnknownRetry)

\* coord_acquire: take the claim; effect_reconcile runs only when some intent is pending.
Start(p, k) ==
  /\ pc[p] = "idle" /\ claimOwner = None
  /\ claimOwner' = p
  /\ pk' = [pk EXCEPT ![p] = k]
  /\ vis' = [vis EXCEPT ![p] = {}]
  /\ pc' = [pc EXCEPT ![p] = IF \E j \in Keys : intents[j] = "pending" THEN "reconciling" ELSE "owned"]
  /\ UNCHANGED <<intents, order, world, closed, exitSeen, accepted, crashes, fails, closes, expiries, badWrite>>

Reconcile(p, k) ==
  /\ pc[p] = "reconciling" /\ claimOwner = p
  /\ Sweepable(k) /\ k \notin vis[p]
  /\ vis' = [vis EXCEPT ![p] = @ \cup {k}]
  /\ CASE RecRes(k) = "found" -> /\ WriteDone(k) /\ UNCHANGED exitSeen
       [] RecRes(k) = "retry" -> /\ intents' = [intents EXCEPT ![k] = "pending"] /\ UNCHANGED order
                                 /\ exitSeen' = [exitSeen EXCEPT ![k] = IF intents[k] = "unknown" THEN FALSE ELSE @]
       [] OTHER -> /\ intents' = [intents EXCEPT ![k] = IF intents[k] = "pending" THEN "unknown" ELSE @]
                   /\ UNCHANGED <<order, exitSeen>>
  /\ UNCHANGED <<claimOwner, world, closed, accepted, pc, pk, crashes, fails, closes, expiries, badWrite>>

RecDone(p) ==
  /\ pc[p] = "reconciling" /\ claimOwner = p
  /\ \A k \in Keys : ~Sweepable(k) \/ k \in vis[p]
  /\ pc' = [pc EXCEPT ![p] = "owned"]
  /\ UNCHANGED <<claimOwner, intents, order, world, closed, exitSeen, accepted, pk, vis, crashes, fails, closes, expiries, badWrite>>

Lost(p) ==
  /\ pc[p] \in {"reconciling", "owned"} /\ claimOwner # p
  /\ pc' = [pc EXCEPT ![p] = "fin"]
  /\ UNCHANGED <<claimOwner, intents, order, world, closed, exitSeen, accepted, pk, vis, crashes, fails, closes, expiries, badWrite>>

\* _effect_run_owned on the recorded state
Run(p) ==
  LET k == pk[p]
      s == intents[k]
      reconcilable == s = "pending" \/ (s = "unknown" /\ FixUnknownRetry)
      begin == /\ intents' = [intents EXCEPT ![k] = "pending"]
               /\ exitSeen' = [exitSeen EXCEPT ![k] = FALSE]
               /\ pc' = [pc EXCEPT ![p] = "begun"]
               /\ UNCHANGED order
  IN /\ pc[p] = "owned" /\ claimOwner = p
     /\ \/ /\ s = "absent" \/ (s = "cleared" /\ FixCleared)
           /\ begin
        \/ /\ s = "done"
           /\ pc' = [pc EXCEPT ![p] = IF RerunDone THEN "begun" ELSE "fin"]
           /\ UNCHANGED <<intents, order, exitSeen>>
        \/ /\ reconcilable
           /\ CASE RecRes(k) = "found" -> /\ WriteDone(k) /\ pc' = [pc EXCEPT ![p] = "fin"] /\ UNCHANGED exitSeen
                [] RecRes(k) = "retry" -> begin
                [] OTHER -> /\ intents' = [intents EXCEPT ![k] = "unknown"]
                            /\ pc' = [pc EXCEPT ![p] = "fin"]
                            /\ UNCHANGED <<order, exitSeen>>
        \/ /\ (s = "unknown" /\ ~FixUnknownRetry) \/ (s = "cleared" /\ ~FixCleared)
           /\ pc' = [pc EXCEPT ![p] = "fin"]
           /\ UNCHANGED <<intents, order, exitSeen>>
     /\ UNCHANGED <<claimOwner, world, closed, accepted, pk, vis, crashes, fails, closes, expiries, badWrite>>

\* "$@" >"$tmp": no owner re-check; a failed command writes .exit only while it still owns the claim and the intent is pending.
Exec(p) ==
  LET k == pk[p]
      flag == [exitSeen EXCEPT ![k] = (claimOwner = p /\ intents[k] = "pending") \/ @]
  IN
  /\ pc[p] = "begun" /\ world[k] < 3
  /\ \/ /\ world' = [world EXCEPT ![k] = @ + 1] /\ pc' = [pc EXCEPT ![p] = "executed"] /\ UNCHANGED <<fails, exitSeen>>
     \/ /\ fails < MaxFail
        /\ world' = [world EXCEPT ![k] = @ + 1] /\ pc' = [pc EXCEPT ![p] = "fin"] /\ fails' = fails + 1 /\ exitSeen' = flag
     \/ /\ fails < MaxFail
        /\ world' = world /\ pc' = [pc EXCEPT ![p] = "fin"] /\ fails' = fails + 1 /\ exitSeen' = flag
  /\ UNCHANGED <<claimOwner, intents, order, accepted, closed, pk, vis, crashes, closes, expiries, badWrite>>

Complete(p) ==
  LET k == pk[p] IN
  /\ pc[p] = "executed"
  /\ pc' = [pc EXCEPT ![p] = "fin"]
  /\ IF intents[k] = "pending" /\ (claimOwner = p \/ SkipOwnerCheck)
     THEN /\ WriteDone(k) /\ badWrite' = (badWrite \/ claimOwner # p)
     ELSE UNCHANGED <<intents, order, badWrite>>
  /\ UNCHANGED <<claimOwner, world, closed, exitSeen, accepted, pk, vis, crashes, fails, closes, expiries>>

CompletePhantom(p) ==
  /\ PhantomComplete /\ pc[p] = "begun" /\ claimOwner = p /\ intents[pk[p]] = "pending"
  /\ WriteDone(pk[p]) /\ pc' = [pc EXCEPT ![p] = "fin"]
  /\ UNCHANGED <<claimOwner, world, closed, exitSeen, accepted, pk, vis, crashes, fails, closes, expiries, badWrite>>

Fin(p) ==
  /\ pc[p] = "fin"
  /\ claimOwner' = IF claimOwner = p THEN None ELSE claimOwner
  /\ pc' = [pc EXCEPT ![p] = "idle"]
  /\ pk' = [pk EXCEPT ![p] = None]
  /\ UNCHANGED <<intents, order, world, closed, exitSeen, accepted, vis, crashes, fails, closes, expiries, badWrite>>

Crash(p) ==
  /\ crashes < MaxCrash /\ pc[p] \in {"reconciling", "owned", "begun", "executed"}
  /\ pc' = [pc EXCEPT ![p] = "dead"] /\ crashes' = crashes + 1
  /\ UNCHANGED <<claimOwner, intents, order, world, closed, exitSeen, accepted, pk, vis, fails, closes, expiries, badWrite>>

Respawn(p) ==
  /\ pc[p] = "dead" /\ claimOwner # p
  /\ pc' = [pc EXCEPT ![p] = "idle"] /\ pk' = [pk EXCEPT ![p] = None]
  /\ UNCHANGED <<claimOwner, intents, order, world, closed, exitSeen, accepted, vis, crashes, fails, closes, expiries, badWrite>>

ExpireDead ==
  /\ claimOwner # None /\ pc[claimOwner] = "dead"
  /\ claimOwner' = None
  /\ UNCHANGED <<intents, order, world, closed, exitSeen, accepted, pc, pk, vis, crashes, fails, closes, expiries, badWrite>>

ExpireLive ==
  /\ claimOwner # None /\ pc[claimOwner] # "dead" /\ expiries < MaxExpire
  /\ claimOwner' = None /\ expiries' = expiries + 1
  /\ UNCHANGED <<intents, order, world, closed, exitSeen, accepted, pc, pk, vis, crashes, fails, closes, badWrite>>

\* ctl_effect_clear: claim not live, class once, pending or unknown
Operator(k) ==
  /\ OperatorOn /\ claimOwner = None
  /\ (k \in OnceKeys \/ OperatorAnyClass)
  /\ intents[k] \in {"pending", "unknown"}
  /\ intents' = [intents EXCEPT ![k] = "cleared"]
  /\ accepted' = [accepted EXCEPT ![k] = @ + 1]
  /\ UNCHANGED <<claimOwner, order, world, closed, exitSeen, pc, pk, vis, crashes, fails, closes, expiries, badWrite>>

ClosePR(k) ==
  /\ k \in IdemKeys /\ ~closed[k] /\ world[k] = 0 /\ closes < MaxClose
  /\ closed' = [closed EXCEPT ![k] = TRUE] /\ closes' = closes + 1
  /\ UNCHANGED <<claimOwner, intents, order, world, exitSeen, accepted, pc, pk, vis, crashes, fails, expiries, badWrite>>

ReopenPR(k) ==
  /\ closed[k]
  /\ closed' = [closed EXCEPT ![k] = FALSE]
  /\ UNCHANGED <<claimOwner, intents, order, world, exitSeen, accepted, pc, pk, vis, crashes, fails, closes, expiries, badWrite>>

Weird ==
  /\ BugType /\ \E k \in Keys : intents' = [intents EXCEPT ![k] = "weird"]
  /\ UNCHANGED <<claimOwner, order, world, closed, exitSeen, accepted, pc, pk, vis, crashes, fails, closes, expiries, badWrite>>

Next ==
  \/ \E p \in P, k \in Keys : Start(p, k) \/ Reconcile(p, k)
  \/ \E p \in P : RecDone(p) \/ Lost(p) \/ Run(p) \/ Exec(p) \/ Complete(p) \/ CompletePhantom(p) \/ Fin(p) \/ Crash(p) \/ Respawn(p)
  \/ ExpireDead \/ ExpireLive \/ Weird
  \/ \E k \in Keys : Operator(k) \/ ClosePR(k) \/ ReopenPR(k)

\* a once effect runs twice only after an operator accepted the risk
OnceAtMostOnce == \A k \in OnceKeys : world[k] <= 1 + accepted[k]
DoneImpliesWorld == \A k \in Keys : intents[k] = "done" => world[k] > 0
NoForeignWrite == ~badWrite
OrderOK == /\ Len(order) <= Window
           /\ \A i \in 1..Len(order) : intents[order[i]] = "done"
           /\ \A k \in IdemKeys : intents[k] = "done" => \E i \in 1..Len(order) : order[i] = k
ClearedOnlyOnce == \A k \in Keys : intents[k] = "cleared" => k \in OnceKeys

\* every wanted effect is eventually recorded done
Resolved == \A k \in Keys : <>(intents[k] = "done")

SpecSafe == Init /\ [][Next]_vars
ProcFair(p) == WF_vars(RecDone(p)) /\ WF_vars(Lost(p)) /\ WF_vars(Run(p)) /\ WF_vars(Exec(p))
                /\ WF_vars(Complete(p)) /\ WF_vars(Fin(p)) /\ WF_vars(Respawn(p))
PairFair(p, k) == WF_vars(Reconcile(p, k)) /\ SF_vars(Start(p, k))
KeyFair(k) == WF_vars(ReopenPR(k)) /\ SF_vars(Operator(k))

Spec == SpecSafe /\ (\A p \in P : ProcFair(p)) /\ (\A p \in P, k \in Keys : PairFair(p, k))
        /\ WF_vars(ExpireDead) /\ (\A k \in Keys : KeyFair(k))
=============================================================================
