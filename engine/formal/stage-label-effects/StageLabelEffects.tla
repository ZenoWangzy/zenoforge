---- MODULE StageLabelEffects ----
EXTENDS Naturals, FiniteSets
Stages == {"needs-triage","ready-for-agent","needs-advisor","awaiting-release","concluded","wontfix"}
Terminal == {"concluded","wontfix"}
Reasons == {"pipeline-advance","merged-pr","conclude:deployed","close-not-planned","main-red-revert","unlabeled-rescue"}
CloseReasons == {"conclude:deployed","close-not-planned"}
Allowed == {
  <<"awaiting-release", "awaiting-release", "merged-pr">>,
  <<"awaiting-release", "concluded", "close-not-planned">>,
  <<"awaiting-release", "concluded", "close-reconcile:completed">>,
  <<"awaiting-release", "concluded", "conclude:deployed">>,
  <<"awaiting-release", "concluded", "main-red-revert">>,
  <<"awaiting-release", "concluded", "merged-pr">>,
  <<"awaiting-release", "concluded", "pipeline-advance">>,
  <<"awaiting-release", "concluded", "reopened-by-human">>,
  <<"awaiting-release", "concluded", "unlabeled-rescue">>,
  <<"awaiting-release", "needs-triage", "unlabeled-rescue">>,
  <<"awaiting-release", "ready-for-agent", "main-red-revert">>,
  <<"awaiting-release", "ready-for-agent", "reopened-by-human">>,
  <<"awaiting-release", "wontfix", "close-not-planned">>,
  <<"awaiting-release", "wontfix", "close-reconcile:completed">>,
  <<"awaiting-release", "wontfix", "conclude:deployed">>,
  <<"awaiting-release", "wontfix", "main-red-revert">>,
  <<"awaiting-release", "wontfix", "merged-pr">>,
  <<"awaiting-release", "wontfix", "pipeline-advance">>,
  <<"awaiting-release", "wontfix", "reopened-by-human">>,
  <<"awaiting-release", "wontfix", "unlabeled-rescue">>,
  <<"concluded", "awaiting-release", "merged-pr">>,
  <<"concluded", "concluded", "close-not-planned">>,
  <<"concluded", "concluded", "conclude:deployed">>,
  <<"concluded", "concluded", "main-red-revert">>,
  <<"concluded", "concluded", "merged-pr">>,
  <<"concluded", "concluded", "pipeline-advance">>,
  <<"concluded", "concluded", "reopened-by-human">>,
  <<"concluded", "concluded", "unlabeled-rescue">>,
  <<"concluded", "needs-advisor", "close-not-planned">>,
  <<"concluded", "needs-advisor", "conclude:deployed">>,
  <<"concluded", "needs-advisor", "main-red-revert">>,
  <<"concluded", "needs-advisor", "merged-pr">>,
  <<"concluded", "needs-advisor", "pipeline-advance">>,
  <<"concluded", "needs-advisor", "reopened-by-human">>,
  <<"concluded", "needs-advisor", "unlabeled-rescue">>,
  <<"concluded", "needs-triage", "reopened-by-human">>,
  <<"concluded", "needs-triage", "unlabeled-rescue">>,
  <<"concluded", "ready-for-agent", "main-red-revert">>,
  <<"concluded", "ready-for-agent", "reopened-by-human">>,
  <<"concluded", "wontfix", "close-not-planned">>,
  <<"concluded", "wontfix", "conclude:deployed">>,
  <<"concluded", "wontfix", "main-red-revert">>,
  <<"concluded", "wontfix", "merged-pr">>,
  <<"concluded", "wontfix", "pipeline-advance">>,
  <<"concluded", "wontfix", "reopened-by-human">>,
  <<"concluded", "wontfix", "unlabeled-rescue">>,
  <<"needs-advisor", "awaiting-release", "merged-pr">>,
  <<"needs-advisor", "concluded", "close-not-planned">>,
  <<"needs-advisor", "concluded", "close-reconcile:completed">>,
  <<"needs-advisor", "concluded", "conclude:deployed">>,
  <<"needs-advisor", "concluded", "main-red-revert">>,
  <<"needs-advisor", "concluded", "merged-pr">>,
  <<"needs-advisor", "concluded", "pipeline-advance">>,
  <<"needs-advisor", "concluded", "reopened-by-human">>,
  <<"needs-advisor", "concluded", "unlabeled-rescue">>,
  <<"needs-advisor", "needs-advisor", "close-not-planned">>,
  <<"needs-advisor", "needs-advisor", "conclude:deployed">>,
  <<"needs-advisor", "needs-advisor", "main-red-revert">>,
  <<"needs-advisor", "needs-advisor", "merged-pr">>,
  <<"needs-advisor", "needs-advisor", "pipeline-advance">>,
  <<"needs-advisor", "needs-advisor", "reopened-by-human">>,
  <<"needs-advisor", "needs-advisor", "unlabeled-rescue">>,
  <<"needs-advisor", "needs-triage", "close-not-planned">>,
  <<"needs-advisor", "needs-triage", "conclude:deployed">>,
  <<"needs-advisor", "needs-triage", "main-red-revert">>,
  <<"needs-advisor", "needs-triage", "merged-pr">>,
  <<"needs-advisor", "needs-triage", "pipeline-advance">>,
  <<"needs-advisor", "needs-triage", "reopened-by-human">>,
  <<"needs-advisor", "needs-triage", "unlabeled-rescue">>,
  <<"needs-advisor", "ready-for-agent", "close-not-planned">>,
  <<"needs-advisor", "ready-for-agent", "conclude:deployed">>,
  <<"needs-advisor", "ready-for-agent", "main-red-revert">>,
  <<"needs-advisor", "ready-for-agent", "merged-pr">>,
  <<"needs-advisor", "ready-for-agent", "pipeline-advance">>,
  <<"needs-advisor", "ready-for-agent", "reopened-by-human">>,
  <<"needs-advisor", "ready-for-agent", "unlabeled-rescue">>,
  <<"needs-advisor", "wontfix", "close-reconcile:completed">>,
  <<"needs-triage", "awaiting-release", "merged-pr">>,
  <<"needs-triage", "concluded", "close-not-planned">>,
  <<"needs-triage", "concluded", "close-reconcile:completed">>,
  <<"needs-triage", "concluded", "conclude:deployed">>,
  <<"needs-triage", "concluded", "main-red-revert">>,
  <<"needs-triage", "concluded", "merged-pr">>,
  <<"needs-triage", "concluded", "pipeline-advance">>,
  <<"needs-triage", "concluded", "reopened-by-human">>,
  <<"needs-triage", "concluded", "unlabeled-rescue">>,
  <<"needs-triage", "needs-advisor", "close-not-planned">>,
  <<"needs-triage", "needs-advisor", "conclude:deployed">>,
  <<"needs-triage", "needs-advisor", "main-red-revert">>,
  <<"needs-triage", "needs-advisor", "merged-pr">>,
  <<"needs-triage", "needs-advisor", "pipeline-advance">>,
  <<"needs-triage", "needs-advisor", "reopened-by-human">>,
  <<"needs-triage", "needs-advisor", "unlabeled-rescue">>,
  <<"needs-triage", "needs-triage", "close-not-planned">>,
  <<"needs-triage", "needs-triage", "conclude:deployed">>,
  <<"needs-triage", "needs-triage", "main-red-revert">>,
  <<"needs-triage", "needs-triage", "merged-pr">>,
  <<"needs-triage", "needs-triage", "pipeline-advance">>,
  <<"needs-triage", "needs-triage", "reopened-by-human">>,
  <<"needs-triage", "needs-triage", "unlabeled-rescue">>,
  <<"needs-triage", "ready-for-agent", "close-not-planned">>,
  <<"needs-triage", "ready-for-agent", "conclude:deployed">>,
  <<"needs-triage", "ready-for-agent", "main-red-revert">>,
  <<"needs-triage", "ready-for-agent", "merged-pr">>,
  <<"needs-triage", "ready-for-agent", "pipeline-advance">>,
  <<"needs-triage", "ready-for-agent", "reopened-by-human">>,
  <<"needs-triage", "ready-for-agent", "unlabeled-rescue">>,
  <<"needs-triage", "wontfix", "close-not-planned">>,
  <<"needs-triage", "wontfix", "close-reconcile:completed">>,
  <<"needs-triage", "wontfix", "conclude:deployed">>,
  <<"needs-triage", "wontfix", "main-red-revert">>,
  <<"needs-triage", "wontfix", "merged-pr">>,
  <<"needs-triage", "wontfix", "pipeline-advance">>,
  <<"needs-triage", "wontfix", "reopened-by-human">>,
  <<"needs-triage", "wontfix", "unlabeled-rescue">>,
  <<"ready-for-agent", "awaiting-release", "merged-pr">>,
  <<"ready-for-agent", "concluded", "close-not-planned">>,
  <<"ready-for-agent", "concluded", "close-reconcile:completed">>,
  <<"ready-for-agent", "concluded", "conclude:deployed">>,
  <<"ready-for-agent", "concluded", "main-red-revert">>,
  <<"ready-for-agent", "concluded", "merged-pr">>,
  <<"ready-for-agent", "concluded", "pipeline-advance">>,
  <<"ready-for-agent", "concluded", "reopened-by-human">>,
  <<"ready-for-agent", "concluded", "unlabeled-rescue">>,
  <<"ready-for-agent", "needs-advisor", "close-not-planned">>,
  <<"ready-for-agent", "needs-advisor", "conclude:deployed">>,
  <<"ready-for-agent", "needs-advisor", "main-red-revert">>,
  <<"ready-for-agent", "needs-advisor", "merged-pr">>,
  <<"ready-for-agent", "needs-advisor", "pipeline-advance">>,
  <<"ready-for-agent", "needs-advisor", "reopened-by-human">>,
  <<"ready-for-agent", "needs-advisor", "unlabeled-rescue">>,
  <<"ready-for-agent", "needs-triage", "close-not-planned">>,
  <<"ready-for-agent", "needs-triage", "conclude:deployed">>,
  <<"ready-for-agent", "needs-triage", "main-red-revert">>,
  <<"ready-for-agent", "needs-triage", "merged-pr">>,
  <<"ready-for-agent", "needs-triage", "pipeline-advance">>,
  <<"ready-for-agent", "needs-triage", "reopened-by-human">>,
  <<"ready-for-agent", "needs-triage", "unlabeled-rescue">>,
  <<"ready-for-agent", "ready-for-agent", "close-not-planned">>,
  <<"ready-for-agent", "ready-for-agent", "conclude:deployed">>,
  <<"ready-for-agent", "ready-for-agent", "main-red-revert">>,
  <<"ready-for-agent", "ready-for-agent", "merged-pr">>,
  <<"ready-for-agent", "ready-for-agent", "pipeline-advance">>,
  <<"ready-for-agent", "ready-for-agent", "reopened-by-human">>,
  <<"ready-for-agent", "ready-for-agent", "unlabeled-rescue">>,
  <<"ready-for-agent", "wontfix", "close-not-planned">>,
  <<"ready-for-agent", "wontfix", "close-reconcile:completed">>,
  <<"ready-for-agent", "wontfix", "conclude:deployed">>,
  <<"ready-for-agent", "wontfix", "main-red-revert">>,
  <<"ready-for-agent", "wontfix", "merged-pr">>,
  <<"ready-for-agent", "wontfix", "pipeline-advance">>,
  <<"ready-for-agent", "wontfix", "reopened-by-human">>,
  <<"ready-for-agent", "wontfix", "unlabeled-rescue">>,
  <<"wontfix", "concluded", "close-not-planned">>,
  <<"wontfix", "concluded", "conclude:deployed">>,
  <<"wontfix", "concluded", "main-red-revert">>,
  <<"wontfix", "concluded", "merged-pr">>,
  <<"wontfix", "concluded", "pipeline-advance">>,
  <<"wontfix", "concluded", "reopened-by-human">>,
  <<"wontfix", "concluded", "unlabeled-rescue">>,
  <<"wontfix", "needs-triage", "reopened-by-human">>,
  <<"wontfix", "needs-triage", "unlabeled-rescue">>,
  <<"wontfix", "ready-for-agent", "close-not-planned">>,
  <<"wontfix", "ready-for-agent", "conclude:deployed">>,
  <<"wontfix", "ready-for-agent", "main-red-revert">>,
  <<"wontfix", "ready-for-agent", "merged-pr">>,
  <<"wontfix", "ready-for-agent", "pipeline-advance">>,
  <<"wontfix", "ready-for-agent", "reopened-by-human">>,
  <<"wontfix", "ready-for-agent", "unlabeled-rescue">>,
  <<"wontfix", "wontfix", "close-not-planned">>,
  <<"wontfix", "wontfix", "conclude:deployed">>,
  <<"wontfix", "wontfix", "main-red-revert">>,
  <<"wontfix", "wontfix", "merged-pr">>,
  <<"wontfix", "wontfix", "pipeline-advance">>,
  <<"wontfix", "wontfix", "reopened-by-human">>,
  <<"wontfix", "wontfix", "unlabeled-rescue">>
}
CONSTANTS WriteReplacesLabels, PartialFailure, AdoptLive, RepairDualOnRefusal, CloseFirst, CallerReopens, ClearFlagOnReopen, SweepWaitsForCloser, RescueFromAnyStage
VARIABLES remote, cache, open, flag, out, dirty, humanReopened, closer, unreconciled, falseRetriage
vars == <<remote, cache, open, flag, out, dirty, humanReopened, closer, unreconciled, falseRetriage>>
Modes == {"ok", "fail-none", "fail-applied"} \cup (IF PartialFailure THEN {"fail-add-only", "fail-remove-only"} ELSE {})
Init ==
  /\ remote = {"needs-triage"}
  /\ cache = "needs-triage"
  /\ open = TRUE
  /\ flag = FALSE
  /\ out = "none"
  /\ dirty = FALSE
  /\ humanReopened = FALSE
  /\ closer = "idle"
  /\ unreconciled = FALSE
  /\ falseRetriage = FALSE
Origin(to, reason) ==
  IF <<cache, to, reason>> \in Allowed THEN cache
  ELSE IF AdoptLive /\ Cardinality(remote) = 1 /\ \E l \in remote: <<l, to, reason>> \in Allowed
       THEN CHOOSE l \in remote: <<l, to, reason>> \in Allowed
       ELSE "none"
Transition(to, reason, mode) ==
  LET origin == Origin(to, reason)
      exitTerm == cache \in Terminal /\ to \notin Terminal
      closeWrite == to \in Terminal /\ reason \in CloseReasons
  IN /\ origin # "none"
     /\ (closeWrite /\ CloseFirst) => ~open
     /\ open' = IF exitTerm /\ ~open /\ CallerReopens THEN TRUE ELSE open
     /\ UNCHANGED <<humanReopened, unreconciled, falseRetriage>>
     /\ IF mode = "ok"
        THEN /\ cache' = to
             /\ remote' = IF WriteReplacesLabels THEN {to} ELSE remote \cup {to}
             /\ out' = "ok"
             /\ dirty' = FALSE
             /\ flag' = IF closeWrite THEN TRUE ELSE IF exitTerm /\ ClearFlagOnReopen THEN FALSE ELSE flag
             /\ closer' = IF closeWrite /\ ~CloseFirst /\ open THEN "pending" ELSE closer
        ELSE /\ cache' = cache
             /\ out' = "failed"
             /\ UNCHANGED closer
             /\ flag' = IF exitTerm /\ ~open /\ CallerReopens /\ ClearFlagOnReopen THEN FALSE ELSE flag
             /\ remote' = CASE mode = "fail-none" -> remote
                             [] mode = "fail-applied" -> {to}
                             [] mode = "fail-add-only" -> remote \cup {to}
                             [] OTHER -> remote \cap {to}
             /\ dirty' = IF mode = "fail-none" THEN dirty ELSE TRUE
     /\ humanReopened' = IF mode = "ok" /\ closeWrite THEN FALSE ELSE humanReopened
Refuse(to, reason) ==
  /\ Origin(to, reason) = "none"
  /\ out' = IF Cardinality(remote) = 1 /\ \E l \in remote: <<l, to, reason>> \in Allowed THEN "refused-adoptable" ELSE "refused"
  /\ IF RepairDualOnRefusal /\ Cardinality(remote) > 1
     THEN /\ remote' = {cache}
          /\ dirty' = FALSE
     ELSE UNCHANGED <<remote, dirty>>
  /\ UNCHANGED <<cache, open, flag, humanReopened, closer, unreconciled, falseRetriage>>
HandEdit ==
  /\ \/ \E y \in Stages: Cardinality(remote) < 2 /\ remote' = remote \cup {y}
     \/ \E y \in remote: remote' = remote \ {y}
  /\ dirty' = TRUE
  /\ out' = "none"
  /\ UNCHANGED <<cache, open, flag, humanReopened, closer, unreconciled, falseRetriage>>
CloseIssue ==
  /\ open
  /\ open' = FALSE
  /\ closer' = "idle"
  /\ unreconciled' = IF cache \in Terminal THEN unreconciled ELSE TRUE
  /\ UNCHANGED <<remote, cache, flag, out, dirty, humanReopened, falseRetriage>>
CloseFails ==
  /\ closer = "pending"
  /\ closer' = "idle"
  /\ UNCHANGED <<remote, cache, open, flag, out, dirty, humanReopened, unreconciled, falseRetriage>>
HumanReopen ==
  /\ ~open
  /\ open' = TRUE
  /\ humanReopened' = TRUE
  /\ UNCHANGED <<remote, cache, flag, out, dirty, closer, unreconciled, falseRetriage>>
ReconcileClosed ==
  /\ ~open
  /\ cache \notin Terminal
  /\ <<cache, "concluded", "close-reconcile:completed">> \in Allowed
  /\ cache' = "concluded"
  /\ remote' = {"concluded"}
  /\ dirty' = FALSE
  /\ unreconciled' = FALSE
  /\ out' = "ok"
  /\ UNCHANGED <<open, flag, humanReopened, closer, falseRetriage>>
ReopenSweep ==
  /\ open
  /\ flag
  /\ (SweepWaitsForCloser => closer = "idle")
  /\ <<cache, "needs-triage", "reopened-by-human">> \in Allowed
  /\ cache' = "needs-triage"
  /\ remote' = {"needs-triage"}
  /\ flag' = FALSE
  /\ dirty' = FALSE
  /\ out' = "ok"
  /\ falseRetriage' = (falseRetriage \/ ~humanReopened)
  /\ humanReopened' = FALSE
  /\ UNCHANGED <<open, closer, unreconciled>>
Next ==
  \/ \E to \in Stages, reason \in Reasons, mode \in Modes: Transition(to, reason, mode)
  \/ \E to \in Stages, reason \in Reasons: Refuse(to, reason)
  \/ HandEdit
  \/ CloseIssue
  \/ CloseFails
  \/ HumanReopen
  \/ ReconcileClosed
  \/ ReopenSweep
Spec == Init /\ [][Next]_vars
TypeOK ==
  /\ remote \subseteq Stages
  /\ cache \in Stages
  /\ open \in BOOLEAN
  /\ flag \in BOOLEAN
  /\ out \in {"none", "ok", "refused", "refused-adoptable", "failed"}
  /\ dirty \in BOOLEAN
  /\ humanReopened \in BOOLEAN
  /\ closer \in {"idle", "pending"}
  /\ unreconciled \in BOOLEAN
  /\ falseRetriage \in BOOLEAN
CleanMeansCacheEqualsLabel == ~dirty => remote = {cache}
HandEditAdopted == out # "refused-adoptable"
NoDualAfterRefusal == out \in {"refused", "refused-adoptable"} => Cardinality(remote) <= 1
ClosedKeepsTerminalRecord == ~open => (cache \in Terminal \/ unreconciled)
NoFalseRetriage == ~falseRetriage
ZeroLabelRescuable == (open /\ remote = {}) => (RescueFromAnyStage \/ <<cache, "needs-triage", "unlabeled-rescue">> \in Allowed)
====
