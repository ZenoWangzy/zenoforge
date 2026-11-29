import json
import os
import re
import subprocess
import sys
from urllib.parse import urlencode


class ReadFailure(Exception):
    pass


def read(endpoint):
    timeout = os.environ.get("GH_CALL_TIMEOUT_SEC", "60")
    if not timeout.isdigit() or int(timeout) < 1:
        timeout = "60"
    try:
        result = subprocess.run(["timeout", "--kill-after=5s", timeout + "s", "gh", "api", endpoint],
                                capture_output=True, text=True, check=False)
    except OSError as error:
        raise ReadFailure(str(error)) from error
    if result.returncode:
        raise ReadFailure(result.stderr.strip() or "REST request failed")
    try:
        return json.loads(result.stdout)
    except ValueError as error:
        raise ReadFailure("REST response is not JSON") from error


def pages(endpoint, query, limit=None, predicate=lambda row: True):
    rows = []
    page = 1
    while True:
        suffix = urlencode({**query, "per_page": 100, "page": page})
        result = read(endpoint + "?" + suffix)
        if isinstance(result, dict) and "items" in result:
            if result.get("incomplete_results"):
                raise ReadFailure("REST search returned incomplete results")
            result = result["items"]
        if not isinstance(result, list) or any(not isinstance(row, dict) for row in result):
            raise ReadFailure("REST list response is invalid")
        rows.extend(row for row in result if predicate(row))
        if len(result) < 100 or limit is not None and len(rows) >= limit:
            return rows[:limit] if limit is not None else rows
        page += 1


def connection_pages(endpoint, key):
    rows = []
    page = 1
    while True:
        payload = read(endpoint + "?" + urlencode({"per_page": 100, "page": page}))
        if not isinstance(payload, dict) or not isinstance(payload.get(key), list):
            raise ReadFailure("REST connection response is invalid")
        chunk = payload[key]
        if any(not isinstance(row, dict) for row in chunk):
            raise ReadFailure("REST connection row is invalid")
        rows.extend(chunk)
        if len(chunk) < 100:
            return rows
        page += 1


def args_parse(args):
    kind, action = args[:2]
    options = {"state": "open", "limit": "30", "labels": []}
    valued = {"-R": "repo", "--repo": "repo", "--json": "fields", "-q": "jq", "--jq": "jq",
              "--state": "state", "-L": "limit", "--limit": "limit", "--head": "head",
              "--base": "base", "--search": "search", "-l": "label", "--label": "label",
              "--author": "author", "--assignee": "assignee", "--milestone": "milestone"}
    i = 2
    while i < len(args):
        key, sep, value = args[i].partition("=")
        if key in valued:
            if not sep:
                i += 1
                if i >= len(args):
                    raise ReadFailure("missing option value")
                value = args[i]
            target = valued[key]
            if target == "label":
                options["labels"].append(value)
            else:
                options[target] = value
        elif args[i].startswith("-") or "number" in options:
            raise ReadFailure("unsupported gh read option")
        else:
            options["number"] = args[i]
        i += 1
    repo = options.get("repo") or os.environ.get("GH_REPO") or os.environ.get("ZF_REPO") or os.environ.get("REPO")
    if not repo:
        result = subprocess.run(["git", "config", "--get", "remote.origin.url"], capture_output=True, text=True, check=False)
        repo = re.sub(r"^(?:git@[^:]+:|[a-z]+://(?:[^/@]+@)?[^/]+/)", "", result.stdout.strip()).removesuffix(".git")
    if not repo or not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
        raise ReadFailure("repository is unavailable")
    options["repo"] = repo
    if not options.get("fields"):
        raise ReadFailure("REST fallback requires --json")
    options["fields"] = options["fields"].split(",")
    if not options["limit"].isdigit() or int(options["limit"]) < 1:
        raise ReadFailure("invalid result limit")
    options["limit"] = int(options["limit"])
    if options["state"] not in {"open", "closed", "merged", "all"}:
        raise ReadFailure("invalid state")
    if action == "view" and not re.fullmatch(r"[1-9][0-9]*", options.get("number", "")):
        raise ReadFailure("REST fallback requires a numeric issue or PR")
    return kind, action, options


def issue_shape(row, fields, repo):
    number = row.get("number")
    if not isinstance(number, int) or row.get("pull_request"):
        raise ReadFailure("REST response is not an issue")
    state = row.get("state")
    if state not in {"open", "closed"}:
        raise ReadFailure("REST issue state is invalid")
    source_fields = {"body": "body", "stateReason": "state_reason", "createdAt": "created_at",
                     "updatedAt": "updated_at", "closedAt": "closed_at", "url": "html_url", "author": "user"}
    if any(source not in row for field, source in source_fields.items() if field in fields):
        raise ReadFailure("REST issue response is incomplete")
    required_strings = {"createdAt": "created_at", "updatedAt": "updated_at", "url": "html_url"}
    if any(field in fields and not isinstance(row.get(source), str) for field, source in required_strings.items()):
        raise ReadFailure("REST issue response is incomplete")
    if "labels" in fields and not isinstance(row.get("labels"), list):
        raise ReadFailure("REST issue labels are unavailable")
    if "title" in fields and not isinstance(row.get("title"), str):
        raise ReadFailure("REST issue title is unavailable")
    result = {"number": number, "title": row.get("title"), "body": row.get("body") or "",
              "state": state.upper(), "stateReason": (row.get("state_reason") or "").upper() or None,
              "createdAt": row.get("created_at"), "updatedAt": row.get("updated_at"),
              "closedAt": row.get("closed_at"), "url": row.get("html_url"),
              "author": {"login": (row.get("user") or {}).get("login")},
              "labels": [{"name": label["name"]} for label in row.get("labels", [])]}
    prefix = f"repos/{repo}/issues/{number}"
    if "comments" in fields:
        comments = pages(prefix + "/comments", {})
        result["comments"] = [{"id": c.get("node_id"), "body": c.get("body") or "", "createdAt": c.get("created_at"),
                               "url": c.get("html_url"), "author": {"login": (c.get("user") or {}).get("login")}}
                              for c in comments]
    for field, endpoint in (("blockedBy", "dependencies/blocked_by"), ("blocking", "dependencies/blocking")):
        if field in fields:
            data = pages(prefix + "/" + endpoint, {})
            result[field] = {"nodes": [{"number": r["number"], "state": r["state"].upper()} for r in data],
                             "totalCount": len(data)}
    if "subIssuesSummary" in fields or "subIssues" in fields:
        children = pages(prefix + "/sub_issues", {})
        result["subIssues"] = {"nodes": [{"number": r["number"], "state": r["state"].upper()} for r in children],
                               "totalCount": len(children)}
        completed = sum(r.get("state") == "closed" for r in children)
        result["subIssuesSummary"] = {"total": len(children), "completed": completed,
                                      "percentCompleted": 100 * completed // len(children) if children else 0}
    return {field: result[field] for field in fields}


def pr_shape(row, fields, repo):
    number = row.get("number")
    if not isinstance(number, int) or row.get("state") not in {"open", "closed"}:
        raise ReadFailure("REST response is not a pull request")
    prefix = f"repos/{repo}/pulls/{number}"
    detail_fields = {"mergeable", "mergeStateStatus", "changedFiles", "mergeCommit", "mergedAt"}
    if detail_fields.intersection(fields) and "mergeable_state" not in row:
        row = read(prefix)
    head, base = row.get("head") or {}, row.get("base") or {}
    if any(field in fields and not isinstance(head.get(key), str) for field, key in (("headRefName", "ref"), ("headRefOid", "sha"))):
        raise ReadFailure("REST pull request head is unavailable")
    if any(field in fields and not isinstance(base.get(key), str) for field, key in (("baseRefName", "ref"), ("baseRefOid", "sha"))):
        raise ReadFailure("REST pull request base is unavailable")
    if "labels" in fields and not isinstance(row.get("labels"), list):
        raise ReadFailure("REST pull request labels are unavailable")
    if "isCrossRepository" in fields and (not isinstance((head.get("repo") or {}).get("full_name"), str)
                                          or not isinstance((base.get("repo") or {}).get("full_name"), str)):
        raise ReadFailure("REST pull request repositories are unavailable")
    mergeable = row.get("mergeable")
    merged_at = row.get("merged_at")
    result = {"number": number, "title": row.get("title"), "body": row.get("body") or "",
              "state": "MERGED" if merged_at else row["state"].upper(), "isDraft": row.get("draft", False),
              "headRefName": head.get("ref"), "headRefOid": head.get("sha"),
              "baseRefName": base.get("ref"), "baseRefOid": base.get("sha"),
              "createdAt": row.get("created_at"), "updatedAt": row.get("updated_at"),
              "closedAt": row.get("closed_at"), "mergedAt": merged_at, "url": row.get("html_url"),
              "labels": [{"name": label["name"]} for label in row.get("labels", [])],
              "mergeable": "MERGEABLE" if mergeable is True else "CONFLICTING" if mergeable is False else "UNKNOWN",
              "mergeStateStatus": (row.get("mergeable_state") or "unknown").upper(),
              "mergeCommit": {"oid": row["merge_commit_sha"]} if merged_at and row.get("merge_commit_sha") else None,
              "changedFiles": row.get("changed_files"),
              "isCrossRepository": (head.get("repo") or {}).get("full_name") != (base.get("repo") or {}).get("full_name")}
    if "files" in fields:
        result["files"] = [{"path": f["filename"], "additions": f.get("additions"), "deletions": f.get("deletions")}
                           for f in pages(prefix + "/files", {})]
    if "commits" in fields:
        result["commits"] = []
        for commit in pages(prefix + "/commits", {}):
            data = commit.get("commit") or {}
            message = data.get("message") or ""
            result["commits"].append({"oid": commit.get("sha"), "messageBody": message.partition("\n")[2].lstrip("\n"),
                                      "authors": [{"email": (data.get("author") or {}).get("email"),
                                                   "login": (commit.get("author") or {}).get("login")} ]})
    if "statusCheckRollup" in fields:
        sha = head.get("sha")
        if not isinstance(sha, str) or not sha:
            raise ReadFailure("pull request head SHA is unavailable")
        commit = f"repos/{repo}/commits/{sha}"
        checks = connection_pages(commit + "/check-runs", "check_runs")
        statuses = connection_pages(commit + "/status", "statuses")
        workflows = {}
        for check in checks:
            if (check.get("app") or {}).get("slug") != "github-actions":
                continue
            suite = (check.get("check_suite") or {}).get("id")
            if not isinstance(suite, int) or suite < 1:
                raise ReadFailure("check suite is unavailable")
            if suite not in workflows:
                query = urlencode({"check_suite_id": suite, "per_page": 100})
                response = read(f"repos/{repo}/actions/runs?{query}")
                runs = response.get("workflow_runs") if isinstance(response, dict) else None
                if not isinstance(runs, list) or not runs or response.get("total_count") != len(runs):
                    raise ReadFailure("workflow run lookup is incomplete")
                names = {run.get("name") for run in runs if run.get("check_suite_id") == suite}
                if len(names) != 1 or not isinstance(next(iter(names)), str) or not next(iter(names)):
                    raise ReadFailure("check workflow name is unavailable")
                workflows[suite] = next(iter(names))
        result["statusCheckRollup"] = [
            {"__typename": "CheckRun", "name": c.get("name"), "status": (c.get("status") or "").upper(),
             "conclusion": (c.get("conclusion") or "").upper(), "startedAt": c.get("started_at"),
             "completedAt": c.get("completed_at"), "detailsUrl": c.get("details_url"),
             "workflowName": workflows.get((c.get("check_suite") or {}).get("id"), "")}
            for c in checks
        ] + [
            {"__typename": "StatusContext", "context": s.get("context"), "state": (s.get("state") or "").upper(),
             "createdAt": s.get("created_at"), "targetUrl": s.get("target_url")}
            for s in statuses
        ]
    return {field: result[field] for field in fields}


def run(args):
    kind, action, opt = args_parse(args)
    repo, fields = opt["repo"], opt["fields"]
    allowed_issue = {"number", "title", "body", "state", "stateReason", "createdAt", "updatedAt", "closedAt", "url",
                     "author", "labels", "comments", "blockedBy", "blocking", "subIssues", "subIssuesSummary"}
    allowed_pr = {"number", "title", "body", "state", "isDraft", "headRefName", "headRefOid", "baseRefName",
                  "baseRefOid", "createdAt", "updatedAt", "closedAt", "mergedAt", "url", "labels", "mergeable",
                  "mergeStateStatus", "mergeCommit", "changedFiles", "isCrossRepository", "files", "commits",
                  "statusCheckRollup"}
    if set(fields) - (allowed_issue if kind == "issue" else allowed_pr):
        raise ReadFailure("requested fields have no supported REST equivalent")
    shape = issue_shape if kind == "issue" else pr_shape
    if action == "view":
        endpoint = "issues" if kind == "issue" else "pulls"
        output = shape(read(f"repos/{repo}/{endpoint}/{opt['number']}"), fields, repo)
    else:
        query = {"state": "closed" if opt["state"] == "merged" else opt["state"]}
        if opt.get("search") or opt.get("author") or opt.get("assignee") or opt.get("milestone") or kind == "pr" and opt["labels"]:
            terms = [f"repo:{repo}", "is:issue" if kind == "issue" else "is:pr"]
            if opt["state"] != "all":
                terms.append("is:" + opt["state"])
            terms.extend(f"label:{json.dumps(label)}" for label in opt["labels"])
            for field in ("author", "assignee", "milestone"):
                if opt.get(field):
                    terms.append(field + ":" + opt[field])
            for field in ("head", "base"):
                if opt.get(field):
                    terms.append(field + ":" + opt[field])
            if opt.get("search"):
                terms.append(opt["search"])
            endpoint, query = "search/issues", {"q": " ".join(terms), "sort": "created", "order": "desc"}
        else:
            endpoint = f"repos/{repo}/" + ("issues" if kind == "issue" else "pulls")
            if opt["labels"]:
                query["labels"] = ",".join(opt["labels"])
            if opt.get("head"):
                query["head"] = opt["head"] if ":" in opt["head"] else repo.split("/")[0] + ":" + opt["head"]
            if opt.get("base"):
                query["base"] = opt["base"]
        def matches(row):
            if kind == "issue" and row.get("pull_request"):
                return False
            if kind == "pr" and opt["state"] == "merged":
                return bool(row.get("merged_at") or (row.get("pull_request") or {}).get("merged_at"))
            return True
        rows = pages(endpoint, query, opt["limit"], matches)
        if kind == "pr" and endpoint == "search/issues":
            rows = [read(f"repos/{repo}/pulls/{row['number']}") for row in rows]
        output = [shape(row, fields, repo) for row in rows]
    encoded = json.dumps(output, separators=(",", ":"), ensure_ascii=False)
    if opt.get("jq"):
        result = subprocess.run(["jq", "-rc", opt["jq"]], input=encoded, capture_output=True, text=True, check=False)
        if result.returncode:
            raise ReadFailure(result.stderr.strip() or "jq failed")
        sys.stdout.write(result.stdout)
    else:
        print(encoded)


if __name__ == "__main__":
    try:
        run(sys.argv[1:])
    except (KeyError, TypeError, ValueError, ReadFailure) as error:
        print("gh REST fallback: " + str(error), file=sys.stderr)
        raise SystemExit(1)
