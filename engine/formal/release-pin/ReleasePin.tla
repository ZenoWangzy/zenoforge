---- MODULE ReleasePin ----
\* Model of the shared release channel record: promote, rollback and the candidate that moves through them (engine/release/channel.sh), issue #3469.
\* The pin persist step is in PinPersist.tla.
\* Code mapping is in README.md; each action names the real function it stands for.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  S0,            \* SHA live in the channel at initialization
  Cands,         \* candidate SHAs an operator can check, promote and roll back
  SameHost,      \* promoter and rollbacker share one host state dir, so one repo.lock flock
  UseLock,       \* channel_lock_acquire / channel_lock_release around channel_write
  UseLease,      \* git push --force-with-lease in channel_write
  RollbackTarget,\* "recorded": the named promotion's from_sha (channel_rollback); "current": no restore
  LiveGuard,     \* refuse a rollback whose promotion is not the live one (channel.sh:314-320 since #3509; FALSE is the code before it)
  ReadBack,      \* channel.sh show after exit 3 settles the outcome
  MaxOps         \* bound on channel operations started

Acts == {"p", "r"}
Host(a) == IF SameHost THEN "h" ELSE a
Hosts == {Host(a) : a \in Acts}
NoOwner == "none"
Terminal == {"rejected", "promoted", "rolledback"}
Unknown == {"unknown-promote", "unknown-rollback"}

VARIABLES
  hist,     \* the shared record history, as stored at refs/engine/release-channels
  seq,      \* operations started; also gives each event a unique tag
  acked,    \* tags of events whose operation told its caller exit 0
  pc,       \* per actor: idle | started | read | prepared | locked | pushed
  snap,     \* per actor: the record it read (CHANNEL_RECORD, CHANNEL_REMOTE_OID)
  ev,       \* per actor: the event it built (channel_event)
  tgt,      \* per actor: promote target SHA, or the candidate whose promotion is rolled back
  out,      \* per actor: none | ok | lost | unknown, the exit status class
  lk,       \* per host: the actor holding repo.lock, or "none"
  cs,       \* per candidate: new | checked | rejected | promoted | rolledback | unknown-promote | unknown-rollback
  utag      \* per candidate: tag of the operation whose outcome is unknown

vars == <<hist, seq, acked, pc, snap, ev, tgt, out, lk, cs, utag>>

Last(h) == h[Len(h)].to
Has(tag) == \E i \in 1..Len(hist) : hist[i].tag = tag

Init ==
  /\ hist = <<[op |-> "initialize", from |-> "none", to |-> S0, of |-> 0, tag |-> 0]>>
  /\ seq = 0 /\ acked = {}
  /\ pc = [a \in Acts |-> "idle"] /\ snap = [a \in Acts |-> <<>>] /\ ev = [a \in Acts |-> <<>>]
  /\ tgt = [a \in Acts |-> S0] /\ out = [a \in Acts |-> "none"]
  /\ lk = [h \in Hosts |-> NoOwner]
  /\ cs = [c \in Cands |-> "new"] /\ utag = [c \in Cands |-> 0]

\* tools/pin-vecta.sh without --engine-pin: build, check and preflight on one candidate (pin-vecta.sh:449-473, refusal at :623-627).
CheckStep(c) ==
  /\ cs[c] = "new"
  /\ \E r \in {"checked", "rejected"} : cs' = [cs EXCEPT ![c] = r]
  /\ UNCHANGED <<hist, seq, acked, pc, snap, ev, tgt, out, lk, utag>>

StartPromote(c) ==
  /\ pc["p"] = "idle" /\ cs[c] \in {"new", "checked"} /\ seq < MaxOps
  /\ pc' = [pc EXCEPT !["p"] = "started"] /\ tgt' = [tgt EXCEPT !["p"] = c] /\ seq' = seq + 1
  /\ out' = [out EXCEPT !["p"] = "none"]
  /\ UNCHANGED <<hist, acked, snap, ev, lk, cs, utag>>

StartRollback(c) ==
  /\ pc["r"] = "idle" /\ cs[c] = "promoted" /\ seq < MaxOps
  /\ pc' = [pc EXCEPT !["r"] = "started"] /\ tgt' = [tgt EXCEPT !["r"] = c] /\ seq' = seq + 1
  /\ out' = [out EXCEPT !["r"] = "none"]
  /\ UNCHANGED <<hist, acked, snap, ev, lk, cs, utag>>

\* channel_read: channel_remote_oid, channel_fetch_record (channel.sh:183-193). Outside the flock.
Read(a) ==
  /\ pc[a] = "started"
  /\ snap' = [snap EXCEPT ![a] = hist] /\ pc' = [pc EXCEPT ![a] = "read"]
  /\ UNCHANGED <<hist, seq, acked, ev, tgt, out, lk, cs, utag>>

\* channel_event builds the new record from the one it read (channel.sh:237-248); the tag is the model's identity of the event.
PreparePromote ==
  /\ pc["p"] = "read"
  /\ ev' = [ev EXCEPT !["p"] = [op |-> "promote", from |-> Last(snap["p"]), to |-> tgt["p"], of |-> 0, tag |-> seq]]
  /\ pc' = [pc EXCEPT !["p"] = "prepared"]
  /\ UNCHANGED <<hist, seq, acked, snap, tgt, out, lk, cs, utag>>

\* channel_rollback: the history id names a promote event; the target is that event's from_sha (channel.sh:310-312).
\* LiveGuard: the promotion must still be the live one (channel.sh:314-320, #3509).
PrepareRollback ==
  /\ pc["r"] = "read"
  /\ \E n \in 1..Len(snap["r"]) :
       /\ snap["r"][n].op = "promote" /\ snap["r"][n].to = tgt["r"]
       /\ (~LiveGuard \/ Last(snap["r"]) = snap["r"][n].to)
       /\ ev' = [ev EXCEPT !["r"] = [op |-> "rollback", from |-> Last(snap["r"]),
                  to |-> IF RollbackTarget = "recorded" THEN snap["r"][n].from ELSE Last(snap["r"]), of |-> n, tag |-> seq]]
  /\ pc' = [pc EXCEPT !["r"] = "prepared"]
  /\ UNCHANGED <<hist, seq, acked, snap, tgt, out, lk, cs, utag>>

\* A rollback with no matching promotion id (exit 2) or one refused by LiveGuard (exit 1) changes nothing.
RollbackRefused ==
  /\ pc["r"] = "read"
  /\ \A n \in 1..Len(snap["r"]) :
       ~(snap["r"][n].op = "promote" /\ snap["r"][n].to = tgt["r"] /\ (~LiveGuard \/ Last(snap["r"]) = snap["r"][n].to))
  /\ pc' = [pc EXCEPT !["r"] = "idle"]
  /\ UNCHANGED <<hist, seq, acked, snap, ev, tgt, out, lk, cs, utag>>

\* channel_lock_acquire: flock -x on <state>/release-channel/<key>/repo.lock (channel.sh:71-78, taken at :213).
Lock(a) ==
  /\ pc[a] = "prepared" /\ (~UseLock \/ lk[Host(a)] = NoOwner)
  /\ lk' = [lk EXCEPT ![Host(a)] = a] /\ pc' = [pc EXCEPT ![a] = "locked"]
  /\ UNCHANGED <<hist, seq, acked, snap, ev, tgt, out, cs, utag>>

\* git push --porcelain --force-with-lease=<ref>:<expected> (channel.sh:219-220). The origin compares the ref with the oid read:
\* history is append-only, so equal oid is equal history. The caller sees success, or loses the ack and goes to Verify.
Push(a) ==
  /\ pc[a] = "locked"
  /\ lk' = [lk EXCEPT ![Host(a)] = NoOwner]
  /\ \/ /\ (~UseLease \/ hist = snap[a])
        /\ hist' = snap[a] \o <<ev[a]>>
        /\ \/ out' = [out EXCEPT ![a] = "ok"] /\ acked' = acked \cup {ev[a].tag} /\ pc' = [pc EXCEPT ![a] = "pushed"]
           \/ out' = [out EXCEPT ![a] = "none"] /\ acked' = acked /\ pc' = [pc EXCEPT ![a] = "verify"]
     \/ /\ UseLease /\ hist # snap[a]
        /\ hist' = hist /\ acked' = acked /\ out' = [out EXCEPT ![a] = "none"] /\ pc' = [pc EXCEPT ![a] = "verify"]
  /\ UNCHANGED <<seq, snap, ev, tgt, cs, utag>>

\* channel_remote_oid + channel_fetch_record after a failed push (channel.sh:225-234): ours is in the remote, or lost (exit 1), or the read fails (exit 3).
Verify(a) ==
  /\ pc[a] = "verify"
  /\ \/ /\ Has(ev[a].tag) /\ out' = [out EXCEPT ![a] = "ok"] /\ acked' = acked \cup {ev[a].tag}
     \/ /\ ~Has(ev[a].tag) /\ out' = [out EXCEPT ![a] = "lost"] /\ acked' = acked
     \/ /\ out' = [out EXCEPT ![a] = "unknown"] /\ acked' = acked
  /\ pc' = [pc EXCEPT ![a] = "pushed"]
  /\ UNCHANGED <<hist, seq, snap, ev, tgt, lk, cs, utag>>

\* The caller reads the exit status: ok settles the candidate, lost (exit 1) lets it retry, unknown (exit 3) needs ReadBack.
Finish(a) ==
  /\ pc[a] = "pushed"
  /\ pc' = [pc EXCEPT ![a] = "idle"]
  /\ LET c == tgt[a] IN
       cs' = CASE out[a] = "ok" -> [cs EXCEPT ![c] = IF a = "p" THEN "promoted" ELSE "rolledback"]
          [] out[a] = "unknown" -> [cs EXCEPT ![c] = IF a = "p" THEN "unknown-promote" ELSE "unknown-rollback"]
          [] OTHER -> cs
  /\ utag' = IF out[a] = "unknown" THEN [utag EXCEPT ![tgt[a]] = ev[a].tag] ELSE utag
  /\ UNCHANGED <<hist, seq, acked, snap, ev, tgt, out, lk>>

\* channel.sh show: the operator reads the record and learns whether the unknown write landed.
ReadBackStep(c) ==
  /\ ReadBack /\ cs[c] \in Unknown
  /\ IF Has(utag[c])
     THEN /\ cs' = [cs EXCEPT ![c] = IF cs[c] = "unknown-promote" THEN "promoted" ELSE "rolledback"]
          /\ acked' = acked \cup {utag[c]}
     ELSE /\ cs' = [cs EXCEPT ![c] = IF cs[c] = "unknown-promote" THEN "checked" ELSE "promoted"]
          /\ acked' = acked
  /\ UNCHANGED <<hist, seq, pc, snap, ev, tgt, out, lk, utag>>

Next ==
  \/ \E c \in Cands : CheckStep(c) \/ StartPromote(c) \/ StartRollback(c) \/ ReadBackStep(c)
  \/ \E a \in Acts : Read(a) \/ Lock(a) \/ Push(a) \/ Verify(a) \/ Finish(a)
  \/ PreparePromote \/ PrepareRollback \/ RollbackRefused

Spec == Init /\ [][Next]_vars

TypeOK ==
  /\ pc \in [Acts -> {"idle", "started", "read", "prepared", "locked", "verify", "pushed"}]
  /\ cs \in [Cands -> Terminal \cup Unknown \cup {"new", "checked"}]

\* At most one actor per host between channel_lock_acquire and channel_lock_release.
OneWriterPerHost == \A h \in Hosts : Cardinality({a \in Acts : Host(a) = h /\ pc[a] = "locked"}) <= 1

\* Promote and rollback never overwrite each other: every event acknowledged with exit 0 is in the record, and the chain of from/to links is unbroken.
NoLostUpdate ==
  /\ \A t \in acked : Has(t)
  /\ \A i \in 2..Len(hist) : hist[i].from = hist[i - 1].to

\* A rollback restores the SHA recorded as live before the promotion it names.
RollbackRestoresPrior ==
  \A i \in 2..Len(hist) : hist[i].op = "rollback" => hist[i].to = hist[hist[i].of].from

\* A rollback undoes the live promotion: the channel is at that promotion's to_sha when the rollback is written.
RollbackIsLive ==
  \A i \in 2..Len(hist) : hist[i].op = "rollback" => hist[i].from = hist[hist[i].of].to

\* A candidate whose write outcome is unknown (exit 3) has a step that settles it (channel.sh show). Not a liveness check:
\* it does not say every candidate ends promoted, rejected or rolled back (no fairness, no stuck-state search).
UnknownOutcomeSettles ==
  \A c \in Cands : cs[c] \in Unknown => ENABLED ReadBackStep(c)
====
