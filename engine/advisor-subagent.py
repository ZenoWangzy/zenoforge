import json
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from guarded_supplement import Supplement, check_writers
from submission_approval import require, unique, verify_submission


def authorize(identity, host, target):
    for source in ([host, target] if target else [host]):
        with open(source) as stream:
            policy = json.load(stream, object_pairs_hook=unique)
        role = policy.get("roles", {}).get("advisor")
        if source != host and "advisor" not in policy.get("roles", {}):
            continue
        require(isinstance(role, dict) and role.get("disabled", False) is False
                and role.get("provider") == "subagent" and role.get("model") == identity.removeprefix("subagent:"),
                "missing, disabled or conflicting subagent role")


def run(mode, repo, number, main, root, home, model):
    with open(3) as ticket, open(4) as record:
        issue = json.load(ticket, object_pairs_hook=unique)
        state = json.load(record, object_pairs_hook=unique)
    require(re.fullmatch("[1-9][0-9]*", number) and re.fullmatch("[0-9a-f]{40}", main)
            and re.fullmatch(r"subagent:[a-zA-Z0-9._-]+", model), "invalid request identity")
    require(issue["number"] == int(number) and issue["state"] == "OPEN"
            and any(label["name"] == "needs-advisor" for label in issue["labels"])
            and state["state"] == "needs-advisor" and not state.get("hold")
            and not state.get("web_advisor_provider_job_id"), "expected open advisor issue")
    episode = state["advisor_episode_seq"]
    require(type(episode) is int and episode >= 0, "invalid episode")
    triage = {key: state[key] for key in ("expected_packages", "risk_class", "level", "brief_md")}
    required = triage["required_test_paths"] = state.get("required_test_paths", [])
    conditions = triage["merge_conditions_md"] = state.get("merge_conditions_md", "")
    require(isinstance(required, list) and all(isinstance(path, str) and path for path in required)
            and isinstance(conditions, str), "invalid existing obligations")
    scope = triage["expected_packages"]
    require(isinstance(scope, list) and scope and all(isinstance(p, str) and p for p in scope)
            and triage["brief_md"].strip() and triage["risk_class"] == "P2" and triage["level"] == "L4",
            "complete guarded triage first")
    snapshot = {k: issue[k] for k in ("title", "body", "comments")}
    if state.get("pending_advisor_verdict"):
        snapshot = state["pending_advisor_verdict"]["input"]
    request = dict(version=1, repo=repo, issue=int(number), episode=episode, model=model,
                   ticket=snapshot, triage=triage)
    supplement = None
    manual = state.get("manual_triage", {})
    path = f".zenoforge/evidence/guarded-review/{number}/2/supplement.sha256"
    if "supplement_sha256" in manual or (manual and subprocess.check_output(
            ["git", "--no-replace-objects", "-C", root, "log", "-1", "--format=%H", main, "--", path])):
        labels = {label["name"] for label in issue["labels"]}
        require(episode == 2 and "session-owned" in labels
                and not labels.intersection({"finish-first", "pipeline-system", "on-hold", "ready-for-agent", "tracker"})
                and not {"guarded", "advisor_decision", "advisor_plan", "run"}.intersection(state),
                "expected pending second episode")
        supplement = Supplement(root, home, repo, int(number), main, manual["supplement_sha256"])
        _, work, measurement = supplement.work(2, state)
        require(measurement["brief_md"] == triage["brief_md"] and conditions == supplement.old["merge_conditions_md"],
                "changed obligations")
        check_writers(repo, int(number), supplement.paths)
        request["manual_triage"] = manual
    if mode == "prepare":
        require(not state.get("pending_advisor_verdict"), "resolve the outstanding decision first")
        print(json.dumps(dict(request, base=main), sort_keys=True, ensure_ascii=False))
        return
    require(mode == "verify", "expected prepare or verify")
    receipt, result = verify_submission("advisor", "advisor", request, main, root, home)
    if supplement:
        supplement.advice(work, receipt, result)
        supplement.after(manual["approval"], receipt["base"])
        require(supplement.anchor(f".zenoforge/evidence/advisor/{number}/2.json") == main, "invalid new approval")
    require(result["verdict"] == "advised" and result["risk_class"] == triage["risk_class"]
            and result["level"] == triage["level"] and result["expected_packages_addendum"] == []
            and all(result[key].strip() for key in ("reasoning_md", "decision_md", "merge_conditions_md")),
            "expected guarded advice")
    tests = result["required_test_paths"]
    require(isinstance(tests, list) and tests and len(set(tests)) == len(tests), "required tests missing")
    require(set(required).issubset(tests), "missing existing test")
    require(not conditions.strip() or result["merge_conditions_md"].strip() == conditions.strip()
            or result["merge_conditions_md"].startswith(conditions.strip() + "\n"), "missing existing condition")
    for path in tests + [change["file"] for change in result["plan"]["changes"]]:
        require(isinstance(path, str) and not re.search(r"(^|/)\.{1,2}(/|$)|[\x00-\x1f\\]|^/|//", path)
                and not path.endswith(".sql") and any(path == p or path.startswith(p + "/") for p in scope),
                "outside the authorized footprint")
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    try:
        if sys.argv[1:2] == ["authorize"]:
            authorize(*sys.argv[2:])
        else:
            run(*sys.argv[1:])
    except (KeyError, ValueError, TypeError, OSError, AttributeError, subprocess.SubprocessError) as error:
        raise SystemExit(f"advisor: cannot verify submission ({error})") from None
