---------------------------- MODULE SchedLock ----------------------------
(***************************************************************************)
(* Scheduler lock (scheduler_lock_try / acquire_scheduler_lock_wait) and the *)
(* unit-ledger read-modify-write done under it (set_unit / units_update +    *)
(* write_state). Issue #3516. Source: engine/mac-autopilot/scheduler.d/       *)
(* locks-views.sh, units.sh, reports.sh.                                      *)
(*                                                                           *)
(* One abstract step = one shell command (or one short group, noted).        *)
(* Procs: p1 = full tick waiter (ticket class 1), p2 = refill waiter         *)
(* (ticket class 0), p3 = direct caller (acquire_scheduler_lock, no ticket)  *)
(* or a second ordinary waiter (P3Queued).                                   *)
(*                                                                           *)
(* UseGuard = TRUE is the code after the fix: the lock dir is made, reclaimed *)
(* or removed as stale only under a kernel flock on $SCHED_LOCK.guard, and a *)
(* waiter re-judges the dir under that flock. UseGuard = FALSE is the code   *)
(* before it (unconditional rm -rf of the dir that was judged earlier).      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Procs,        \* set of strings, e.g. {"p1","p2","p3"}
  Rounds,       \* acquisitions per proc
  MaxCrash,     \* SIGKILLs the environment may inflict (leaves the lock dir behind)
  StartStale,   \* TRUE: Init already holds a dir left by a dead pid "ghost"
  P3Queued,     \* TRUE: p3 is a second ordinary (class 1) queued waiter instead of a direct caller
  UseQueue,     \* TRUE: p1/p2 take tickets (locks-views.sh:144); FALSE: all direct
  UseGuard,     \* TRUE = code after the fix (flock guard around every dir change); FALSE = before it
  NoReread,     \* TRUE = mutation: the guard is taken but staleness is not judged again under it
  NoReclaim,    \* TRUE = mutation: dead/reused holders never reclaimed (liveness test)
  NoRelease     \* TRUE = mutation: release never removes the dir (liveness test)

VARIABLES
  dirEx,        \* $SCHED_LOCK exists
  pidF,         \* content of $SCHED_LOCK/pid
  startF,       \* content of $SCHED_LOCK/start (start ticks of its writer)
  dirMaker,     \* who made the current dir (age abstraction for the empty-pid grace)
  guard,        \* holder of the flock on $SCHED_LOCK.guard (freed when it dies)
  pc, old, tick, seqNo, rounds, crashes,
  ledVer, commits, rdv

vars == <<dirEx, pidF, startF, dirMaker, guard, pc, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

Ghost == "ghost"
None  == "none"
Holding == {"gfree", "held", "rdone", "wdone"} \* gfree: SCHED_LOCK_HELD is already true, the guard is about to close
Alive(q) == q \in Procs /\ pc[q] # "dead"
Kind(p) == IF UseQueue /\ (p = "p1" \/ (p = "p3" /\ P3Queued)) THEN "full"
           ELSE IF UseQueue /\ p = "p2" THEN "refill" ELSE "direct"
Cls(p) == IF Kind(p) = "refill" THEN 0 ELSE 1
\* ticket sort key: class first, then arrival (glob order, locks-views.sh:42-43)
Key(p) == Cls(p) * 100 + tick[p]
LiveTicket(q) == q \in Procs /\ tick[q] # 0 /\ Alive(q)

Init ==
  /\ dirEx = StartStale
  /\ pidF = IF StartStale THEN Ghost ELSE None
  /\ startF = IF StartStale THEN Ghost ELSE None
  /\ dirMaker = IF StartStale THEN Ghost ELSE None
  /\ guard = None
  /\ pc = [p \in Procs |-> "idle"]
  /\ old = [p \in Procs |-> None]
  /\ tick = [p \in Procs |-> 0]
  /\ seqNo = 0
  /\ rounds = [p \in Procs |-> 0]
  /\ crashes = 0
  /\ ledVer = 0
  /\ commits = 0
  /\ rdv = [p \in Procs |-> 0]

Goto(p, s) == pc' = [pc EXCEPT ![p] = s]
\* return 1 from scheduler_lock_try: the wait loop polls again
Fail(p) == Goto(p, "wait")
\* a return inside the guarded part also closes the guard fd
FailG(p) == Fail(p) /\ guard' = IF guard = p THEN None ELSE guard
\* acquire_scheduler_lock_wait: take a ticket (queued kinds); direct caller: acquire_scheduler_lock
Start(p) ==
  /\ pc[p] = "idle" /\ rounds[p] < Rounds
  /\ rounds' = [rounds EXCEPT ![p] = @ + 1]
  /\ IF Kind(p) = "direct"
       THEN UNCHANGED <<tick, seqNo>>
       ELSE /\ seqNo' = seqNo + 1 /\ tick' = [tick EXCEPT ![p] = seqNo + 1]
  /\ Goto(p, "wait")
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, guard, old, crashes, ledVer, commits, rdv>>

\* scheduler_queue_clear, reached from the wait loop (waiter) or acquire_scheduler_lock (direct, arg "")
QueueClear(p) ==
  /\ pc[p] = "wait"
  /\ IF Kind(p) = "direct"
       THEN \A q \in Procs: ~LiveTicket(q)                  \* "" matches no ticket: any live ticket blocks
       ELSE \A q \in Procs: ~(LiveTicket(q) /\ Key(q) < Key(p))
  /\ Goto(p, "t69")
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, guard, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* scheduler_lock_try, first line: [[ -d $SCHED_LOCK ]]. After the fix a missing dir goes to the guard, before it to a bare mkdir.
T69(p) ==
  /\ pc[p] = "t69"
  /\ Goto(p, IF dirEx THEN "rdpid" ELSE IF UseGuard THEN "gtake" ELSE "mk")
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, guard, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* before the fix only: bare mkdir (atomic create-or-fail). Success skips the reclaim block.
Mk(p) ==
  /\ pc[p] = "mk"
  /\ ~UseGuard
  /\ IF ~dirEx
       THEN /\ dirEx' = TRUE /\ pidF' = None /\ startF' = None /\ dirMaker' = p
            /\ Goto(p, "wpid")
       ELSE /\ Goto(p, "rdpid")
            /\ UNCHANGED <<dirEx, pidF, startF, dirMaker>>
  /\ UNCHANGED <<guard, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* read $SCHED_LOCK/pid (missing dir/file reads as "")
RdPid(p) ==
  /\ pc[p] = "rdpid"
  /\ old' = [old EXCEPT ![p] = IF dirEx THEN pidF ELSE None]
  /\ Goto(p, "decide")
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, guard, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* kill -0 old; scheduler_lock_pid_reused (start file read, later than the pid read); empty-pid grace.
\* Age abstraction: a pid-less dir is "old" (>=30 s) iff its maker died before writing pid.
\* After the fix this read only decides "busy"; everything else goes to the guard and is judged again there.
Decide(p) ==
  /\ pc[p] = "decide"
  /\ LET o == old[p]
         reused == dirEx /\ startF # None /\ startF # o
         abandoned == dirEx /\ dirMaker # None /\ ~Alive(dirMaker)
     IN IF UseGuard
          THEN IF o # None /\ Alive(o) /\ ~reused THEN Fail(p) ELSE Goto(p, "gtake")
          ELSE IF o # None
                 THEN IF Alive(o)
                        THEN IF reused /\ ~NoReclaim THEN Goto(p, "rm") ELSE Fail(p)
                        ELSE IF NoReclaim THEN Fail(p) ELSE Goto(p, "rm")
                 ELSE IF abandoned /\ ~NoReclaim THEN Goto(p, "rm") ELSE Fail(p)
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, guard, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* after the fix: flock -n on the guard fd; a held guard is a busy lock
GTake(p) ==
  /\ pc[p] = "gtake"
  /\ IF guard = None THEN guard' = p /\ Goto(p, "gread") ELSE Fail(p) /\ UNCHANGED guard
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* after the fix: the same judgment as Decide, made again under the guard on what is on disk now (NoReread: skipped)
GRead(p) ==
  /\ pc[p] = "gread"
  /\ LET o == pidF
         reused == dirEx /\ startF # None /\ startF # o
         abandoned == dirEx /\ dirMaker # None /\ ~Alive(dirMaker)
     IN IF NoReread THEN Goto(p, "rm") /\ UNCHANGED guard
        ELSE IF ~dirEx THEN Goto(p, "mk2") /\ UNCHANGED guard
        ELSE IF o # None
          THEN IF Alive(o)
                 THEN IF reused /\ ~NoReclaim THEN Goto(p, "rm") /\ UNCHANGED guard ELSE FailG(p)
                 ELSE IF NoReclaim THEN FailG(p) ELSE Goto(p, "rm") /\ UNCHANGED guard
          ELSE IF abandoned /\ ~NoReclaim THEN Goto(p, "rm") /\ UNCHANGED guard ELSE FailG(p)
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* rm -rf -- $SCHED_LOCK: removes whatever is there now (the check was made earlier)
Rm(p) ==
  /\ pc[p] = "rm"
  /\ dirEx' = FALSE /\ pidF' = None /\ startF' = None /\ dirMaker' = None
  /\ Goto(p, "mk2")
  /\ UNCHANGED <<guard, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* mkdir $SCHED_LOCK || return 1
Mk2(p) ==
  /\ pc[p] = "mk2"
  /\ IF ~dirEx
       THEN /\ dirEx' = TRUE /\ pidF' = None /\ startF' = None /\ dirMaker' = p
            /\ Goto(p, "wpid") /\ UNCHANGED guard
       ELSE /\ FailG(p) /\ UNCHANGED <<dirEx, pidF, startF, dirMaker>>
  /\ UNCHANGED <<old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* echo $owner > $SCHED_LOCK/pid || return 1  (fails when the dir is gone)
WPid(p) ==
  /\ pc[p] = "wpid"
  /\ IF dirEx
       THEN pidF' = p /\ Goto(p, "rback") /\ UNCHANGED guard
       ELSE FailG(p) /\ UNCHANGED pidF
  /\ UNCHANGED <<dirEx, startF, dirMaker, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* [[ $(cat pid) == $owner ]] || return 1
RBack(p) ==
  /\ pc[p] = "rback"
  /\ IF dirEx /\ pidF = p THEN Goto(p, "wstart") /\ UNCHANGED guard ELSE FailG(p)
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* write start ticks, SCHED_LOCK_HELD=true; the ticket is dropped after the wait loop
WStart(p) ==
  /\ pc[p] = "wstart"
  /\ startF' = IF dirEx THEN p ELSE startF
  /\ Goto(p, IF UseGuard THEN "gfree" ELSE "held")
  /\ tick' = [tick EXCEPT ![p] = 0]
  /\ UNCHANGED <<dirEx, pidF, dirMaker, guard, old, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* exec {g}>&-: the guard closes when scheduler_lock_try returns
GFree(p) ==
  /\ pc[p] = "gfree"
  /\ guard' = None
  /\ Goto(p, "held")
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* units.sh set_unit / units_update: jqf reads units.json under the lock
LedRead(p) ==
  /\ pc[p] = "held"
  /\ rdv' = [rdv EXCEPT ![p] = ledVer]
  /\ Goto(p, "rdone")
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, guard, old, tick, seqNo, rounds, crashes, ledVer, commits>>

\* reports.sh write_state: mv of the document computed from the earlier read
LedWrite(p) ==
  /\ pc[p] = "rdone"
  /\ ledVer' = rdv[p] + 1
  /\ commits' = commits + 1
  /\ Goto(p, "wdone")
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, guard, old, tick, seqNo, rounds, crashes, rdv>>

\* release_scheduler_lock: rm only when the pid file still names me
Release(p) ==
  /\ pc[p] \in {"held", "wdone"}
  /\ IF ~NoRelease /\ dirEx /\ pidF = p
       THEN dirEx' = FALSE /\ pidF' = None /\ startF' = None /\ dirMaker' = None
       ELSE UNCHANGED <<dirEx, pidF, startF, dirMaker>>
  /\ Goto(p, "idle")
  /\ UNCHANGED <<guard, old, tick, seqNo, rounds, crashes, ledVer, commits, rdv>>

\* environment: SIGKILL (loop.sh timeout kill). TERM runs the EXIT trap and is not a crash. The kernel frees a dead process's flock.
Crash(p) ==
  /\ crashes < MaxCrash
  /\ pc[p] \notin {"idle", "dead"}
  /\ Goto(p, "dead")
  /\ guard' = IF guard = p THEN None ELSE guard
  /\ crashes' = crashes + 1
  /\ UNCHANGED <<dirEx, pidF, startF, dirMaker, old, tick, seqNo, ledVer, commits, rdv, rounds>>

Step(p) == Start(p) \/ QueueClear(p) \/ T69(p) \/ Mk(p) \/ RdPid(p) \/ Decide(p) \/ GTake(p) \/ GRead(p) \/ Rm(p)
        \/ Mk2(p) \/ WPid(p) \/ RBack(p) \/ WStart(p) \/ GFree(p) \/ LedRead(p) \/ LedWrite(p) \/ Release(p)

Done == /\ \A p \in Procs: pc[p] = "dead" \/ (pc[p] = "idle" /\ rounds[p] = Rounds)
        /\ UNCHANGED vars

Next == (\E p \in Procs: Step(p) \/ Crash(p)) \/ Done

Spec == Init /\ [][Next]_vars /\ \A p \in Procs: WF_vars(Step(p))

(***************************** invariants *********************************)
TypeOK ==
  /\ dirEx \in BOOLEAN
  /\ pidF \in Procs \cup {Ghost, None}
  /\ startF \in Procs \cup {Ghost, None}
  /\ guard \in Procs \cup {None}
  /\ \A p \in Procs: pc[p] \in {"idle","wait","t69","mk","rdpid","decide","gtake","gread","rm","mk2","wpid","rback","wstart","gfree","held","rdone","wdone","dead"}

\* at most one live process believes it holds the scheduler lock (SCHED_LOCK_HELD=true)
MutualExclusion == Cardinality({p \in Procs: Alive(p) /\ pc[p] \in Holding}) <= 1

\* the ledger keeps every committed update (read-modify-write under the lock cannot lose one)
NoLostUpdate == ledVer = commits

\* a live holder's lock dir still carries its own pid (release and others rely on it)
HolderRecordIntact == \A p \in Procs: (Alive(p) /\ pc[p] \in Holding) => (dirEx /\ pidF = p)

\* the start-ticks file names the owner recorded in pid (else a live holder looks like a reused pid)
StartMatchesPid == (dirEx /\ pidF \in Procs /\ startF \in Procs) => startF = pidF

(***************************** liveness ***********************************)
\* every waiter eventually holds the lock or dies: no stale dir blocks it forever
Progress == \A p \in Procs: (pc[p] = "wait") ~> (pc[p] \in Holding \/ pc[p] = "dead")

=============================================================================
