---- MODULE PinPersist ----
\* Model of the pin persist step of tools/pin-vecta.sh --engine-pin (issue #3469). Code mapping is in README.md.
EXTENDS Naturals

CONSTANTS
  S0,            \* the SHA pinned before any run; assumed to have passed its checks
  Cands,         \* SHAs a run can select
  PersistGuard,  \* persist only when build, check and preflight all passed (pin-vecta.sh:611-615)
  MaxRuns        \* bound on runs

Shas == Cands \cup {S0}
VARIABLES pinfile, passed, pstate, psel, pmode, pres, runs
vars == <<pinfile, passed, pstate, psel, pmode, pres, runs>>

Init == /\ pinfile = S0 /\ passed = {S0} /\ pstate = "idle" /\ psel = S0 /\ pmode = "dry" /\ pres = "fail" /\ runs = 0

\* The selector resolved to a full SHA (engine-pin.sh resolve, pin-vecta.sh:46); a dry run stops after preparation (:625), --engine-pin persists.
Start(s, m) ==
  /\ pstate = "idle" /\ runs < MaxRuns
  /\ psel' = s /\ pmode' = m /\ pstate' = "running" /\ runs' = runs + 1
  /\ UNCHANGED <<pinfile, passed, pres>>

\* run_bounded_step build, check, preflight (pin-vecta.sh:437-461): all three zero is pass.
Build ==
  /\ pstate = "running"
  /\ \E r \in {"pass", "fail"} :
       /\ pres' = r
       /\ passed' = IF r = "pass" THEN passed \cup {psel} ELSE passed
  /\ pstate' = "done"
  /\ UNCHANGED <<pinfile, psel, pmode, runs>>

\* pin-vecta.sh:611-623: refuse with exit 1 unless all passed; otherwise persist_engine_pin_state writes state/engine-pin (--engine-pin only).
Finish ==
  /\ pstate = "done"
  /\ pstate' = "idle"
  /\ pinfile' = IF pmode = "pin" /\ (pres = "pass" \/ ~PersistGuard) THEN psel ELSE pinfile
  /\ UNCHANGED <<passed, psel, pmode, pres, runs>>

Next == (\E s \in Shas, m \in {"dry", "pin"} : Start(s, m)) \/ Build \/ Finish
Spec == Init /\ [][Next]_vars

\* The pin names a SHA whose build, check and preflight passed.
PinnedPassedChecks == pinfile \in passed
====
