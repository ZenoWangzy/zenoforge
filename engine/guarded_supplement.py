import hashlib
import json
import re
import subprocess
from datetime import datetime, timezone
from pathlib import Path

from submission_approval import digest, read_object, require, unique, verify_submission


def scrub(text):
    return subprocess.check_output(["bash", "-ec", 'source "$1"; scrub_git_object_ids', "_",
                                    Path(__file__).parent / "lib.d/guarded-write.sh"], input=text.encode()).decode().rstrip("\n")


def applied_measurement(raw, request, precut):
    result = dict(raw, brief_md=scrub(raw["brief_md"]))
    if raw["external_deliverable"]["required"]:
        require(precut is ("\nProvenance for this run: this ticket was cut by the maintainer's own /to-tickets run" in request["prompt"]),
                "precut provenance changed")
        phase = re.match(r"AGENT_PHASE for this run: ([0-9]+)\n", request["prompt"])
        require(phase, "missing approved triage phase")
        script = """
source "$1"
result="$(cat)"
location="$(jq -r .external_deliverable.location <<< "$result")"
reason="$(jq -r .external_deliverable.reason <<< "$result")"
if [[ "$4" == True ]]; then
  brief="$(triage_precut_brief needs-advisor ready-for-agent "$(jq -r .brief_md <<< "$result")")"
else
  brief="$(triage_downgraded_brief "$2" P2 L4 "$3" "$(jq -r .brief_md <<< "$result")")"
fi
brief="$(triage_release_brief "$location" "$reason" "$brief")"
triage_release_obligation "$location" "$reason" <<< "$result" | jq --rawfile brief /dev/fd/3 '.brief_md=($brief | rtrimstr("\\n"))' 3<<< "$brief"
"""
        result = json.loads(subprocess.check_output(["bash", "-ec", script, "_", Path(__file__).parent / "lib.d/manual-triage.sh",
                                                     str(request["issue"]), phase[1], str(precut)],
                                                    input=json.dumps(result).encode()))
    return result


def check_writers(repo, issue, paths, candidate=None):
    owner, name = repo.split("/")
    query = """query($owner:String!, $name:String!, $endCursor:String) {
      repository(owner:$owner,name:$name) {
        pullRequests(states:OPEN,first:25,after:$endCursor) {
          totalCount pageInfo { hasNextPage endCursor }
          nodes { number headRefOid headRefName title body changedFiles files(first:100) { totalCount nodes { path changeType } } }
        }
      }
    }"""

    def api(*args):
        return json.loads(subprocess.check_output(["gh", "api", *args], timeout=60), object_pairs_hook=unique)

    pages = api("graphql", "--paginate", "--slurp", "-f", "query=" + query, "-f", "owner=" + owner, "-f", "name=" + name)
    heads = {}
    require(pages and all(not page.get("errors") for page in pages), "incomplete ownership census")
    for i, page in enumerate(pages):
        pulls = page["data"]["repository"]["pullRequests"]
        if not i:
            count = pulls["totalCount"]
        require(type(count) is int and pulls["totalCount"] == count
                and pulls["pageInfo"]["hasNextPage"] is (i + 1 < len(pages)), "unstable ownership census")
        for pr in pulls["nodes"]:
            number, head, files = pr["number"], pr["headRefOid"], pr["files"]
            require(type(number) is int and number > 0 and number not in heads and re.fullmatch("[0-9a-f]{40}", head)
                    and type(pr["changedFiles"]) is int and pr["changedFiles"] == files["totalCount"],
                    "invalid pull request snapshot")
            heads[number] = head
            if (number, head) == candidate:
                continue
            require(pr["headRefName"] != f"agent/issue-{issue}"
                    and not re.search(rf"(?<![A-Za-z0-9_])#{issue}(?![0-9])", pr["title"] + "\n" + pr["body"]),
                    "open pull request references this issue")
            if len(files["nodes"]) != pr["changedFiles"] or any(f["changeType"] in ("RENAMED", "COPIED") for f in files["nodes"]):
                endpoint = f"repos/{repo}/pulls/{number}"
                entries = [f for part in api("--paginate", "--slurp", endpoint + "/files?per_page=100") for f in part]
                current = api(endpoint)
                require(current["state"] == "open" and current["head"]["sha"] == head
                        and current["changed_files"] == len(entries) == pr["changedFiles"], "pull request changed")
                names = [f["filename"] for f in entries]
                names.extend(f["previous_filename"] for f in entries if f["status"] in ("renamed", "copied"))
            else:
                names = [f["path"] for f in files["nodes"]]
            require(all(isinstance(p, str) and p for p in names) and paths.isdisjoint(names), "open pull request overlaps assignment")
    require(len(heads) == count and (candidate is None or heads.get(candidate[0]) == candidate[1]),
            "incomplete ownership census")


class Supplement:
    def __init__(self, root, home, repo, issue, main, key, merged_at=None):
        self.merged_at = merged_at
        self.root, self.home, self.main = root, home, main
        self.identity = dict(version=1, repo=repo, issue=issue, episode=2)
        self.prefix = f".zenoforge/evidence/guarded-review/{issue}"
        self.key = key
        self.grant = read_object(home, key)
        base = self.grant["base"]
        require(re.fullmatch("[0-9a-f]{40}", base), "invalid handoff base")
        grant_path = f"{self.prefix}/2/supplement.sha256"
        self.start = self.anchor(grant_path)
        require(self.blob(grant_path) == (key + "\n").encode()
                and self.git("rev-parse", self.start + "^").decode().strip() == base
                and self.git("diff", "--no-renames", "--name-only", "-z", base, self.start) == grant_path.encode() + b"\0",
                "expected an independent advance authorization")
        expires = datetime.strptime(self.grant["expires_at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
        require((self.merged_at or datetime.now(timezone.utc)) < expires, "supplement expired")
        handoff = self.handoff = read_object(home, self.grant["handoff_sha256"])
        self.approver, self.author = self.grant["approver_sha256"], handoff["author_sha256"]
        roles = [self.approver, self.author, handoff["released_by_sha256"]]
        require(all(map(digest, roles)) and self.approver not in roles[1:], "independent handoff required")
        for obj in (handoff, self.grant):
            require(all(type(obj[k]) is type(v) and obj[k] == v for k, v in dict(self.identity, base=base).items()),
                    "wrong handoff or approval")
        self.old = read_object(home, handoff["previous_state_sha256"])
        self.check_previous()
        path = self.prefix + "/scope.sha256"
        original_scope = self.anchor(path)
        self.after(original_scope, base)
        old_key = handoff["previous_scope_sha256"]
        require(self.blob(path) == (old_key + "\n").encode(), "previous assignment changed")
        scope = dict(version=1, repo=repo, issue=issue, author_sha256=handoff["released_by_sha256"], approver_sha256=self.approver)
        for field in ("guarded_at", "brief_md", "merge_conditions_md", "expected_packages", "required_test_paths", "advisor_episode_seq"):
            scope[field] = self.old[field]
        require(read_object(home, old_key) == scope, "unverified previous owner or assignment")
        previous_work, previous_advice = self.chain(1, self.old, original_scope)
        self.previous_roles = {previous_work["worker_sha256"], previous_advice["advisor_sha256"]}
        tests = handoff["required_tests"]
        require(isinstance(tests, dict) and tests and all(isinstance(reason, str) and reason.strip() for reason in tests.values()),
                "missing per-test handoff")
        self.paths = set(self.old["expected_packages"])
        self.tests = set(self.old["required_test_paths"])
        require(self.paths.isdisjoint(tests) and self.tests <= self.paths, "only missing tests may be added")
        for test in tests:
            require(re.fullmatch(r"[\w./-]+\.test\.(?:[cm]?[jt]sx?|py|sh)", test)
                    and not re.search(r"(^|/)\.{1,2}(/|$)|^/|//|^\.zenoforge/", test)
                    and self.git("ls-tree", base, "--", test).startswith((b"100644 blob ", b"100755 blob "))
                    and self.git("ls-tree", main, "--", test) == self.git("ls-tree", base, "--", test),
                    "expected an existing test file")
        self.paths.update(tests)
        self.tests.update(tests)

    def git(self, *args):
        return subprocess.check_output(["git", "--no-replace-objects", "-C", self.root, *args], timeout=15)

    def blob(self, path):
        require(self.git("ls-tree", self.main, "--", path).startswith(b"100644 blob "), "missing main approval")
        return self.git("show", self.main + ":" + path)

    def anchor(self, path):
        revisions = self.git("log", "-2", "--format=%H", self.main, "--", path).decode().splitlines()
        require(len(revisions) == 1, "missing or rewritten approval")
        return revisions[0]

    def after(self, start, end):
        self.git("merge-base", "--is-ancestor", start, end)

    def check_previous(self):
        old = self.old
        allowed = set("""acceptor advisor_decision advisor_degraded advisor_episode_seq advisor_last_verdict advisor_model_used
          advisor_plan advisor_reason advisor_ruled_at attempts brief_md category entry_surface estimated_changed_lines
          expected_packages expected_paths external_deliverable guard_reason guarded guarded_at level manual_triage
          merge_conditions_md model_state notes_md precut related required_test_paths risk_class state state_changed_at
          state_changed_from suspected_shared_cause ops_acceptance_after_release""".split())
        require(set(old) <= allowed and old["state"] == old["model_state"] == "ready-for-agent"
                and old["state_changed_from"] == "needs-advisor" and old["guarded"] is True
                and old["risk_class"] == "P2" and old["level"] == "L4" and old["advisor_degraded"] is False
                and old["advisor_last_verdict"]["material"]["effective_verdict"] == "guarded"
                and ("ops_acceptance_after_release" not in old or old["ops_acceptance_after_release"]["status"] == "pending")
                and type(old["attempts"]) is int and old["attempts"] == 0
                and type(old["advisor_episode_seq"]) is int and old["advisor_episode_seq"] == 1,
                "expected an unused first guarded assignment")

    def original(self, episode, kind, role):
        path = f".zenoforge/evidence/{kind}/{self.identity['issue']}/{episode}.json"
        rev = self.anchor(path)
        receipt = json.loads(self.blob(path), object_pairs_hook=unique)
        request = read_object(self.home, receipt["request_sha256"])
        require(all(type(request[k]) is type(v) and request[k] == v for k, v in dict(self.identity, episode=episode).items()),
                "wrong episode")
        verified, result = verify_submission(kind, role, request, rev, self.root, self.home, merged_at=self.merged_at)
        require(verified == receipt and verified["approver_sha256"] == self.approver, "wrong approval authority")
        return rev, request, receipt, result

    def work(self, episode, state):
        rev, request, receipt, result = self.original(episode, "triage", "worker")
        metadata = dict(approval=rev, **{k: receipt[k] for k in ("base", "model", "request_sha256", "result_sha256")})
        if episode == 2:
            metadata["supplement_sha256"] = self.key
            require(request["state_sha256"] == hashlib.sha256(json.dumps(self.old, sort_keys=True).encode()).hexdigest()
                    and request["pull_requests"] == [], "wrong original state or existing candidate")
            self.after(self.start, receipt["base"])
            self.measurement(request["scope"], receipt, result)
        else:
            self.external = result["external_deliverable"]
        result = applied_measurement(result, request, state["precut"])
        require(state["manual_triage"] == metadata and request["role"] == "work"
                and result.get("ops_acceptance_after_release") == state.get("ops_acceptance_after_release")
                and all(result[k] == state[k] for k in ("risk_class", "level", "expected_packages", "expected_paths", "external_deliverable"))
                and all(sorted(result[k]) == sorted(request["scope"]["paths"]) for k in ("expected_paths", "expected_packages"))
                and sorted(request["scope"]["required_test_paths"]) == sorted(state["required_test_paths"]), "triage binding changed")
        return rev, receipt, result

    def chain(self, episode, state, assignment):
        rev, work, result = self.work(episode, state)
        advice, request, receipt, outcome = self.original(episode, "advisor", "advisor")
        self.after(rev, receipt["base"])
        self.after(advice, assignment)
        require(scrub(outcome["decision_md"]) == state["advisor_decision"], "advisor decision changed")
        require(scrub(outcome["merge_conditions_md"]) == state["merge_conditions_md"], "advisor obligations changed")
        require(request["triage"]["brief_md"] == result["brief_md"], "advisor brief changed")
        require(assignment != advice and request["model"] == state["advisor_model_used"]
                and outcome["plan"] == state["advisor_plan"]
                and outcome["verdict"] == "advised" and outcome["expected_packages_addendum"] == []
                and all(request["triage"][k] == result[k] for k in ("expected_packages", "risk_class", "level"))
                and all(outcome[k] == state[k] for k in ("level", "risk_class", "required_test_paths")),
                "advisor binding changed")
        if episode == 2:
            require(request["manual_triage"] == state["manual_triage"]
                    and request["triage"]["merge_conditions_md"] == self.old["merge_conditions_md"]
                    and set(request["triage"]["required_test_paths"]) == self.tests, "wrong advisor input")
            self.advice(work, receipt, outcome)
        return work, receipt

    def scope(self, scope):
        require(scope["supplement_sha256"] == self.key and set(scope["paths"]) == self.paths
                and set(scope["required_test_paths"]) == self.tests, "only the authorized test delta is allowed")

    def measurement(self, scope, receipt, result):
        self.scope(scope)
        require(receipt["approver_sha256"] == self.approver and receipt["worker_sha256"] not in self.previous_roles
                and result["external_deliverable"] == self.external,
                "new independent triage required")

    def advice(self, work, receipt, result):
        require(receipt["approver_sha256"] == self.approver and receipt["advisor_sha256"] not in self.previous_roles
                and receipt["advisor_sha256"] != work["worker_sha256"] and set(result["required_test_paths"]) == self.tests,
                "new independent advice required")
