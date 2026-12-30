import hashlib
import json
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "duplicate field")
    return obj


def digest(value):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value)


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


def read_object(home, key):
    require(digest(key), "invalid evidence digest")
    path = Path(home, "delivery-evidence", "objects", key)
    require(path.is_file() and not path.is_symlink(), "missing original evidence")
    raw = path.read_bytes()
    require(hashlib.sha256(raw).hexdigest() == key, "evidence changed")
    return json.loads(raw, object_pairs_hook=unique)


def run(mode, repo, number, main, root, home, model):
    def git(*args):
        return subprocess.check_output(["git", "--no-replace-objects", "-C", root, *args])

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
    if mode == "prepare":
        require(not state.get("pending_advisor_verdict"), "resolve the outstanding decision first")
        print(json.dumps(dict(request, base=main), sort_keys=True, ensure_ascii=False))
        return
    require(mode == "verify", "expected prepare or verify")
    path = f".zenoforge/evidence/advisor/{number}/{episode}.json"
    require(git("ls-tree", main, "--", path).startswith(b"100644 blob "), "missing approval on main")
    receipt = json.loads(git("show", f"{main}:{path}"), object_pairs_hook=unique)
    base = receipt["base"]
    require(re.fullmatch("[0-9a-f]{40}", base), "invalid reviewed base")
    git("merge-base", "--is-ancestor", base, main)
    require(git("diff", "--no-renames", "--name-only", "-z", base, main) == path.encode() + b"\0",
            "refresh the request against current main")
    keys = {"version", "repo", "issue", "episode", "model"}
    require(all(type(receipt[k]) is type(request[k]) and receipt[k] == request[k] for k in keys),
            "wrong approval scope")
    identities = [receipt[k + "_sha256"] for k in ("requester", "advisor", "approver")]
    require(all(map(digest, identities)) and len(set(identities)) == 3, "independent approval required")
    expires = datetime.strptime(receipt["expires_at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    require(time.time() < expires.timestamp(), "approval expired")
    require(read_object(home, receipt["request_sha256"]) == dict(request, base=base), "request changed")
    result = read_object(home, receipt["result_sha256"])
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
    except (KeyError, ValueError, TypeError, OSError, AttributeError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"advisor: cannot verify submission ({error})") from None
