---- MODULE QuotaHold ----
\* Model of the Codex provider quota hold and its budget ledger (issue #3470).
\* Code mapping is in README.md; every action names the real function it stands for.
\* One provider (codex), abstract clock ticks, two runs. A tick is one unit of the hold backoff.
EXTENDS Naturals, FiniteSets

CONSTANTS
  Runs,              \* run ids, e.g. {r1, r2}
  MaxT,              \* last clock tick the model reaches
  Backoff,           \* hold length written by a refusal or a failed probe, in ticks
  ReserveChecksHold, \* codex_budget_reserve reads the hold before it grants (codex-budget.sh:186-199)
  AdoptChecksHold,   \* the start step reads the hold again: owner session yes (dispatch-codex.sh:318), hand dispatch no (night/dispatch.sh:338)
  AdoptReadsLatch,   \* that read also sees the probe-required file (code today: no, quota_marker_blocks reads the marker only)
  FlagBeforeRow,     \* the spend-recorded flag is set before the spend row is appended (code today: after, dispatch-codex.sh:359-362)
  TrapChecksFlag,    \* the EXIT trap skips the append when the flag is set (dispatch-codex.sh:183)
  LatchHasDue        \* the probe-required file always carries a finite due time (codex-budget.sh:663, 714, 770)

Never == MaxT + Backoff + 1   \* a latch due that never arrives
Phases == {"idle", "reserved", "running", "step1", "step2", "closed"}

VARIABLES
  now,        \* clock tick
  marker,     \* CODEX_EXHAUSTED_MARKER_FILE: 0 = no file, else the hold's until tick
  alerted,    \* the .alerted sibling file
  latch,      \* CODEX_PROVIDER_PROBE_REQUIRED_FILE: 0 = no file, else its due tick
  phase,      \* per run
  grantHeld,  \* per run: the hold was in force when the reservation was granted
  startHeld,  \* per run: the hold was in force when the Codex call started
  spent,      \* per run: spend rows appended
  flag        \* per run: OWNER_SESSION_BUDGET_RECORDED

vars == <<now, marker, alerted, latch, phase, grantHeld, startHeld, spent, flag>>

\* provider_quota_exhausted codex (marker still in the future), or a probe-required file that no probe has cleared.
Held == marker > now \/ latch # 0

Init == /\ now = 0 /\ marker = 0 /\ alerted = FALSE /\ latch = 0
        /\ phase = [r \in Runs |-> "idle"] /\ grantHeld = [r \in Runs |-> FALSE]
        /\ startHeld = [r \in Runs |-> FALSE] /\ spent = [r \in Runs |-> 0] /\ flag = [r \in Runs |-> FALSE]

Tick == /\ now < MaxT /\ now' = now + 1
        /\ UNCHANGED <<marker, alerted, latch, phase, grantHeld, startHeld, spent, flag>>

\* note_provider_quota_exhausted (codex-budget.sh:558): marker = now + backoff, alert file written.
Refuse == /\ marker' = now + Backoff /\ alerted' = TRUE
          /\ UNCHANGED <<now, latch, phase, grantHeld, startHeld, spent, flag>>

\* note_codex_provider_outage, third distinct issue (codex-budget.sh:613-667): marker if none in force, latch written.
CircuitOpen == /\ latch = 0
               /\ latch' = IF LatchHasDue THEN now + Backoff ELSE Never
               /\ marker' = IF marker <= now THEN now + Backoff ELSE marker
               /\ UNCHANGED <<now, alerted, phase, grantHeld, startHeld, spent, flag>>

\* codex_provider_recovery_probe_if_due (codex-budget.sh:678): runs once the latch is due and no quota refusal is in force.
ProbeDue == latch # 0 /\ now >= latch /\ ~(alerted /\ marker > now)
ProbeOK == /\ ProbeDue /\ marker' = 0 /\ alerted' = FALSE /\ latch' = 0
           /\ UNCHANGED <<now, phase, grantHeld, startHeld, spent, flag>>
ProbeFail == /\ ProbeDue /\ latch' = now + Backoff /\ marker' = now + Backoff
             /\ UNCHANGED <<now, alerted, phase, grantHeld, startHeld, spent, flag>>

\* provider_quota_recovered (codex-budget.sh:534): after a real non-refused call, here a call in flight.
Recovered == /\ alerted /\ \E r \in Runs: phase[r] = "running"
             /\ marker' = 0 /\ alerted' = FALSE
             /\ UNCHANGED <<now, latch, phase, grantHeld, startHeld, spent, flag>>

\* codex_budget_reserve (codex-budget.sh:165): the hold is read under codex-budget.lock, then the lease is written.
Reserve(r) == /\ phase[r] = "idle" /\ (ReserveChecksHold => ~Held)
              /\ phase' = [phase EXCEPT ![r] = "reserved"] /\ grantHeld' = [grantHeld EXCEPT ![r] = Held]
              /\ UNCHANGED <<now, marker, alerted, latch, startHeld, spent, flag>>

\* codex_budget_adopt (codex-budget.sh:235) then codex exec: owner session (dispatch-codex.sh:311-321), hand dispatch (night/dispatch.sh:338).
Start(r) == /\ phase[r] = "reserved" /\ (AdoptChecksHold => ~(marker > now \/ (AdoptReadsLatch /\ latch # 0)))
            /\ phase' = [phase EXCEPT ![r] = "running"] /\ startHeld' = [startHeld EXCEPT ![r] = Held]
            /\ UNCHANGED <<now, marker, alerted, latch, grantHeld, spent, flag>>

\* Main path after codex exits: the spend row and the flag are two commands (dispatch-codex.sh:359 and 362).
Step1(r) == /\ phase[r] = "running" /\ phase' = [phase EXCEPT ![r] = "step1"]
            /\ IF FlagBeforeRow THEN flag' = [flag EXCEPT ![r] = TRUE] /\ spent' = spent
               ELSE spent' = [spent EXCEPT ![r] = @ + 1] /\ flag' = flag
            /\ UNCHANGED <<now, marker, alerted, latch, grantHeld, startHeld>>
Step2(r) == /\ phase[r] = "step1" /\ phase' = [phase EXCEPT ![r] = "step2"]
            /\ IF FlagBeforeRow THEN spent' = [spent EXCEPT ![r] = @ + 1] /\ flag' = flag
               ELSE flag' = [flag EXCEPT ![r] = TRUE] /\ spent' = spent
            /\ UNCHANGED <<now, marker, alerted, latch, grantHeld, startHeld>>

\* dispatch_owner_session_exit (dispatch-codex.sh:177): the EXIT trap, after the last step or after a TERM/INT/HUP trap (dispatch-codex.sh:282-285).
ExitTrap(r) == /\ phase[r] \in {"running", "step1", "step2"}
               /\ phase' = [phase EXCEPT ![r] = "closed"]
               /\ spent' = [spent EXCEPT ![r] = @ + (IF TrapChecksFlag /\ flag[r] THEN 0 ELSE 1)]
               /\ UNCHANGED <<now, marker, alerted, latch, grantHeld, startHeld, flag>>

Next == \/ Tick \/ Refuse \/ CircuitOpen \/ ProbeOK \/ ProbeFail \/ Recovered
        \/ \E r \in Runs: Reserve(r) \/ Start(r) \/ Step1(r) \/ Step2(r) \/ ExitTrap(r)

Spec == Init /\ [][Next]_vars

TypeOK == /\ now \in 0..MaxT /\ marker \in 0..(MaxT + Backoff) /\ alerted \in BOOLEAN /\ latch \in 0..Never
          /\ phase \in [Runs -> Phases] /\ spent \in [Runs -> 0..2]

\* No lease is granted while the hold is in force.
NoDispatchDuringHold == \A r \in Runs: ~grantHeld[r]
\* No Codex call starts while the hold is in force.
NoStartDuringHold == \A r \in Runs: ~startHeld[r]
\* Every hold has an automatic exit pending: the marker's own time, or a latch with a finite due.
HoldHasExit == Held => (marker > now \/ (latch # 0 /\ latch < Never))
\* A run's spend is recorded at most once.
SpendAtMostOnce == \A r \in Runs: spent[r] <= 1
====
