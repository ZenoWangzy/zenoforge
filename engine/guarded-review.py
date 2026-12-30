import hashlib
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from guarded_supplement import Supplement, check_writers


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def unique(pairs):
    require(len(dict(pairs)) == len(pairs), "duplicate field")
    return dict(pairs)


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def read(*args):
    return subprocess.check_output(args, timeout=15, stderr=subprocess.DEVNULL)


def timestamp(value):
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


def verify(home, root, repo, issue, pr, head, tested, pinned, merged):
    def git(*args):
        return read("git", "--no-replace-objects", "-C", root, *args)

    def api(endpoint):
        return json.loads(read("gh", "api", f"repos/{repo}/{endpoint}"), object_pairs_hook=unique)

    def original(key):
        path = Path(home, "delivery-evidence", "objects", key)
        require(path.resolve() == path and path.is_file() and path.stat().st_size <= 4_000_000,
                "missing or indirect original")
        data = path.read_bytes()
        require(digest(data) == key, "original changed")
        return data.decode()

    def blob(rev, path):
        require(git("ls-tree", rev, "--", path).startswith(b"100644 blob "), "missing regular approval")
        return git("show", f"{rev}:{path}")

    def changed(start, end):
        raw = git("diff", "--no-renames", "--no-ext-diff", "--no-textconv", "--name-only", "-z", start, end)
        return set(raw.decode().split("\0")) - {""}

    def current_main():
        return read("gh", "api", f"repos/{repo}/git/ref/heads/main", "--jq", ".object.sha").decode().strip()

    require(re.fullmatch("[1-9][0-9]*", issue) and re.fullmatch("[1-9][0-9]*", pr)
            and re.fullmatch("[0-9a-f]{40}", head), "invalid target")
    state = json.load(sys.stdin, object_pairs_hook=unique)
    run = state.get("run", {})
    evidence = run.get("evidence", {})
    recorded = bool(merged and evidence.get("merged_pr", {}).get("merge_sha") == merged)
    require((recorded or state["state"] == "ready-for-agent") and state["guarded"] is True
            and state["risk_class"] == "P2" and state["level"] == "L4" and state.get("hold") is None,
            "guarded admission required")
    live = main = current_main()
    require(re.fullmatch("[0-9a-f]{40}", live), "invalid main")
    if merged:
        require(pinned and re.fullmatch("[0-9a-f]{40}", merged), "invalid merge identity")
        git("merge-base", "--is-ancestor", merged, live)
        main = git("rev-parse", "--verify", f"{merged}^1").decode().strip()
    require(not tested or main == tested, "main changed")
    prefix = f".zenoforge/evidence/guarded-review/{issue}"
    raw = blob(main, f"{prefix}/{pr}/{head}.json")
    approval = json.loads(raw, object_pairs_hook=unique)
    fingerprint = digest(raw)
    require(not pinned or fingerprint == pinned, "approval changed")
    identity = dict(version=1, repo=repo, issue=int(issue), pr=int(pr), head=head)
    keys = {"author_sha256", "reviewer_sha256", "approver_sha256", "pr_author_sha256", "scope_sha256", "review_sha256"}
    require(set(approval) == set(identity) | keys | {"base", "expires_at"}
            and all(type(approval[k]) is type(v) and approval[k] == v for k, v in identity.items())
            and all(re.fullmatch("[0-9a-f]{64}", approval[k]) for k in keys)
            and len({approval[k] for k in keys}) == len(keys), "invalid approval or roles")
    base = approval["base"]
    require(re.fullmatch("[0-9a-f]{40}", base)
            and git("merge-base", "--all", main, head).decode().splitlines() == [base], "invalid review base")
    history = [line.split() for line in git("rev-list", "--parents", f"{base}..{head}").decode().splitlines()]
    require(history and all(len(row) > 1 for row in history), "unassigned root in candidate history")
    scope_path = f"{prefix}/scope.sha256"
    manual = state.get("manual_triage", {})
    renewed = "supplement_sha256" in manual or git("log", "-1", "--format=%H", main, "--", f"{prefix}/2/supplement.sha256")
    if renewed:
        require(state["advisor_episode_seq"] == 2 and state["advisor_degraded"] is False
                and state["advisor_last_verdict"]["material"]["effective_verdict"] == "guarded",
                "second guarded decision required")
        scope_path = f"{prefix}/2/scope.sha256"
    for rev in {base, main} | {parent for row in history for parent in row[1:]}:
        require(blob(rev, scope_path) == (approval["scope_sha256"] + "\n").encode(),
                "prior assignment missing or withdrawn")
    scope = json.loads(original(approval["scope_sha256"]), object_pairs_hook=unique)
    assignment = {k: approval[k] for k in ("version", "repo", "issue", "author_sha256", "approver_sha256")}
    for key in ("guarded_at", "brief_md", "merge_conditions_md", "expected_packages", "required_test_paths"):
        assignment[key] = state[key]
    if "advisor_episode_seq" in state:
        assignment["advisor_episode_seq"] = state["advisor_episode_seq"]
    if renewed:
        assignment["manual_triage"] = manual
        assignment["advisor_approval"] = git("log", "-1", "--format=%H", main, "--",
                                           f".zenoforge/evidence/advisor/{issue}/2.json").decode().strip()
    require(json.dumps(scope, sort_keys=True) == json.dumps(assignment, sort_keys=True)
            and all(isinstance(scope[k], str) and scope[k].strip() for k in ("guarded_at", "brief_md", "merge_conditions_md")),
            "guarded assignment changed")
    files = changed(base, head)
    paths, tests = scope["expected_packages"], scope["required_test_paths"]
    for items in (paths, tests):
        require(isinstance(items, list) and items and len(set(items)) == len(items)
                and all(p and not re.search(r"(^|/)\.{1,2}(/|$)|[\x00-\x1f\\]|^/|//|/$", p) for p in items),
                "invalid scope or tests")
    require(all(not f.lower().endswith(".sql") and not f.startswith(".zenoforge/evidence/")
                and any(f == p or f.startswith(p + "/") for p in paths) for f in files)
            and files.isdisjoint(changed(base, main)), "scope, migration or main conflict")
    require(all(t in files and git("ls-tree", head, "--", t).startswith((b"100644 blob ", b"100755 blob "))
                for t in tests), "missing required test")
    report = original(approval["review_sha256"])
    for name, expected in (("Fixed point", base), ("Head", head)):
        values = re.findall(rf"(?im)^[ \t]*-?[ \t]*{name}:[ \t]*(.*)$", report)
        require(len(values) == 1 and values[0].strip() in (expected, f"\x60{expected}\x60"), "review target mismatch")
    require(re.findall(r"(?im)^[ \t]*-?[ \t]*VERDICT:[ \t]*(.*)$", report) == ["READY"], "one READY required")
    pull = api(f"pulls/{pr}")
    if merged:
        require(pull["state"] == "closed" and pull["merged"] is True and pull["merge_commit_sha"] == merged,
                "merged PR changed")
    else:
        ticket = api(f"issues/{issue}")
        blocked = {"on-hold", "needs-advisor", "needs-recut", "checks-blocked", "needs-owner",
                   "needs-info", "ready-for-human", "pipeline-system", "tracker", "finish-first"}
        require(ticket["number"] == int(issue) and ticket["state"] == "open" and "pull_request" not in ticket
                and not any(label["name"].lower() in blocked for label in ticket["labels"]), "blocked issue")
        snapshot = pull["base"]["sha"]
        require(pull["state"] == "open" and re.fullmatch("[0-9a-f]{40}", snapshot), "invalid open PR")
        git("merge-base", "--is-ancestor", snapshot, main)
    require(pull["number"] == int(pr) and pull["head"]["sha"] == head
            and pull["base"]["ref"] == "main"
            and all(pull[k]["repo"]["full_name"] == repo for k in ("head", "base"))
            and digest(pull["user"]["login"].lower().encode()) == approval["pr_author_sha256"]
            and re.search(rf"(?im)^[ \t]*Refs:?[ \t]+#{issue}(?!\d)", pull["body"]), "PR changed")
    if renewed:
        supplement = Supplement(root, home, repo, int(issue), main, manual["supplement_sha256"],
                                timestamp(pull["merged_at"]) if merged else None)
        approved = supplement.anchor(scope_path)
        supplement.anchor(f"{prefix}/{pr}/{head}.json")
        supplement.after(approved, base)
        work, advice = supplement.chain(2, state, approved)
        require(approval["author_sha256"] == supplement.author and approval["approver_sha256"] == supplement.approver
                and approval["reviewer_sha256"] not in {work["worker_sha256"], advice["advisor_sha256"]},
                "wrong assignment or reviewer")
        if not merged:
            require({"session-owned", "ready-for-agent"} <= {label["name"] for label in ticket["labels"]},
                    "session handoff changed")
            check_writers(repo, int(issue), supplement.paths, (int(pr), head))
    accepted = "guarded_review" in evidence
    require(accepted == ("guarded_review_admitted_at" in evidence), "incomplete guarded receipt")
    require(current_main() == live, "main changed")
    now = datetime.now(timezone.utc)
    at = timestamp(pull["merged_at"]) if merged else now
    admitted = evidence["guarded_review_admitted_at"] if accepted else now.strftime("%Y-%m-%dT%H:%M:%SZ")
    require(timestamp(admitted) <= at <= now and at < timestamp(approval["expires_at"]), "approval outside validity")
    binding = dict(pr_number=pr, pr_head_sha=head, review_verdict="READY",
                   reviewed_head_sha=head, guarded_review=fingerprint, guarded_review_admitted_at=admitted)
    require((recorded or run.get("outcome") is None) and "manual_delivery" not in evidence
            and all(evidence.get(k, v) == v for k, v in binding.items()), "earlier delivery exists")
    require(not pinned or accepted, "receipt withdrawn")
    require(accepted or not ({"review_verdict", "reviewed_head_sha"} & evidence.keys()), "prior review exists")
    require(not accepted or binding.items() <= evidence.items(), "receipt incomplete")
    if merged:
        expected = dict(number=int(pr), repo=repo, merge_sha=merged, merged_at=pull["merged_at"])
        require(evidence.get("merged_pr", expected) == expected, "different merge already recorded")
        print(json.dumps(dict(number=int(pr), merge_commit_sha=merged, merged_at=pull["merged_at"])))
        return
    print(json.dumps(dict(status="unchanged" if accepted else "eligible", binding=binding)))


if __name__ == "__main__":
    for key in list(os.environ):
        if key.startswith("GIT_"):
            del os.environ[key]
    os.environ.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    try:
        verify(*sys.argv[1:])
    except (KeyError, ValueError, TypeError, AttributeError, OSError, subprocess.SubprocessError) as exc:
        raise SystemExit(f"guarded review refused: {exc}") from None
