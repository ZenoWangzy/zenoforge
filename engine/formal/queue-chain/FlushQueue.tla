---- MODULE FlushQueue ----
EXTENDS Naturals, Sequences, FiniteSets

\* dep_q_enqueue / dep_q_flush (engine/mac-autopilot/scheduler.d/dependencies.sh).
\* A write is one set_unit call queued while SET_UNIT_QUEUE=1. Flush applies the queue as one
\* units_update batch; a refused batch is replayed one write at a time.
CONSTANTS Units, MaxWrites, FlushFirst, CommitThenFail

VARIABLES queue, applied, next, touched

vars == <<queue, applied, next, touched>>

WriteIds == 1..MaxWrites

Init == /\ queue = <<>>
        /\ applied = [w \in WriteIds |-> 0]
        /\ next = 1
        /\ touched = {}

\* Flushed(q): batch accepted, or batch refused and every write retried alone (each may be refused again).
\* CommitThenFail models a batch that commits and still reports failure; units_update cannot (write_state commits only at mv).
Flushed(q) ==
  LET ids == {q[i].id : i \in 1..Len(q)} IN
  \/ applied' = [w \in WriteIds |-> applied[w] + IF w \in ids THEN 1 ELSE 0]
  \/ \E S \in SUBSET ids :
       applied' = [w \in WriteIds |->
         applied[w] + (IF CommitThenFail /\ w \in ids THEN 1 ELSE 0) + (IF w \in S THEN 1 ELSE 0)]

\* dep_q_enqueue: a stage write to a unit already touched flushes the queue first.
Enqueue(u, st) ==
  /\ next <= MaxWrites
  /\ LET rec == [id |-> next, unit |-> u, stage |-> st] IN
     IF FlushFirst /\ st /\ u \in touched
       THEN Flushed(queue) /\ queue' = <<rec>>
       ELSE applied' = applied /\ queue' = Append(queue, rec)
  /\ next' = next + 1
  /\ touched' = IF st THEN touched \cup {u} ELSE touched

\* dep_q_flush at the end of a section of release_dependency_blocks_pass.
FlushAll ==
  /\ queue # <<>>
  /\ Flushed(queue)
  /\ queue' = <<>>
  /\ UNCHANGED <<next, touched>>

Next == FlushAll \/ \E u \in Units, st \in BOOLEAN : Enqueue(u, st)

Spec == Init /\ [][Next]_vars

FlushOnce == \A w \in WriteIds : applied[w] <= 1

OneStagePerBatch ==
  \A u \in Units : Cardinality({i \in 1..Len(queue) : queue[i].unit = u /\ queue[i].stage}) <= 1
====
