---- MODULE WaitingStates ----
EXTENDS UnitLifecycle
CONSTANTS Scenario, MissingSessionFixed, SizeRecutAdvisorHandoff
VARIABLES waiting, environment

DispatchHeld == {
  "held/aged-pr-reserved"
  , "held/footprint-owners-unreadable"
  , "held/issue-state-unavailable"
  , "held/issue-held"
  , "held/issue-repo-unknown"
  , "held/issue-not-ready"
  , "held/issue-path-check-unavailable"
  , "held/issue-path-comment-failed"
  , "held/issue-path-label-failed"
  , "held/issue-paths-missing"
  , "held/merged-refs-pr-unavailable"
  , "held/merged-refs-conclusion-failed"
  , "held/merged-refs-ledger-close-failed"
  , "held/merged-refs-ruling-unavailable"
  , "held/merged-issue-evidence-unreadable"
  , "held/merged-issue-evidence-missing"
  , "held/merged-issue-ledger-close-failed"
  , "held/checkpoint-restored"
  , "held/claim-issue-key-unavailable"
  , "held/claim-issue-unreadable"
  , "held/claim-lost-before-launch"
  , "held/claim-lost-before-size-admission"
  , "held/claim-owned"
  , "held/claim-owner-empty"
  , "held/claim-owner-unavailable"
  , "held/claim-prepare-failed"
  , "held/claim-unit-json-invalid"
  , "held/claim-unit-key-unavailable"
  , "held/claim-unknown"
  , "held/dispatch-start-refused"
  , "held/legacy-lane-migration-failed"
  , "held/footprint-room"
  , "held/footprint-snapshot-unknown"
  , "held/invalid-claim-key"
  , "held/live-worker"
  , "held/model-policy-refused"
  , "held/open-PR-census-unknown"
  , "held/open-PR-for-issue"
  , "held/placement-refused"
  , "held/placement-unknown"
  , "held/priority-hold-clear-failed"
  , "held/refill-ledger-stopped"
  , "held/repair-cap-admission"
  , "held/repair-runtime-admission"
  , "held/restored-unit-json-invalid"
  , "held/restored-unit-unreadable"
  , "held/reviewer-git-identity-failed"
  , "held/room-for-refused"
  , "held/self-check-before-review-failed"
  , "held/self-check-before-review-route-failed"
  , "held/self-check-pending"
  , "held/size-admission-deferred"
  , "held/size-admission-start-failed"
  , "held/start-silent-breaker"
  , "held/tick-deadline"
  , "held/unit-row-missing"
  , "held/unit-row-unreadable"
  , "held/worker-command-build-failed"
  , "held/worker-command-build-failed-ledger-write-failed"
  , "held/worker-command-build-state-clear-failed"
  , "held/worker-command-build-state-failed"
  , "held/worker-pidfile-create-failed"
  , "held/worker-pidfile-empty"
  , "held/worker-pidfile-unavailable"
}
QueueWaits == {
  "queue/advisor-route"
  , "queue/advisor-running"
  , "queue/aged-pr-reserved"
  , "queue/blocked-run"
  , "queue/branch-ownership"
  , "queue/body-blocked"
  , "queue/capacity"
  , "queue/clone-unavailable"
  , "queue/dep-marker"
  , "queue/dispatch-claim-not-started"
  , "queue/draft-ci-proof"
  , "queue/teammate-claim"
  , "queue/teammate-claim-unavailable"
  , "queue/focus-release"
  , "queue/footprint-cap"
  , "queue/footprint-error"
  , "queue/footprint-wait"
  , "queue/handoff-conflict"
  , "queue/handoff-delivery"
  , "queue/handoff-integration"
  , "queue/handoff-pending"
  , "queue/hold-handoff"
  , "queue/host-capacity"
  , "queue/human-feedback"
  , "queue/implement-cap"
  , "queue/loop-breaker-refill"
  , "queue/merged-issue"
  , "queue/no-pr"
  , "queue/no-task"
  , "queue/pick"
  , "queue/picker-unavailable"
  , "queue/placement-unknown"
  , "queue/pr-conflict"
  , "queue/pr-head"
  , "queue/previous-worktree-unavailable"
  , "queue/priority-wait"
  , "queue/refill-room"
  , "queue/refill-stage"
  , "queue/repair-cap"
  , "queue/repair-runtime"
  , "queue/rescued-checkout-unavailable"
  , "queue/rescued-handoff-conflict"
  , "queue/review-target"
  , "queue/reviewer-wait"
  , "queue/room-for"
  , "queue/self-check"
  , "queue/self-check-environment-park"
  , "queue/self-fix-refill"
  , "queue/size-admission"
  , "queue/size-admission-deferred"
  , "queue/size-admission-start"
  , "queue/stacked-clone-unavailable"
  , "queue/stop-loss-refill"
  , "queue/supervisor-owned"
  , "queue/tick-deadline"
  , "queue/token-gate-refill"
  , "queue/wip-limit"
}
WaitingFields == {
  "field/advisor-running", "field/arbiter-daily-cap", "field/arbiter-no-change", "field/arbiter-retry-after",
  "field/awaiting-release-pending", "field/ci-checks-pending", "field/closed-pr-retirement-queued",
  "field/ci-deferred", "field/ci-slot-wait", "field/dependency-delivery",
  "field/footprint-wait", "field/hold-handoff-lookup", "field/hold-handoff-waiting",
  "field/merge-rebase-pending", "field/pr-open-held", "field/precheck-running", "field/priority-hold",
  "field/reviewer-family-wait", "field/self-check-deferred-125", "field/self-check-deferred-75",
  "field/self-check-running", "field/size-recut-needs-advisor", "field/size-recut-pending", "field/stack-pr-closed", "field/stack-pr-unreleased",
  "field/stack-pr-unknown", "field/stack-pr-unapproved", "field/supervisor-hold", "field/supervisor-no-change"
}
Parked == {
  "parked/cap-recut-failed"
  , "parked/dep-dead-repeat"
  , "parked/handoff-not-transferred"
  , "parked/head-hold"
  , "parked/issue-held"
  , "parked/main-red"
  , "parked/main-red-guard"
  , "parked/merge-head-moved"
  , "parked/merge-transient-exhausted"
  , "parked/needs-info-unavailable"
  , "parked/obsolete-close-failed"
  , "parked/on-hold"
  , "parked/preserved-clone-hold"
  , "parked/recut-children"
  , "parked/recut-refused-unpushed"
  , "parked/repair-breaker"
  , "parked/session-owned"
  , "parked/state-reconcile"
  , "parked/stop-loss-same-failure"
  , "parked/superseded"
  , "parked/supervisor-arbitration-cap"
  , "parked/supervisor-budget"
  , "parked/supervisor-cap-exhausted"
  , "parked/supervisor-cap-founder"
  , "parked/supervisor-cap-triage-reask"
  , "parked/supervisor-park-legacy"
  , "parked/supervisor-park-recorded"
  , "parked/ticket-stop-loss"
  , "parked/token-hard-park"
  , "parked/unlabeled"
  , "parked/waiting-predecessor"
  , "parked/worker-command-build-failed"
}
UnconfirmedParkExits == {
  "parked/cap-recut-failed"
  , "parked/handoff-not-transferred"
  , "parked/head-hold"
  , "parked/needs-info-unavailable"
  , "parked/preserved-clone-hold"
  , "parked/session-owned"
  , "parked/state-reconcile"
  , "parked/supervisor-park-legacy"
  , "parked/superseded"
  , "parked/token-hard-park"
  , "parked/unlabeled"
}
Waiting == DispatchHeld \cup QueueWaits \cup WaitingFields \cup Parked \cup {"self-fix-pending", "self-fix-record-missing", "gate-wait"}
Progress == {"worker-started", "worker-returned", "wait-resolved", "repair-pending", "park-released", "supervisor-review", "closed"}
Environments == [session : {"present", "missing"}, build : {"accepted", "refused"},
                 pr : {"open", "closed", "none"}, blocked : BOOLEAN, expired : BOOLEAN]
Bound == 3

KnownHeld == {
  "held/aged-pr-reserved"
  , "held/footprint-owners-unreadable"
  , "held/issue-state-unavailable"
  , "held/issue-held"
  , "held/issue-repo-unknown"
  , "held/issue-not-ready"
  , "held/issue-path-check-unavailable"
  , "held/issue-path-comment-failed"
  , "held/issue-path-label-failed"
  , "held/issue-paths-missing"
  , "held/merged-refs-pr-unavailable"
  , "held/merged-refs-conclusion-failed"
  , "held/merged-refs-ledger-close-failed"
  , "held/merged-refs-ruling-unavailable"
  , "held/merged-issue-evidence-unreadable"
  , "held/merged-issue-evidence-missing"
  , "held/merged-issue-ledger-close-failed"
  , "held/checkpoint-restored"
  , "held/claim-issue-key-unavailable"
  , "held/claim-issue-unreadable"
  , "held/claim-lost-before-launch"
  , "held/claim-lost-before-size-admission"
  , "held/claim-owned"
  , "held/claim-owner-empty"
  , "held/claim-owner-unavailable"
  , "held/claim-prepare-failed"
  , "held/claim-unit-json-invalid"
  , "held/claim-unit-key-unavailable"
  , "held/claim-unknown"
  , "held/dispatch-start-refused"
  , "held/legacy-lane-migration-failed"
  , "held/footprint-room"
  , "held/footprint-snapshot-unknown"
  , "held/invalid-claim-key"
  , "held/live-worker"
  , "held/model-policy-refused"
  , "held/open-PR-census-unknown"
  , "held/open-PR-for-issue"
  , "held/placement-refused"
  , "held/placement-unknown"
  , "held/priority-hold-clear-failed"
  , "held/refill-ledger-stopped"
  , "held/repair-cap-admission"
  , "held/repair-runtime-admission"
  , "held/restored-unit-json-invalid"
  , "held/restored-unit-unreadable"
  , "held/reviewer-git-identity-failed"
  , "held/room-for-refused"
  , "held/self-check-before-review-failed"
  , "held/self-check-before-review-route-failed"
  , "held/self-check-pending"
  , "held/size-admission-deferred"
  , "held/size-admission-start-failed"
  , "held/start-silent-breaker"
  , "held/tick-deadline"
  , "held/unit-row-missing"
  , "held/unit-row-unreadable"
  , "held/worker-command-build-failed"
  , "held/worker-command-build-failed-ledger-write-failed"
  , "held/worker-command-build-state-clear-failed"
  , "held/worker-command-build-state-failed"
  , "held/worker-pidfile-create-failed"
  , "held/worker-pidfile-empty"
  , "held/worker-pidfile-unavailable"
}
KnownQueue == {
  "queue/advisor-route"
  , "queue/advisor-running"
  , "queue/aged-pr-reserved"
  , "queue/blocked-run"
  , "queue/branch-ownership"
  , "queue/body-blocked"
  , "queue/capacity"
  , "queue/clone-unavailable"
  , "queue/dep-marker"
  , "queue/dispatch-claim-not-started"
  , "queue/draft-ci-proof"
  , "queue/focus-release"
  , "queue/footprint-cap"
  , "queue/footprint-error"
  , "queue/footprint-wait"
  , "queue/handoff-conflict"
  , "queue/handoff-delivery"
  , "queue/handoff-integration"
  , "queue/handoff-pending"
  , "queue/hold-handoff"
  , "queue/host-capacity"
  , "queue/human-feedback"
  , "queue/implement-cap"
  , "queue/loop-breaker-refill"
  , "queue/merged-issue"
  , "queue/no-pr"
  , "queue/no-task"
  , "queue/pick"
  , "queue/picker-unavailable"
  , "queue/placement-unknown"
  , "queue/pr-conflict"
  , "queue/pr-head"
  , "queue/previous-worktree-unavailable"
  , "queue/priority-wait"
  , "queue/refill-room"
  , "queue/refill-stage"
  , "queue/repair-cap"
  , "queue/repair-runtime"
  , "queue/rescued-checkout-unavailable"
  , "queue/rescued-handoff-conflict"
  , "queue/review-target"
  , "queue/reviewer-wait"
  , "queue/teammate-claim"
  , "queue/teammate-claim-unavailable"
  , "queue/room-for"
  , "queue/self-check"
  , "queue/self-check-environment-park"
  , "queue/self-fix-refill"
  , "queue/size-admission"
  , "queue/size-admission-deferred"
  , "queue/size-admission-start"
  , "queue/stacked-clone-unavailable"
  , "queue/stop-loss-refill"
  , "queue/supervisor-owned"
  , "queue/tick-deadline"
  , "queue/token-gate-refill"
  , "queue/wip-limit"
}
KnownFields == {
  "field/advisor-running", "field/arbiter-daily-cap", "field/arbiter-no-change", "field/arbiter-retry-after",
  "field/awaiting-release-pending", "field/ci-checks-pending", "field/closed-pr-retirement-queued",
  "field/ci-deferred", "field/ci-slot-wait", "field/dependency-delivery",
  "field/footprint-wait", "field/hold-handoff-lookup", "field/hold-handoff-waiting",
  "field/merge-rebase-pending", "field/pr-open-held", "field/precheck-running", "field/priority-hold",
  "field/reviewer-family-wait", "field/self-check-deferred-125", "field/self-check-deferred-75",
  "field/self-check-running", "field/size-recut-needs-advisor", "field/size-recut-pending", "field/stack-pr-closed", "field/stack-pr-unreleased",
  "field/stack-pr-unknown", "field/stack-pr-unapproved", "field/supervisor-hold", "field/supervisor-no-change"
}
KnownParks == {
  "parked/cap-recut-failed"
  , "parked/dep-dead-repeat"
  , "parked/handoff-not-transferred"
  , "parked/head-hold"
  , "parked/issue-held"
  , "parked/main-red"
  , "parked/main-red-guard"
  , "parked/merge-head-moved"
  , "parked/merge-transient-exhausted"
  , "parked/needs-info-unavailable"
  , "parked/obsolete-close-failed"
  , "parked/on-hold"
  , "parked/preserved-clone-hold"
  , "parked/recut-children"
  , "parked/recut-refused-unpushed"
  , "parked/repair-breaker"
  , "parked/session-owned"
  , "parked/state-reconcile"
  , "parked/stop-loss-same-failure"
  , "parked/superseded"
  , "parked/supervisor-arbitration-cap"
  , "parked/supervisor-budget"
  , "parked/supervisor-cap-exhausted"
  , "parked/supervisor-cap-founder"
  , "parked/supervisor-cap-triage-reask"
  , "parked/supervisor-park-legacy"
  , "parked/supervisor-park-recorded"
  , "parked/ticket-stop-loss"
  , "parked/token-hard-park"
  , "parked/unlabeled"
  , "parked/waiting-predecessor"
  , "parked/worker-command-build-failed"
}
KnownUnconfirmedParkExits == {
  "parked/cap-recut-failed"
  , "parked/handoff-not-transferred"
  , "parked/head-hold"
  , "parked/needs-info-unavailable"
  , "parked/preserved-clone-hold"
  , "parked/session-owned"
  , "parked/state-reconcile"
  , "parked/supervisor-park-legacy"
  , "parked/superseded"
  , "parked/token-hard-park"
  , "parked/unlabeled"
}

CannotRetire == {"queue/hold-handoff", "field/hold-handoff-waiting", "field/hold-handoff-lookup", "field/awaiting-release-pending", "field/pr-open-held"}
StageOf(s) ==
  CASE s \in Parked -> "parked"
    [] s \in {"self-fix-pending", "self-fix-record-missing", "field/self-check-running", "field/self-check-deferred-125", "field/self-check-deferred-75"} -> "review-pending"
    [] s = "gate-wait" -> "repair"
    [] s = "field/pr-open-held" -> "implement"
    [] s \in {"field/ci-checks-pending", "field/ci-slot-wait", "field/precheck-running"} -> "ready-to-merge"
    [] s = "field/awaiting-release-pending" -> "merged"
    [] s \in {"field/supervisor-hold", "field/supervisor-no-change", "field/arbiter-no-change", "field/arbiter-daily-cap", "field/arbiter-retry-after"} -> "supervisor-review"
    [] s \in {"field/dependency-delivery", "field/size-recut-needs-advisor", "field/size-recut-pending", "field/stack-pr-closed", "field/stack-pr-unreleased", "field/stack-pr-unknown", "field/stack-pr-unapproved"} -> "blocked-external"
    [] OTHER -> "implement-pending"
RowsAt(stage) == {<<u, stage>> : u \in Units}
Retire(s, e) == e.pr = "closed" /\ ~e.blocked /\ s \notin CannotRetire /\ LegalEdge(StageOf(s), "closed")
DeferredChecks == {"field/self-check-deferred-125", "field/self-check-deferred-75"}
TimedWaits == {"gate-wait", "parked/supervisor-park-recorded", "field/supervisor-hold"}

Outcomes(s, e) ==
  IF s \notin Waiting THEN {s}
  ELSE IF Retire(s, e) THEN {s, "closed"}
  ELSE IF s = "gate-wait" THEN
    IF e.expired THEN {s, "worker-returned"} ELSE IF ~e.blocked THEN {s, "worker-started"} ELSE {s}
  ELSE IF s = "parked/supervisor-park-recorded" THEN
    IF e.expired \/ ~e.blocked THEN {s, "supervisor-review"} ELSE {s}
  ELSE IF s = "field/supervisor-hold" THEN
    IF e.expired THEN {s, "closed"} ELSE IF ~e.blocked THEN {s, "wait-resolved"} ELSE {s}
  ELSE IF s \in {"field/arbiter-retry-after", "field/arbiter-daily-cap"} THEN
    IF e.expired /\ ~e.blocked THEN {s, "wait-resolved"} ELSE {s}
  ELSE IF s = "field/pr-open-held" THEN
    IF ~e.blocked /\ e.expired THEN {s, "supervisor-review"}
    ELSE IF ~e.blocked /\ e.build = "accepted" THEN {s, "wait-resolved"} ELSE {s}
  ELSE IF s = "field/size-recut-needs-advisor" THEN
    IF SizeRecutAdvisorHandoff /\ ~e.blocked THEN {s, "closed"} ELSE {s}
  ELSE IF s \in {"self-fix-pending", "self-fix-record-missing"} THEN
    IF e.session = "missing" /\ MissingSessionFixed /\ ~e.blocked /\ LegalEdge(StageOf(s), "repair-pending") THEN {s, "repair-pending"}
    ELSE IF s = "self-fix-pending" /\ e.session = "present" /\ e.build = "accepted" /\ ~e.blocked THEN {s, "worker-started"}
    ELSE {s}
  ELSE IF s \in DispatchHeld \cup QueueWaits THEN
    IF e.session = "present" /\ e.build = "accepted" /\ ~e.blocked THEN {s, "worker-started"} ELSE {s}
  ELSE IF s \in WaitingFields THEN
    IF ~e.blocked /\ (s \notin DeferredChecks \/ e.build = "accepted") THEN {s, "wait-resolved"} ELSE {s}
  ELSE IF s \in Parked \ UnconfirmedParkExits THEN
    IF ~e.blocked THEN {s, "park-released"} ELSE {s}
  ELSE {s}

RECURSIVE ReachWaiting(_, _, _)
ReachWaiting(S, e, n) ==
  IF n = 0 THEN S
  ELSE ReachWaiting(UNION {Outcomes(s, e) : s \in S}, e, n - 1)
BoundedExit == waiting \notin Waiting \/ ReachWaiting({waiting}, environment, Bound) \cap Progress # {}

KnownGap(s, e) ==
  /\ ~Retire(s, e)
  /\ \/ s = "self-fix-record-missing" /\ (e.session = "present" \/ ~MissingSessionFixed \/ e.blocked)
     \/ s = "self-fix-pending" /\
          (IF e.session = "missing" THEN ~MissingSessionFixed \/ e.blocked ELSE e.blocked \/ e.build = "refused")
     \/ s \in KnownHeld \cup KnownQueue /\ (e.blocked \/ e.build = "refused" \/ e.session = "missing")
     \/ s \in KnownFields \ {"field/supervisor-hold", "field/pr-open-held", "field/arbiter-retry-after", "field/arbiter-daily-cap"} /\ (e.blocked \/ (s \in DeferredChecks /\ e.build = "refused"))
     \/ s = "field/size-recut-needs-advisor" /\ (~SizeRecutAdvisorHandoff \/ e.blocked)
     \/ s = "field/pr-open-held" /\ (e.blocked \/ (~e.expired /\ e.build = "refused"))
     \/ s \in {"field/arbiter-retry-after", "field/arbiter-daily-cap"} /\ (e.blocked \/ ~e.expired)
     \/ s \in KnownParks \ {"parked/supervisor-park-recorded"} /\ (e.blocked \/ s \in KnownUnconfirmedParkExits)
     \/ s \in TimedWaits /\ ~e.expired /\ e.blocked
NoUnexpectedGaps == BoundedExit \/ KnownGap(waiting, environment)

InitialPairs ==
  CASE Scenario = "missing" -> {<<"self-fix-pending", [session |-> "missing", build |-> "refused", pr |-> "open", blocked |-> FALSE, expired |-> FALSE]>>}
    [] Scenario = "missing-record" -> {<<"self-fix-record-missing", [session |-> "missing", build |-> "refused", pr |-> "open", blocked |-> FALSE, expired |-> FALSE]>>}
    [] Scenario = "present" -> {<<"self-fix-pending", [session |-> "present", build |-> "accepted", pr |-> "open", blocked |-> FALSE, expired |-> FALSE]>>}
    [] Scenario = "size-recut-needs-advisor" -> {<<"field/size-recut-needs-advisor", [session |-> "present", build |-> "accepted", pr |-> "none", blocked |-> FALSE, expired |-> FALSE]>>}
    [] OTHER -> Waiting \X Environments
InitWaiting == /\ waiting \in Waiting
               /\ environment \in Environments
               /\ <<waiting, environment>> \in InitialPairs
               /\ rows = RowsAt(StageOf(waiting))
NextWaiting == /\ waiting' \in Outcomes(waiting, environment)
               /\ environment' = environment
               /\ rows' = CASE waiting' = "closed" -> RowsAt("closed")
                             [] waiting' = "repair-pending" -> RowsAt("repair-pending")
                             [] waiting' = "supervisor-review" -> RowsAt("supervisor-review")
                             [] OTHER -> rows
WaitingSpec == InitWaiting /\ [][NextWaiting]_<<waiting, environment, rows>>
====
