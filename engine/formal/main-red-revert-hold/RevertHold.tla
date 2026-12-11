---- MODULE RevertHold ----
\* Issue #3517, machine U4: tools/main-red-revert.sh decision record (main-red-revert.last / pin-fail-revert.decided) vs the hold file.
\* DecideOnHold = TRUE is the code before the fix; the fix records "alerted for this hold" in main-red-revert.hold-alerted instead, which is not a decision.
\* One red head, one culprit. Each Tick = one script run. Hold expiry is an environment action, not a clock.
EXTENDS Naturals

CONSTANTS
  MaxSha,        \* red heads that may appear (new red head = later commit with its own completed red run)
  MaxClaims,     \* claim lines a human may append
  DecideOnHold,  \* TRUE = code today: the hold branch calls decided (tools/main-red-revert.sh holder branch)
  IgnoreHold,    \* mutant: the hold file is ignored
  IgnoreStop,    \* mutant: the stop file is ignored
  AllowStop      \* environment may touch main-red-revert.stop

VARIABLES main, redSha, hold, decided, pr, claims, stopFile, prUnderHold, prAfterStop
vars == <<main, redSha, hold, decided, pr, claims, stopFile, prUnderHold, prAfterStop>>

TypeOK == /\ main \in {"red", "green"} /\ redSha \in 1..MaxSha /\ hold \in {"none", "fresh", "expired"}
          /\ decided \in 0..MaxSha /\ pr \in BOOLEAN /\ claims \in 0..MaxClaims
          /\ stopFile \in BOOLEAN /\ prUnderHold \in BOOLEAN /\ prAfterStop \in BOOLEAN

Init == /\ main = "red" /\ redSha = 1 /\ hold = "none" /\ decided = 0 /\ pr = FALSE
        /\ claims = 0 /\ stopFile = FALSE /\ prUnderHold = FALSE /\ prAfterStop = FALSE

\* a person appends "<sha7> <who> <epoch>" to main-red-revert.hold
Claim == /\ main = "red" /\ ~pr /\ hold # "fresh" /\ claims < MaxClaims
         /\ hold' = "fresh" /\ claims' = claims + 1
         /\ UNCHANGED <<main, redSha, decided, pr, stopFile, prUnderHold, prAfterStop>>

\* main_red_revert_claim_holder: (date +%s) - cepoch < hold_secs stops being true
Expire == /\ hold = "fresh" /\ hold' = "expired"
          /\ UNCHANGED <<main, redSha, decided, pr, claims, stopFile, prUnderHold, prAfterStop>>

\* the claimer's fix lands on main (late fixes after expiry allowed)
FixLands == /\ main = "red" /\ hold \in {"fresh", "expired"} /\ main' = "green"
            /\ UNCHANGED <<redSha, hold, decided, pr, claims, stopFile, prUnderHold, prAfterStop>>

\* a later commit lands and its completed run is red: decision_sha moves
NewRed == /\ main = "red" /\ redSha < MaxSha /\ redSha' = redSha + 1
          /\ UNCHANGED <<main, hold, decided, pr, claims, stopFile, prUnderHold, prAfterStop>>

\* the revert PR is merged by the sweeper
MergePR == /\ pr /\ main = "red" /\ main' = "green"
           /\ UNCHANGED <<redSha, hold, decided, pr, claims, stopFile, prUnderHold, prAfterStop>>

Stop == /\ AllowStop /\ ~stopFile /\ stopFile' = TRUE
        /\ UNCHANGED <<main, redSha, hold, decided, pr, claims, prUnderHold, prAfterStop>>

HoldActive == hold = "fresh"

\* one run of the script
Tick ==
  /\ main = "red" /\ (IgnoreStop \/ ~stopFile)
  /\ IF decided = redSha
        THEN UNCHANGED <<decided, pr, prUnderHold, prAfterStop>>   \* "already decided for <sha>"
     ELSE IF HoldActive /\ ~IgnoreHold
        THEN /\ decided' = IF DecideOnHold THEN redSha ELSE decided  \* MAIN-RED-FIX-IN-PROGRESS; decided; exit 0
             /\ UNCHANGED <<pr, prUnderHold, prAfterStop>>
        ELSE /\ pr' = TRUE /\ decided' = redSha                      \* MAIN-CI-AUTO-REVERT; decided
             /\ prUnderHold' = HoldActive /\ prAfterStop' = stopFile
  /\ UNCHANGED <<main, redSha, hold, claims, stopFile>>

Next == \/ Claim \/ Expire \/ FixLands \/ NewRed \/ MergePR \/ Stop \/ Tick
        \/ UNCHANGED vars   \* terminal stutter: no deadlock

Spec == Init /\ [][Next]_vars /\ WF_vars(Tick) /\ WF_vars(Expire) /\ WF_vars(MergePR)

HoldRespected == ~prUnderHold
StopRespected == ~prAfterStop
\* a red head with no revert PR and no fix eventually gets a revert PR, unless a newer red head replaces it
NoStuck == [](( main = "red" /\ redSha = 1 /\ ~pr ) => <>( pr \/ main = "green" \/ redSha # 1 ))
====
