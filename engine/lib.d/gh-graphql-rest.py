import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import urlencode


spec = importlib.util.spec_from_file_location("gh_rest_fallback", Path(__file__).with_name("gh-rest-fallback.py"))
rest = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rest)


def selection(query, start):
    depth = 1
    quoted = False
    escaped = False
    for index in range(start, len(query)):
        char = query[index]
        if escaped:
            escaped = False
        elif quoted and char == "\\":
            escaped = True
        elif char == '"':
            quoted = not quoted
        elif not quoted and char == "{":
            depth += 1
        elif not quoted and char == "}":
            depth -= 1
            if depth == 0:
                return query[start:index]
    raise rest.ReadFailure("invalid GraphQL selection")


def graphql_options(args):
    if args[:2] != ["api", "graphql"]:
        raise rest.ReadFailure("not a GraphQL request")
    variables = {}
    result = {}
    i = 2
    while i < len(args):
        arg = args[i]
        if arg in ("-f", "-F", "--field", "--raw-field", "-q", "--jq"):
            i += 1
            if i >= len(args):
                raise rest.ReadFailure("missing GraphQL argument")
            if arg in ("-q", "--jq"):
                result["jq"] = args[i]
            else:
                key, sep, value = args[i].partition("=")
                if not sep:
                    raise rest.ReadFailure("invalid GraphQL argument")
                variables[key] = value
        elif arg not in ("--paginate", "--slurp"):
            raise rest.ReadFailure("unsupported GraphQL argument")
        i += 1
    query = variables.get("query", "")
    if not re.match(r"\s*(?:query\b|\{)", query) or re.search(r"\bmutation\b", query):
        raise rest.ReadFailure("GraphQL request is not a query")
    repo = os.environ.get("GH_REPO") or os.environ.get("ZF_REPO") or os.environ.get("REPO") or ""
    owner, name = variables.get("owner", ""), variables.get("name", "")
    if owner == "{owner}" or name == "{repo}":
        if not repo:
            result_git = subprocess.run(["git", "config", "--get", "remote.origin.url"], capture_output=True, text=True, check=False)
            repo = re.sub(r"^(?:git@[^:]+:|[a-z]+://(?:[^/@]+@)?[^/]+/)", "", result_git.stdout.strip()).removesuffix(".git")
        if "/" in repo:
            owner, name = repo.split("/", 1)
    if not owner or not name:
        match = re.search(r'repository\s*\(\s*owner\s*:\s*"([^"]+)"\s*,\s*name\s*:\s*"([^"]+)"', query)
        if match:
            owner, name = match.groups()
    if not owner or not name:
        match = re.search(r'\brepo:([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)', variables.get("q", ""))
        if match:
            owner, name = match.groups()
        elif "/" in repo:
            owner, name = repo.split("/", 1)
    repo = f"{owner}/{name}"
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
        raise rest.ReadFailure("repository is unavailable")
    return query, repo, result, variables


def item(repo, number, kind, fields):
    prefix = f"repos/{repo}/issues/{number}"
    row = rest.read(prefix if kind != "pullRequest" else f"repos/{repo}/pulls/{number}")
    if not isinstance(row, dict) or row.get("number") != number:
        raise rest.ReadFailure("REST item does not match the requested number")
    is_pr = kind == "pullRequest" or bool(row.get("pull_request"))
    if kind == "issue" and is_pr:
        raise rest.ReadFailure("requested issue is a pull request")
    if is_pr and kind != "pullRequest":
        row = rest.read(f"repos/{repo}/pulls/{number}")
    state = row.get("state")
    if state not in {"open", "closed"}:
        raise rest.ReadFailure("REST item state is invalid")
    if "labels" in fields and not isinstance(row.get("labels"), list):
        raise rest.ReadFailure("REST item labels are unavailable")
    if "title" in fields and not isinstance(row.get("title"), str):
        raise rest.ReadFailure("REST item title is unavailable")
    label_limit = re.search(r"\blabels\s*\(\s*first\s*:\s*([0-9]+)", fields)
    label_limit = int(label_limit.group(1)) if label_limit else 100
    labels = row.get("labels") or []
    result = {"number": number, "title": row.get("title"), "body": row.get("body") or "",
              "__typename": "PullRequest" if is_pr else "Issue",
              "state": "MERGED" if is_pr and row.get("merged_at") else state.upper(),
              "stateReason": (row.get("state_reason") or "").upper() or None,
              "createdAt": row.get("created_at"), "updatedAt": row.get("updated_at"), "closedAt": row.get("closed_at"),
              "labels": {"nodes": [{"name": label["name"]} for label in labels[:label_limit]],
                         "pageInfo": {"hasNextPage": len(labels) > label_limit}}}
    if "closedByPullRequestsReferences" in fields:
        raise rest.ReadFailure("closing pull request references need a complete equivalent")
    if "blockedBy" in fields or "blocking" in fields:
        for field, endpoint, cap in (("blockedBy", "blocked_by", 50), ("blocking", "blocking", 100)):
            if field in fields:
                dependencies = rest.pages(prefix + "/dependencies/" + endpoint, {})
                bound = re.search(r"\b" + field + r"\s*\(\s*first\s*:\s*([0-9]+)", fields)
                cap = int(bound.group(1)) if bound else cap
                result[field] = {"nodes": [{"number": r["number"], "state": r["state"].upper()} for r in dependencies[:cap]]}
    if "subIssues" in fields:
        children = rest.pages(prefix + "/sub_issues", {})
        result["subIssues"] = {"totalCount": len(children), "nodes": [{"number": r["number"], "state": r["state"].upper()} for r in children[:100]]}
        result["subIssuesSummary"] = {"total": len(children), "completed": sum(r.get("state") == "closed" for r in children)}
    if re.search(r"\bcomments\s*\(", fields):
        bound = re.search(r"\bcomments\s*\(\s*last\s*:\s*([1-9][0-9]*)\s*\)", fields)
        if not bound:
            raise rest.ReadFailure("requested comments need a complete equivalent")
        comments = rest.pages(prefix + "/comments", {})
        limit = int(bound.group(1))
        result["comments"] = {"nodes": [{"body": comment.get("body") or "", "createdAt": comment.get("created_at"),
                                         "author": {"login": (comment.get("user") or {}).get("login")}}
                                        for comment in comments[-limit:]],
                              "pageInfo": {"hasPreviousPage": len(comments) > limit}}
    if "timelineItems" in fields:
        if not re.search(r"itemTypes\s*:\s*\[\s*REOPENED_EVENT\s*\]", fields):
            raise rest.ReadFailure("requested timeline needs a complete equivalent")
        events = rest.pages(prefix + "/timeline", {})
        reopened = [event for event in events if event.get("event") == "reopened"]
        result["timelineItems"] = {"nodes": [{"createdAt": reopened[-1].get("created_at")}] if reopened else []}
    if is_pr:
        result.update({"headRefOid": (row.get("head") or {}).get("sha"), "headRefName": (row.get("head") or {}).get("ref"),
                       "isDraft": row.get("draft", False), "changedFiles": row.get("changed_files")})
        selected = [field for field in ("baseRefOid", "mergeable", "mergeStateStatus") if field in fields]
        if selected:
            result.update(rest.pr_shape(row, selected, repo))
        if "files" in fields:
            if re.search(r'\bfiles\s*\([^)]*\bafter\s*:', fields):
                raise rest.ReadFailure("cannot translate an existing GraphQL files cursor")
            files = rest.pages(f"repos/{repo}/pulls/{number}/files", {})
            result["files"] = {"nodes": [{"path": f["filename"]} for f in files],
                               "pageInfo": {"hasNextPage": False, "endCursor": None}}
        if "statusCheckRollup" in fields:
            checks = rest.pr_shape(row, ["statusCheckRollup"], repo)["statusCheckRollup"]
            result["commits"] = {"nodes": [{"commit": {"oid": (row.get("head") or {}).get("sha"),
                "statusCheckRollup": {"contexts": {"nodes": checks[:100],
                    "pageInfo": {"hasNextPage": len(checks) > 100, "endCursor": None}}}}}]}
        if "closingIssuesReferences" in fields:
            raise rest.ReadFailure("requested PR connections need a complete equivalent")
    return result


def tree_connection(repo, query):
    if re.search(r'\bpullRequests\s*\(\s*states\s*:\s*OPEN\s*,\s*first\s*:\s*[0-9]+', query) and "headRepository" in query:
        if re.search(r'\bafter\s*:', query):
            raise rest.ReadFailure("cannot translate an existing GraphQL cursor")
        rows = rest.pages(f"repos/{repo}/pulls", {"state": "open", "sort": "created", "direction": "asc"})
        nodes = []
        for row in rows:
            head = row.get("head") or {}
            head_repo = head.get("repo") or {}
            owner = head_repo.get("owner") or {}
            if not all(isinstance(value, str) and value for value in (head.get("sha"), head.get("ref"), head_repo.get("name"), owner.get("login"))):
                raise rest.ReadFailure("pull request metadata is incomplete")
            nodes.append({"number": row["number"], "headRefOid": head["sha"], "headRefName": head["ref"],
                          "title": row["title"], "createdAt": row.get("created_at"), "updatedAt": row.get("updated_at"),
                          "isDraft": row.get("draft", False), "headRepository": {"name": head_repo["name"],
                                                                                   "owner": {"login": owner["login"]}}})
        return "pullRequests", nodes
    if re.search(r'\bissues\s*\(\s*first\s*:\s*\$pageSize', query) and "parent" in query:
        rows = rest.pages(f"repos/{repo}/issues", {"state": "all"}, predicate=lambda row: not row.get("pull_request"))
        nodes = []
        for row in rows:
            parent_url = row.get("parent_issue_url")
            parent = None
            if parent_url:
                match = re.search(r"/issues/([1-9][0-9]*)$", parent_url)
                if not match:
                    raise rest.ReadFailure("issue parent reference is invalid")
                parent = {"number": int(match.group(1))}
            labels = row.get("labels")
            if not isinstance(labels, list):
                raise rest.ReadFailure("issue labels are unavailable")
            nodes.append({"number": row["number"], "title": row["title"], "body": row.get("body"),
                          "state": row["state"].upper(), "parent": parent,
                          "labels": {"nodes": [{"name": label["name"]} for label in labels[:30]],
                                     "pageInfo": {"hasNextPage": len(labels) > 30}}})
        return "issues", nodes
    if re.search(r'\bpullRequests\s*\(\s*first\s*:\s*\$pageSize', query):
        rows = rest.pages(f"repos/{repo}/pulls", {"state": "all"},
                          predicate=lambda row: row.get("state") == "open" or row.get("merged_at"))
        nodes = [{"number": row["number"], "title": row["title"], "body": row.get("body"),
                  "state": "MERGED" if row.get("merged_at") else "OPEN", "mergedAt": row.get("merged_at"),
                  "mergeCommit": {"oid": row["merge_commit_sha"]} if row.get("merged_at") and row.get("merge_commit_sha") else None}
                 for row in rows]
        return "pullRequests", nodes
    raise rest.ReadFailure("GraphQL query has no supported REST equivalent")


def search_rows(term):
    rows = []
    page = 1
    total = None
    while True:
        payload = rest.read("search/issues?" + urlencode({"q": term, "per_page": 100, "page": page}))
        if (not isinstance(payload, dict) or payload.get("incomplete_results") is not False
                or not isinstance(payload.get("total_count"), int) or not isinstance(payload.get("items"), list)):
            raise rest.ReadFailure("REST search response is incomplete")
        if total is not None and total != payload["total_count"]:
            raise rest.ReadFailure("REST search changed during pagination")
        total = payload["total_count"]
        if total > 1000:
            raise rest.ReadFailure("REST search exceeded its complete result limit")
        rows.extend(payload["items"])
        if len(rows) >= total or len(payload["items"]) < 100:
            if len(rows) != total:
                raise rest.ReadFailure("REST search pagination is incomplete")
            numbers = [row.get("number") for row in rows]
            if any(type(number) is not int or number < 1 for number in numbers) or len(set(numbers)) != len(numbers):
                raise rest.ReadFailure("REST search contains invalid or duplicate items")
            return rows
        page += 1


def search_connection(repo, query, variables):
    rows = search_rows(variables["q"])
    if variables.get("after"):
        try:
            prefix = json.loads(os.environ["ZF_GH_GRAPHQL_PREFIX"])
        except (KeyError, ValueError) as error:
            raise rest.ReadFailure("cannot translate an existing GraphQL cursor") from error
        if not isinstance(prefix, list) or prefix != [row.get("number") for row in rows[:len(prefix)]]:
            raise rest.ReadFailure("REST search no longer matches the completed GraphQL pages")
        rows = rows[len(prefix):]
    nodes = []
    for row in rows:
        number = row["number"]
        if not isinstance(row.get("pull_request"), dict):
            raise rest.ReadFailure("REST search returned a non-PR result")
        merged = row["pull_request"].get("merged_at")
        node = {"number": number, "mergedAt": merged}
        if "body" in query:
            node["body"] = row.get("body") or ""
        if "mergeCommit" in query or "statusCheckRollup" in query:
            detail = rest.read(f"repos/{repo}/pulls/{number}")
            if detail.get("merged_at") != merged:
                raise rest.ReadFailure("pull request changed during REST search")
            if "mergeCommit" in query:
                node["mergeCommit"] = {"oid": detail["merge_commit_sha"]} if detail.get("merge_commit_sha") else None
            if "statusCheckRollup" in query:
                checks = rest.pr_shape(detail, ["statusCheckRollup"], repo)["statusCheckRollup"]
                nodes_checks = [{"name": check["name"], "completedAt": check.get("completedAt")}
                                for check in checks if check["__typename"] == "CheckRun"]
                node["head"] = {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {
                    "totalCount": len(checks), "nodes": nodes_checks[:100]}}}}]}
        if "labels" in query:
            node["labels"] = {"nodes": [{"name": label["name"]} for label in row.get("labels", [])[:20]]}
        nodes.append(node)
    return {"nodes": nodes, "pageInfo": {"hasNextPage": False, "endCursor": None}}


def stage_rows(rows, query):
    fields = [("createdAt", "created_at", str), ("updatedAt", "updated_at", str)]
    if re.search(r"\blabels\s*\(\s*first\s*:", query):
        fields.append(("labels", "labels", list))
    if any(field in query and not isinstance(row.get(key), kind) for row in rows for field, key, kind in fields):
        raise rest.ReadFailure("REST issue search row is incomplete")
    return rows


def stage_connections(repo, query, variables):
    pattern = r'(a[0-9]+)\s*:\s*issues\s*\(\s*states\s*:\s*OPEN\s*,\s*labels\s*:\s*\[\s*("(?:[^"\\]|\\.)*")\s*\]\s*,\s*first\s*:\s*([0-9]+)'
    matches = list(re.finditer(pattern, query))
    if not matches:
        return None
    stages = {}
    for match in matches:
        alias, encoded_label, first = match.groups()
        label = json.loads(encoded_label)
        term = f'repo:{repo} is:issue is:open label:{json.dumps(label)} sort:updated-asc'
        rows = stage_rows(search_rows(term), query)
        nodes = [{"number": row["number"], "title": row["title"], "createdAt": row.get("created_at"),
                  "updatedAt": row.get("updated_at"),
                  "labels": {"nodes": [{"name": label["name"]} for label in row.get("labels", [])]}}
                 for row in rows]
        stages[alias] = {"totalCount": len(nodes), "nodes": nodes if int(first) == 100 else nodes[:int(first)],
                         "pageInfo": {"hasNextPage": False, "endCursor": None}}
    data = {"repository": stages}
    for match in re.finditer(r'(c[0-9]+)\s*:\s*search\s*\(\s*query\s*:\s*\$(q[0-9]+)', query):
        alias, key = match.groups()
        payload = rest.read("search/issues?" + urlencode({"q": variables[key], "per_page": 1, "page": 1}))
        if not isinstance(payload, dict) or payload.get("incomplete_results") is not False or not isinstance(payload.get("total_count"), int):
            raise rest.ReadFailure("REST search count is incomplete")
        data[alias] = {"issueCount": payload["total_count"]}
    return {"data": data}


def stage_page(repo, query, variables):
    label_match = re.search(r'\bissues\s*\([^)]*?labels\s*:\s*\[\s*("(?:[^"\\]|\\.)*")', query)
    if not label_match or not variables.get("after"):
        return None
    try:
        prefix = json.loads(os.environ["ZF_GH_GRAPHQL_STAGE_PREFIX"])
    except (KeyError, ValueError) as error:
        raise rest.ReadFailure("cannot translate an existing GraphQL cursor") from error
    label = json.loads(label_match.group(1))
    rows = stage_rows(search_rows(f'repo:{repo} is:issue is:open label:{json.dumps(label)} sort:updated-asc'), query)
    if not isinstance(prefix, list) or prefix != [row.get("number") for row in rows[:len(prefix)]]:
        raise rest.ReadFailure("REST issue list no longer matches the completed GraphQL pages")
    nodes = [{"number": row["number"], "title": row["title"], "createdAt": row.get("created_at"),
              "updatedAt": row.get("updated_at"), "labels": {"nodes": [{"name": label["name"]} for label in row.get("labels", [])]}}
             for row in rows[len(prefix):]]
    return {"data": {"repository": {"issues": {"totalCount": len(rows), "nodes": nodes,
        "pageInfo": {"hasNextPage": False, "endCursor": None}}}}}


def run(args):
    query, repo, options, variables = graphql_options(args)
    pattern = r"\b([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(issueOrPullRequest|issue|pullRequest)\s*\(\s*number\s*:\s*([0-9]+)\s*\)\s*\{"
    matches = list(re.finditer(pattern, query))
    if not matches:
        stages = stage_connections(repo, query, variables)
        if stages is not None:
            print(json.dumps(stages, separators=(",", ":"), ensure_ascii=False))
            return
        page = stage_page(repo, query, variables)
        if page is not None:
            print(json.dumps(page, separators=(",", ":"), ensure_ascii=False))
            return
        if re.search(r'\bsearch\s*\(\s*query\s*:\s*\$q\s*,', query) and "q" in variables:
            payload = {"data": {"search": search_connection(repo, query, variables)}}
            print(json.dumps(payload, separators=(",", ":"), ensure_ascii=False))
            return
        name, nodes = tree_connection(repo, query)
        connection = {"totalCount": len(nodes), "nodes": nodes, "pageInfo": {"hasNextPage": False, "endCursor": None}}
        payload = {"data": {"repository": {name: connection}}}
        print(json.dumps([payload] if "--slurp" in args else payload, separators=(",", ":"), ensure_ascii=False))
        return
    values = {}
    for match in matches:
        alias, kind, number = match.groups()
        values[alias] = item(repo, int(number), kind, selection(query, match.end()))
    for match in re.finditer(r'p([0-9]+)\s*:\s*pullRequests\(headRefName:\s*"([^"]+)",\s*states:\s*MERGED,\s*first:\s*1\)', query):
        number, branch = match.groups()
        pulls = rest.pages(f"repos/{repo}/pulls", {"state": "closed", "head": repo.split("/")[0] + ":" + branch}, 1,
                           lambda row: bool(row.get("merged_at")))
        values["p" + number] = {"nodes": [{"number": row["number"]} for row in pulls]}
    output = json.dumps({"data": {"repository": values}}, separators=(",", ":"), ensure_ascii=False)
    if "jq" in options:
        result = subprocess.run(["jq", "-rc", options["jq"]], input=output, capture_output=True, text=True, check=False)
        if result.returncode:
            raise rest.ReadFailure(result.stderr.strip() or "jq failed")
        sys.stdout.write(result.stdout)
    else:
        print(output)


if __name__ == "__main__":
    try:
        run(sys.argv[1:])
    except (KeyError, TypeError, ValueError, rest.ReadFailure) as error:
        print("gh GraphQL REST fallback: " + str(error), file=sys.stderr)
        raise SystemExit(1)
