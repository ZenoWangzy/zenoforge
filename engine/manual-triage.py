import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from guarded_supplement import Supplement, check_writers
from submission_approval import require, unique, verify_submission


def load(source):
    with open(source) as stream:
        return json.load(stream, object_pairs_hook=unique)


def check_episode(state, labels):
    if state is None:
        require({"ready-for-agent", "session-owned"} <= labels, "expected a session-owned ready issue")
        return "ready-for-agent"
    require(set(state) == {"attempts", "advisor_episode_seq", "state", "state_changed_at",
                           "state_changed_from", "model_policy"} and state["state"] == "needs-advisor"
            and "needs-advisor" in labels and state["state_changed_from"] == ""
            and all(type(state[k]) is int and state[k] == 1 for k in ("attempts", "advisor_episode_seq")),
            "expected an unfinished first episode")
    policy = state["model_policy"]
    failure = policy["failure"]
    require(policy == dict(unit="triage", step="advisor", resume_stage="triage", failure=failure, failures=[failure])
            and failure["stage"] == failure["unit"] == "triage" and failure["role"] == failure["step"] == "work"
            and failure["status"] == 75 and failure["transition"] == "advisor", "not a deferred work request")
    prefix = "exit_status=75\n--- raw model call output ---\n"
    require(failure["evidence"].startswith(prefix), "missing deferral record")
    evidence = json.loads(failure["evidence"][len(prefix):], object_pairs_hook=unique)
    require(evidence["is_error"] is True and evidence["model_output_present"] is False
            and evidence["codex_exit_status"] == 75 and evidence["result"] == "execution admission deferred: operator PAUSE",
            "not an operator pause before output")
    return "needs-advisor"


def run(mode, repo, number, main, root, home, model, scope_path, prompt_path, schema_path, state_path, *stages):
    require(re.fullmatch("[1-9][0-9]*", number) and re.fullmatch("[0-9a-f]{40}", main)
            and re.fullmatch(r"codex:[a-zA-Z0-9._-]+:[a-zA-Z0-9._-]+", model), "invalid request identity")
    issue = load(3)
    prs = load(4)
    for pr in prs:
        require(re.fullmatch("[0-9a-f]{40}", pr["headRefOid"]), "missing pull request head")
        if pr["state"] == "OPEN":
            pr["mergeCommit"] = None
        else:
            require(pr["state"] == "MERGED" and re.fullmatch("[0-9a-f]{40}", pr["mergeCommit"]["oid"]),
                    "missing pull request merge")
    require(issue["number"] == int(number) and issue["state"] == "OPEN", "wrong or closed issue")
    labels = {label["name"] for label in issue["labels"]}
    require(not Path(state_path).is_symlink(), "invalid state location")
    state = None if not Path(state_path).exists() else load(state_path)
    scope = load(scope_path)
    supplement = None
    if "supplement_sha256" in scope:
        require({"ready-for-agent", "session-owned"} <= labels and not labels.intersection({"finish-first", "pipeline-system"})
                and not prs, "expected an unclaimed session issue")
        supplement = Supplement(root, home, repo, int(number), main, scope["supplement_sha256"])
        require(hashlib.sha256(Path(state_path).read_bytes()).hexdigest() == supplement.handoff["previous_state_sha256"]
                and state == supplement.old, "first episode changed")
        supplement.scope(scope)
        check_writers(repo, int(number), supplement.paths)
        stage = "ready-for-agent"
    else:
        stage = check_episode(state, labels)
    require(labels.intersection(stages) == {stage}, "conflicting stage labels")
    require(set(scope) - {"supplement_sha256"} == {"paths", "required_test_paths"}, "expected paths and required tests")
    for paths in (scope["paths"], scope["required_test_paths"]):
        require(isinstance(paths, list) and paths and len(paths) == len(set(paths)), "missing or repeated paths")
        for path in paths:
            require(isinstance(path, str) and path.strip() == path and path
                    and not re.search(r"(^|/)\.{1,2}(/|$)|[\x00-\x1f\\*?\[\]]|^/|//|/$|\.sql$", path),
                    "invalid guarded path")
    require(set(scope["required_test_paths"]) <= set(scope["paths"]), "required tests outside the authorized scope")
    state_hash = hashlib.sha256(json.dumps(state, sort_keys=True).encode()).hexdigest()
    request = dict(version=1, repo=repo, issue=int(number), episode=2 if supplement else 1, model=model, role="work",
                   prompt=Path(prompt_path).read_text(), schema=load(schema_path), ticket=issue, pull_requests=prs,
                   state_sha256=state_hash, scope=scope)
    if mode == "prepare":
        print(json.dumps(dict(request, base=main), sort_keys=True, ensure_ascii=False))
        return
    require(mode == "apply", "unknown operation")
    receipt, result = verify_submission("triage", "worker", request, main, root, home)
    require(result["state"] == "ready-for-agent" and result["risk_class"] == "P2" and result["level"] == "L4"
            and result["brief_md"].strip(), "expected guarded measurements")
    require(all(sorted(result[k]) == sorted(scope["paths"]) for k in ("expected_packages", "expected_paths")),
            "triage changed the approved scope")
    outside = result["external_deliverable"]
    require(set(outside) == {"required", "location", "reason"} and type(outside["required"]) is bool
            and all(isinstance(outside[k], str) and bool(outside[k].strip()) == outside["required"]
                    for k in ("location", "reason")), "incomplete operations handoff")
    references = {key: receipt[key] for key in ("request_sha256", "result_sha256", "model", "base")}
    if supplement:
        supplement.measurement(scope, receipt, result)
        supplement.after(supplement.start, receipt["base"])
        require(supplement.anchor(f".zenoforge/evidence/triage/{number}/2.json") == main, "invalid new approval")
        references["supplement_sha256"] = supplement.key
    print(json.dumps(dict(result=result, stage=stage, required_test_paths=scope["required_test_paths"],
                          manual_triage=dict(references, approval=main)), ensure_ascii=False))


if __name__ == "__main__":
    try:
        run(*sys.argv[1:])
    except (KeyError, ValueError, TypeError, OSError, AttributeError, subprocess.SubprocessError) as error:
        raise SystemExit(f"triage: cannot verify submission ({error})") from None
