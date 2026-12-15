import json
import re
import sys


CLEARABLE_PARKED_REASONS = {
    "main-red",
    "recut-children",
    "dep-dead-repeat",
    "repair-breaker",
    "supervisor-arbitration-cap",
    "supervisor-cap-triage-reask",
    "recut-refused-unpushed",
    "worker-command-build-failed",
    "supervisor-park",
    "main-red-guard",
    "obsolete-close-failed",
    "state-reconcile",
}


def _integer(value):
    return type(value) is int


def _positive_integer(value):
    return _integer(value) and value > 0


def _history_rows(unit):
    history = unit.get("history")
    return history if isinstance(history, list) else []


def _has_history(unit, stage):
    return any(row.get("stage") == stage for row in _history_rows(unit) if isinstance(row, dict))


def _last_history_stage(unit, excluded):
    return next((row.get("stage") for row in reversed(_history_rows(unit))
                 if isinstance(row, dict) and row.get("stage") not in excluded), None)


def _full_sha(value):
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{40}", value) is not None


def _active_stack_wait(unit):
    return unit.get("stage") == "blocked-external" and unit.get("stacked_on") is not None and unit.get("stacked_on_released") is not True


def prerequisite_issue(unit):
    stage = unit.get("stage")
    reason = unit.get("parked_reason")
    if _active_stack_wait(unit):
        return None
    waiting = stage == "blocked-external" or (
        stage == "parked" and reason in (None, "waiting-predecessor", "dep-dead-repeat")
    )
    if not waiting:
        return None
    for field in ("blocked_on", "dep_wait_delivery"):
        value = unit.get(field)
        if _positive_integer(value):
            return value
    return None


def factory_clearable_backlog_class(unit):
    stage = unit.get("stage")
    reason = unit.get("parked_reason")
    if stage == "blocked-external":
        if _active_stack_wait(unit):
            return None
        if prerequisite_issue(unit) is not None:
            return "blocked-prerequisite"
        if unit.get("size_recut_pending") is True and _positive_integer(unit.get("issue")):
            return "blocked-size-recut"
        return None
    if stage != "parked":
        return None
    if reason == "main-red" and not _full_sha(unit.get("parked_main_red_sha")):
        return None
    if reason == "main-red-guard" and not _has_history(unit, "supervisor-park"):
        return None
    if reason == "supervisor-park" and not _has_history(unit, "supervisor-park"):
        return None
    if reason == "obsolete-close-failed" and not (_integer(unit.get("issue")) and unit["issue"] > 0):
        return None
    if reason == "state-reconcile" and not (_positive_integer(unit.get("issue")) and unit.get("size_recut_pending") is True):
        return None
    if reason == "recut-children" and not (_integer(unit.get("issue")) and unit["issue"] > 0):
        return None
    if reason == "dep-dead-repeat" and not (_integer(unit.get("dep_wait_delivery")) and unit["dep_wait_delivery"] > 0):
        return None
    if reason == "repair-breaker" and not (_has_history(unit, "repair-breaker") or isinstance(unit.get("report_gate_fail"), dict)):
        return None
    if reason == "recut-refused-unpushed" and not _full_sha(unit.get("recut_refused_head")):
        return None
    if reason == "worker-command-build-failed":
        failure = unit.get("dispatch_command_failure")
        if not isinstance(failure, dict) or not _full_sha(failure.get("head_sha")):
            return None
        if failure.get("pending_stage") not in {"implement-pending", "repair-pending", "review-pending", "rereview-pending"}:
            return None
    if reason == "token-hard-park":
        if not (_positive_integer(unit.get("issue")) and not _has_history(unit, "dead-park-exit")
                and any(row.get("stage") == "token-park" and str(row.get("result", "")).startswith("hard")
                        for row in _history_rows(unit) if isinstance(row, dict))):
            return None
        return reason
    if reason == "ticket-stop-loss":
        exit_stages = {"supervisor-budget-park", "supervisor-cap-triage-park", "supervisor-requeue-failed"}
        if not (_positive_integer(unit.get("issue")) and unit.get("awaiting_release_pending") is not True
                and unit.get("supervisor_owned") is not True and unit.get("hold_handoff_waiting") is not True
                and _last_history_stage(unit, ()) in exit_stages):
            return None
        return reason
    if reason == "supervisor-budget":
        retry_stages = {"supervisor-budget-park", "supervisor-cap-triage-park", "supervisor-requeue-failed"}
        has_issue = _positive_integer(unit.get("issue"))
        has_capped_pr = _positive_integer(unit.get("pr")) and _has_history(unit, "supervisor-cap-default")
        if not ((has_issue or has_capped_pr) and unit.get("awaiting_release_pending") is not True
                and unit.get("supervisor_owned") is not True and unit.get("hold_handoff_waiting") is not True
                and _last_history_stage(unit, {"supervisor-cap-default"}) in retry_stages):
            return None
        return reason
    if reason in CLEARABLE_PARKED_REASONS:
        return reason
    if reason == "supervisor-cap-exhausted" and unit.get("cap_exhausted_by") != "no-answer":
        if _has_history(unit, reason):
            return reason
    if isinstance(reason, str) and reason.startswith("self-check environment failure:"):
        report = unit.get("implementation_report") or unit.get("report")
        report_hash = unit.get("self_check_report_hash")
        has_report_exit = isinstance(report, str) and bool(report) and isinstance(report_hash, str) and re.fullmatch(r"[0-9a-f]{64}", report_hash)
        if _full_sha(unit.get("stop_loss_environment_pin")) or _full_sha(unit.get("stop_loss_park_head")) or has_report_exit:
            return "environment-retry"
    if (isinstance(reason, str) and reason.startswith("stop-loss same failure:")
            and _positive_integer(unit.get("stop_loss_park_epoch"))
            and _full_sha(unit.get("stop_loss_park_main"))
            and _full_sha(unit.get("stop_loss_park_head"))):
        return "same-failure-retry"
    if reason in (None, "waiting-predecessor") and prerequisite_issue(unit) is not None:
        return "blocked-prerequisite"
    return None


def summarize_factory_clearable_backlog(units):
    counts = {}
    prerequisites = set()
    for unit in units:
        if not isinstance(unit, dict):
            continue
        prerequisite = prerequisite_issue(unit)
        if prerequisite is not None:
            prerequisites.add(prerequisite)
        key = factory_clearable_backlog_class(unit)
        if key is not None:
            counts[key] = counts.get(key, 0) + 1
    return {
        "count": sum(counts.values()),
        "classes": [{"name": name, "count": counts[name]} for name in sorted(counts)],
        "prerequisites": sorted(prerequisites),
    }


def _read_units(path):
    with open(path, encoding="utf-8") as source:
        document = json.load(source)
    units = document.get("units") if isinstance(document, dict) else None
    if not isinstance(units, list):
        raise ValueError("units.json must contain a units array")
    return units


def main(argv):
    if len(argv) != 3 or argv[1] not in {"summary", "prerequisites"}:
        return 2
    try:
        units = _read_units(argv[2])
    except (OSError, ValueError, TypeError):
        return 1
    if argv[1] == "summary":
        json.dump(summarize_factory_clearable_backlog(units), sys.stdout, separators=(",", ":"))
        sys.stdout.write("\n")
        return 0
    issues = {prerequisite_issue(unit) for unit in units if isinstance(unit, dict)}
    for issue in sorted(issue for issue in issues if issue is not None):
        sys.stdout.write(f"{issue}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
