---- MODULE GitHubStageLabels ----
EXTENDS Naturals, FiniteSets
Stages == {"awaiting-pipeline-health","awaiting-pipeline-sync","awaiting-release","capacity-candidate","checks-blocked","concluded","duplicate","finish-first","needs-advisor","needs-info","needs-owner","needs-recut","needs-triage","on-hold","ready-for-agent","ready-for-human","released","tracker","wontfix"}
Edges == {
  <<"awaiting-pipeline-health", "awaiting-pipeline-health">>,
  <<"awaiting-pipeline-health", "concluded">>,
  <<"awaiting-pipeline-health", "on-hold">>,
  <<"awaiting-pipeline-health", "ready-for-agent">>,
  <<"awaiting-pipeline-health", "released">>,
  <<"awaiting-pipeline-health", "tracker">>,
  <<"awaiting-pipeline-sync", "awaiting-pipeline-health">>,
  <<"awaiting-pipeline-sync", "awaiting-pipeline-sync">>,
  <<"awaiting-pipeline-sync", "concluded">>,
  <<"awaiting-pipeline-sync", "on-hold">>,
  <<"awaiting-pipeline-sync", "ready-for-agent">>,
  <<"awaiting-pipeline-sync", "tracker">>,
  <<"awaiting-release", "awaiting-release">>,
  <<"awaiting-release", "concluded">>,
  <<"awaiting-release", "duplicate">>,
  <<"awaiting-release", "finish-first">>,
  <<"awaiting-release", "on-hold">>,
  <<"awaiting-release", "ready-for-agent">>,
  <<"awaiting-release", "released">>,
  <<"awaiting-release", "tracker">>,
  <<"awaiting-release", "wontfix">>,
  <<"capacity-candidate", "awaiting-pipeline-health">>,
  <<"capacity-candidate", "awaiting-pipeline-sync">>,
  <<"capacity-candidate", "awaiting-release">>,
  <<"capacity-candidate", "capacity-candidate">>,
  <<"capacity-candidate", "checks-blocked">>,
  <<"capacity-candidate", "concluded">>,
  <<"capacity-candidate", "duplicate">>,
  <<"capacity-candidate", "finish-first">>,
  <<"capacity-candidate", "needs-advisor">>,
  <<"capacity-candidate", "needs-info">>,
  <<"capacity-candidate", "needs-owner">>,
  <<"capacity-candidate", "needs-recut">>,
  <<"capacity-candidate", "needs-triage">>,
  <<"capacity-candidate", "on-hold">>,
  <<"capacity-candidate", "ready-for-agent">>,
  <<"capacity-candidate", "ready-for-human">>,
  <<"capacity-candidate", "tracker">>,
  <<"capacity-candidate", "wontfix">>,
  <<"checks-blocked", "checks-blocked">>,
  <<"checks-blocked", "concluded">>,
  <<"checks-blocked", "needs-advisor">>,
  <<"checks-blocked", "needs-info">>,
  <<"checks-blocked", "on-hold">>,
  <<"checks-blocked", "ready-for-agent">>,
  <<"checks-blocked", "tracker">>,
  <<"concluded", "awaiting-release">>,
  <<"concluded", "concluded">>,
  <<"concluded", "duplicate">>,
  <<"concluded", "finish-first">>,
  <<"concluded", "needs-advisor">>,
  <<"concluded", "needs-info">>,
  <<"concluded", "needs-recut">>,
  <<"concluded", "needs-triage">>,
  <<"concluded", "on-hold">>,
  <<"concluded", "ready-for-agent">>,
  <<"concluded", "released">>,
  <<"concluded", "tracker">>,
  <<"concluded", "wontfix">>,
  <<"duplicate", "concluded">>,
  <<"duplicate", "duplicate">>,
  <<"duplicate", "needs-triage">>,
  <<"duplicate", "on-hold">>,
  <<"duplicate", "ready-for-agent">>,
  <<"duplicate", "tracker">>,
  <<"finish-first", "awaiting-release">>,
  <<"finish-first", "concluded">>,
  <<"finish-first", "finish-first">>,
  <<"finish-first", "needs-info">>,
  <<"finish-first", "needs-triage">>,
  <<"finish-first", "on-hold">>,
  <<"finish-first", "ready-for-agent">>,
  <<"finish-first", "tracker">>,
  <<"needs-advisor", "awaiting-release">>,
  <<"needs-advisor", "checks-blocked">>,
  <<"needs-advisor", "concluded">>,
  <<"needs-advisor", "needs-advisor">>,
  <<"needs-advisor", "needs-info">>,
  <<"needs-advisor", "needs-recut">>,
  <<"needs-advisor", "needs-triage">>,
  <<"needs-advisor", "on-hold">>,
  <<"needs-advisor", "ready-for-agent">>,
  <<"needs-advisor", "tracker">>,
  <<"needs-info", "checks-blocked">>,
  <<"needs-info", "concluded">>,
  <<"needs-info", "needs-advisor">>,
  <<"needs-info", "needs-info">>,
  <<"needs-info", "needs-recut">>,
  <<"needs-info", "needs-triage">>,
  <<"needs-info", "on-hold">>,
  <<"needs-info", "ready-for-agent">>,
  <<"needs-info", "ready-for-human">>,
  <<"needs-info", "tracker">>,
  <<"needs-owner", "concluded">>,
  <<"needs-owner", "needs-advisor">>,
  <<"needs-owner", "needs-info">>,
  <<"needs-owner", "needs-owner">>,
  <<"needs-owner", "on-hold">>,
  <<"needs-owner", "ready-for-agent">>,
  <<"needs-owner", "tracker">>,
  <<"needs-recut", "concluded">>,
  <<"needs-recut", "needs-advisor">>,
  <<"needs-recut", "needs-info">>,
  <<"needs-recut", "needs-recut">>,
  <<"needs-recut", "needs-triage">>,
  <<"needs-recut", "on-hold">>,
  <<"needs-recut", "ready-for-agent">>,
  <<"needs-recut", "released">>,
  <<"needs-recut", "tracker">>,
  <<"needs-triage", "awaiting-pipeline-health">>,
  <<"needs-triage", "awaiting-pipeline-sync">>,
  <<"needs-triage", "awaiting-release">>,
  <<"needs-triage", "capacity-candidate">>,
  <<"needs-triage", "checks-blocked">>,
  <<"needs-triage", "concluded">>,
  <<"needs-triage", "duplicate">>,
  <<"needs-triage", "finish-first">>,
  <<"needs-triage", "needs-advisor">>,
  <<"needs-triage", "needs-info">>,
  <<"needs-triage", "needs-owner">>,
  <<"needs-triage", "needs-recut">>,
  <<"needs-triage", "needs-triage">>,
  <<"needs-triage", "on-hold">>,
  <<"needs-triage", "ready-for-agent">>,
  <<"needs-triage", "ready-for-human">>,
  <<"needs-triage", "tracker">>,
  <<"needs-triage", "wontfix">>,
  <<"on-hold", "awaiting-pipeline-health">>,
  <<"on-hold", "awaiting-pipeline-sync">>,
  <<"on-hold", "awaiting-release">>,
  <<"on-hold", "checks-blocked">>,
  <<"on-hold", "concluded">>,
  <<"on-hold", "duplicate">>,
  <<"on-hold", "finish-first">>,
  <<"on-hold", "needs-advisor">>,
  <<"on-hold", "needs-info">>,
  <<"on-hold", "needs-owner">>,
  <<"on-hold", "needs-recut">>,
  <<"on-hold", "needs-triage">>,
  <<"on-hold", "on-hold">>,
  <<"on-hold", "ready-for-agent">>,
  <<"on-hold", "ready-for-human">>,
  <<"on-hold", "released">>,
  <<"on-hold", "tracker">>,
  <<"on-hold", "wontfix">>,
  <<"ready-for-agent", "awaiting-pipeline-health">>,
  <<"ready-for-agent", "awaiting-pipeline-sync">>,
  <<"ready-for-agent", "awaiting-release">>,
  <<"ready-for-agent", "capacity-candidate">>,
  <<"ready-for-agent", "checks-blocked">>,
  <<"ready-for-agent", "concluded">>,
  <<"ready-for-agent", "duplicate">>,
  <<"ready-for-agent", "finish-first">>,
  <<"ready-for-agent", "needs-advisor">>,
  <<"ready-for-agent", "needs-info">>,
  <<"ready-for-agent", "needs-owner">>,
  <<"ready-for-agent", "needs-recut">>,
  <<"ready-for-agent", "needs-triage">>,
  <<"ready-for-agent", "on-hold">>,
  <<"ready-for-agent", "ready-for-agent">>,
  <<"ready-for-agent", "ready-for-human">>,
  <<"ready-for-agent", "tracker">>,
  <<"ready-for-agent", "wontfix">>,
  <<"ready-for-human", "checks-blocked">>,
  <<"ready-for-human", "concluded">>,
  <<"ready-for-human", "needs-advisor">>,
  <<"ready-for-human", "needs-info">>,
  <<"ready-for-human", "needs-recut">>,
  <<"ready-for-human", "needs-triage">>,
  <<"ready-for-human", "on-hold">>,
  <<"ready-for-human", "ready-for-agent">>,
  <<"ready-for-human", "ready-for-human">>,
  <<"ready-for-human", "tracker">>,
  <<"released", "concluded">>,
  <<"released", "needs-triage">>,
  <<"released", "on-hold">>,
  <<"released", "ready-for-agent">>,
  <<"released", "released">>,
  <<"released", "tracker">>,
  <<"tracker", "awaiting-release">>,
  <<"tracker", "concluded">>,
  <<"tracker", "needs-recut">>,
  <<"tracker", "needs-triage">>,
  <<"tracker", "on-hold">>,
  <<"tracker", "ready-for-agent">>,
  <<"tracker", "released">>,
  <<"tracker", "tracker">>,
  <<"untracked", "awaiting-pipeline-health">>,
  <<"untracked", "awaiting-pipeline-sync">>,
  <<"untracked", "awaiting-release">>,
  <<"untracked", "capacity-candidate">>,
  <<"untracked", "checks-blocked">>,
  <<"untracked", "concluded">>,
  <<"untracked", "duplicate">>,
  <<"untracked", "finish-first">>,
  <<"untracked", "needs-advisor">>,
  <<"untracked", "needs-info">>,
  <<"untracked", "needs-owner">>,
  <<"untracked", "needs-recut">>,
  <<"untracked", "needs-triage">>,
  <<"untracked", "on-hold">>,
  <<"untracked", "ready-for-agent">>,
  <<"untracked", "ready-for-human">>,
  <<"untracked", "released">>,
  <<"untracked", "tracker">>,
  <<"untracked", "wontfix">>,
  <<"wontfix", "concluded">>,
  <<"wontfix", "needs-triage">>,
  <<"wontfix", "on-hold">>,
  <<"wontfix", "ready-for-agent">>,
  <<"wontfix", "tracker">>,
  <<"wontfix", "wontfix">>
}
CONSTANTS IssueTarget, UnitTarget, UseWriterLock, IncludeDeployment
Actors == {"issue-loop", "unit-loop"}
Target(actor) == IF actor = "issue-loop" THEN IssueTarget ELSE UnitTarget
CurrentStage(stageLabels) == CHOOSE stage \in Stages: stage \in stageLabels
VARIABLES labels, lockOwner, phase, snapshot, readVersion, version, staleWrite
vars == <<labels, lockOwner, phase, snapshot, readVersion, version, staleWrite>>
Init ==
  /\ labels = {"awaiting-release"}
  /\ lockOwner = "none"
  /\ phase = [actor \in Actors |-> "idle"]
  /\ snapshot = [actor \in Actors |-> {}]
  /\ readVersion = [actor \in Actors |-> 0]
  /\ version = 0
  /\ staleWrite = FALSE
Read(actor) ==
  /\ actor \in Actors
  /\ phase[actor] = "idle"
  /\ (UseWriterLock => lockOwner = "none")
  /\ Cardinality(labels) = 1
  /\ <<CurrentStage(labels), Target(actor)>> \in Edges
  /\ phase' = [phase EXCEPT ![actor] = "read"]
  /\ snapshot' = [snapshot EXCEPT ![actor] = labels]
  /\ readVersion' = [readVersion EXCEPT ![actor] = version]
  /\ lockOwner' = IF UseWriterLock THEN actor ELSE lockOwner
  /\ UNCHANGED <<labels, version, staleWrite>>
Write(actor) ==
  /\ actor \in Actors
  /\ phase[actor] = "read"
  /\ (UseWriterLock => lockOwner = actor)
  /\ <<CurrentStage(snapshot[actor]), Target(actor)>> \in Edges
  /\ labels' = {Target(actor)}
  /\ phase' = [phase EXCEPT ![actor] = "done"]
  /\ lockOwner' = IF UseWriterLock THEN "none" ELSE lockOwner
  /\ version' = version + 1
  /\ staleWrite' = (staleWrite \/ (readVersion[actor] # version))
  /\ UNCHANGED <<snapshot, readVersion>>
Deploy ==
  /\ IncludeDeployment
  /\ labels = {"awaiting-release"}
  /\ lockOwner = "none"
  /\ \A actor \in Actors: phase[actor] = "idle"
  /\ labels' = {"released"}
  /\ version' = version + 1
  /\ UNCHANGED <<lockOwner, phase, snapshot, readVersion, staleWrite>>
Next ==
  \/ \E actor \in Actors: Read(actor)
  \/ \E actor \in Actors: Write(actor)
  \/ Deploy
Spec == Init /\ [][Next]_vars
TypeOK ==
  /\ labels \subseteq Stages
  /\ lockOwner \in Actors \cup {"none"}
  /\ phase \in [Actors -> {"idle", "read", "done"}]
  /\ snapshot \in [Actors -> SUBSET Stages]
  /\ readVersion \in [Actors -> Nat]
  /\ version \in 0..2
  /\ staleWrite \in BOOLEAN
TargetsAreLabels == IssueTarget \in Stages /\ UnitTarget \in Stages
OneStageLabel == Cardinality(labels) <= 1
EveryStageHasExit == \A from \in Stages: \E to \in Stages: to # from /\ <<from, to>> \in Edges
NoStaleWrite == ~staleWrite
====
