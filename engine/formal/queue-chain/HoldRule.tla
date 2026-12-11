---- MODULE HoldRule ----
EXTENDS Naturals

\* hold_rule_apply (engine/lib.d/hold-rule.sh): up to three ledger writes, each of which can fail.
\*   pre:   state_requeue release-hold, only for an allowlisted hold or --recut (HOLD_RULE_ALLOW_RELEASE)
\*   rule:  bash scheduler.sh --rule, which records the ruling and may or may not clear the hold
\*   final: re-read the state; a hold that is still there is released (only when no pre-release ran)
CONSTANTS Preload, RuleClears, FinalRelease, RecordRelease

VARIABLES pc, onHold, ruling, releaseRec, preReleased, rc

vars == <<pc, onHold, ruling, releaseRec, preReleased, rc>>

Init == /\ pc = "pre" /\ onHold = TRUE /\ ruling = FALSE
        /\ releaseRec = FALSE /\ preReleased = FALSE /\ rc = "none"

Fail == /\ pc' = "done" /\ rc' = "fail"

Pre == /\ pc = "pre"
       /\ IF Preload
            THEN \/ /\ onHold' = FALSE /\ releaseRec' = RecordRelease /\ preReleased' = TRUE
                    /\ pc' = "rule" /\ UNCHANGED <<ruling, rc>>
                 \/ Fail /\ UNCHANGED <<onHold, ruling, releaseRec, preReleased>>
            ELSE pc' = "rule" /\ UNCHANGED <<onHold, ruling, releaseRec, preReleased, rc>>

Rule == /\ pc = "rule"
        /\ \/ /\ ruling' = TRUE /\ onHold' = (onHold /\ ~RuleClears)
                /\ pc' = "final" /\ UNCHANGED <<releaseRec, preReleased, rc>>
           \/ Fail /\ UNCHANGED <<onHold, ruling, releaseRec, preReleased>>

Final == /\ pc = "final"
         /\ IF FinalRelease /\ ~preReleased /\ onHold
              THEN \/ /\ onHold' = FALSE /\ pc' = "done" /\ rc' = "ok"
                      /\ UNCHANGED <<ruling, releaseRec, preReleased>>
                   \/ Fail /\ UNCHANGED <<onHold, ruling, releaseRec, preReleased>>
              ELSE pc' = "done" /\ rc' = "ok" /\ UNCHANGED <<onHold, ruling, releaseRec, preReleased>>

Next == Pre \/ Rule \/ Final

Spec == Init /\ [][Next]_vars

RuleReleasesHold == (pc = "done" /\ rc = "ok") => (~onHold /\ ruling)

ReleaseRecorded == preReleased => releaseRec
====
