import json
import re
from concurrent.futures import ThreadPoolExecutor
from datetime import timedelta

import gh_caller

ISSUE_HISTORY_VERSION = 3
ISSUE_HISTORY_QUERY = ("query($owner: String!, $name: String!, $after: String) { "
                       "repository(owner: $owner, name: $name) { "
                       "issues(states: [OPEN, CLOSED], first: 100, after: $after, "
                       "orderBy: {field: CREATED_AT, direction: ASC}) { totalCount nodes { number title url state "
                       "createdAt closedAt closedByPullRequestsReferences(first: 100, includeClosedPrs: true) { "
                       "nodes { number url repository { name owner { login } } } "
                       "pageInfo { hasNextPage endCursor } } } pageInfo { hasNextPage endCursor } } } }")
ISSUE_CLOSED_PULLS_QUERY = ("query($owner: String!, $name: String!, $number: Int!, $after: String) { "
                            "repository(owner: $owner, name: $name) { issue(number: $number) { number "
                            "closedByPullRequestsReferences(first: 100, after: $after, includeClosedPrs: true) { "
                            "nodes { number url repository { name owner { login } } } "
                            "pageInfo { hasNextPage endCursor } } } } }")


def _repo_matches(row, repo, api_scoped=False):
    value = row.get("repo")
    return value.lower() == repo.lower() if isinstance(value, str) else api_scoped


def repository_matches(repository, repo):
    owner = repository.get("owner") if isinstance(repository, dict) else None
    owner = owner.get("login") if isinstance(owner, dict) else None
    name = repository.get("name") if isinstance(repository, dict) else None
    return isinstance(owner, str) and isinstance(name, str) and f"{owner}/{name}".lower() == repo.lower()


def issue_number(value):
    if type(value) is int and value > 0:
        return value
    if isinstance(value, str) and re.fullmatch(r"[1-9][0-9]*", value):
        return int(value)
    return None


def pull_issue_references(pull, repo):
    references = pull.get("closingIssuesReferences")
    if isinstance(references, dict):
        references = references.get("nodes")
    if not isinstance(references, list):
        return set()
    result = set()
    for reference in references:
        if not isinstance(reference, dict) or not repository_matches(reference.get("repository"), repo):
            continue
        number = issue_number(reference.get("number"))
        if number is not None:
            result.add(number)
    return result


def closed_pull_references(issues, repo):
    result = {}
    for issue in issues if isinstance(issues, list) else []:
        if not isinstance(issue, dict) or not _repo_matches(issue, repo, api_scoped=True):
            continue
        number_of_issue = issue_number(issue.get("number"))
        if number_of_issue is None:
            continue
        references = issue.get("closedByPullRequestsReferences")
        if isinstance(references, dict):
            references = references.get("nodes")
        if not isinstance(references, list):
            continue
        for reference in references:
            if not isinstance(reference, dict):
                continue
            number = issue_number(reference.get("number"))
            if not repository_matches(reference.get("repository"), repo):
                continue
            if number is not None:
                result.setdefault(number_of_issue, {})[number] = {
                    "number": number, "url": reference.get("url")
                }
    return result


def _gh_rows(command):
    result = gh_caller.run_gh(command, capture_output=True, text=True, timeout=60)
    if result.returncode != 0:
        raise RuntimeError("GitHub list command failed")
    value = json.loads(result.stdout or "[]")
    if not isinstance(value, list):
        raise ValueError("GitHub list response must be an array")
    return value


def _merge_issues(previous, updates):
    old_issues = previous.get("issues") if isinstance(previous, dict) else []
    by_number = {}
    for row in (old_issues if isinstance(old_issues, list) else []) + updates:
        if not isinstance(row, dict):
            continue
        number = issue_number(row.get("number"))
        if number is not None:
            merged = dict(by_number.get(number) or {})
            merged.update(row)
            by_number[number] = merged
    return list(by_number.values())


def _issue_history_page(repo, after):
    owner, name = repo.split("/", 1)
    command = ["gh", "api", "graphql", "-F", f"owner={owner}", "-F", f"name={name}"]
    if after:
        command.extend(["-F", f"after={after}"])
    command.extend(["-f", f"query={ISSUE_HISTORY_QUERY}"])
    result = gh_caller.run_gh(command, capture_output=True, text=True, timeout=60)
    if result.returncode != 0:
        raise RuntimeError("GitHub issue history query failed")
    payload = json.loads(result.stdout or "{}")
    if not isinstance(payload, dict):
        raise ValueError("GitHub issue history response is invalid")
    data = payload.get("data")
    repository = data.get("repository") if isinstance(data, dict) else None
    page = repository.get("issues") if isinstance(repository, dict) else None
    page_info = page.get("pageInfo") if isinstance(page, dict) else None
    nodes = page.get("nodes") if isinstance(page, dict) else None
    total = page.get("totalCount") if isinstance(page, dict) else None
    if (payload.get("errors") or not isinstance(page, dict) or type(total) is not int or total < 0
            or not isinstance(nodes, list) or not isinstance(page_info, dict)
            or not isinstance(page_info.get("hasNextPage"), bool)):
        raise ValueError("GitHub issue history response is incomplete")
    if any(not isinstance(row, dict) or type(row.get("number")) is not int or row["number"] < 1 for row in nodes):
        raise ValueError("GitHub issue history contains an invalid issue")
    return total, nodes, page_info


def _closed_pull_reference_page(repo, number, after):
    owner, name = repo.split("/", 1)
    command = ["gh", "api", "graphql", "-F", f"owner={owner}", "-F", f"name={name}", "-F", f"number={number}"]
    if after:
        command.extend(["-F", f"after={after}"])
    command.extend(["-f", f"query={ISSUE_CLOSED_PULLS_QUERY}"])
    result = gh_caller.run_gh(command, capture_output=True, text=True, timeout=60)
    if result.returncode != 0:
        raise RuntimeError("GitHub closing pull references query failed")
    payload = json.loads(result.stdout or "{}")
    if not isinstance(payload, dict):
        raise ValueError("GitHub closing pull references response is invalid")
    data = payload.get("data")
    repository = data.get("repository") if isinstance(data, dict) else None
    issue = repository.get("issue") if isinstance(repository, dict) else None
    references = issue.get("closedByPullRequestsReferences") if isinstance(issue, dict) else None
    page_info = references.get("pageInfo") if isinstance(references, dict) else None
    nodes = references.get("nodes") if isinstance(references, dict) else None
    if (payload.get("errors") or not isinstance(issue, dict) or issue.get("number") != number
            or not isinstance(nodes, list) or not isinstance(page_info, dict)
            or not isinstance(page_info.get("hasNextPage"), bool)):
        raise ValueError("GitHub closing pull references response is incomplete")
    return nodes, page_info


def _complete_closed_pull_references(repo, issue):
    references = issue.get("closedByPullRequestsReferences")
    page_info = references.get("pageInfo") if isinstance(references, dict) else None
    nodes = references.get("nodes") if isinstance(references, dict) else None
    if not isinstance(nodes, list) or not isinstance(page_info, dict) or not isinstance(page_info.get("hasNextPage"), bool):
        raise ValueError("GitHub closing pull references page is incomplete")
    all_nodes = list(nodes)
    after = page_info.get("endCursor")
    cursors = set()
    while page_info["hasNextPage"]:
        if not isinstance(after, str) or not after or after in cursors:
            raise ValueError("GitHub closing pull references cursor is invalid")
        cursors.add(after)
        next_nodes, page_info = _closed_pull_reference_page(repo, issue["number"], after)
        all_nodes.extend(next_nodes)
        after = page_info.get("endCursor")
    issue["closedByPullRequestsReferences"] = {"nodes": all_nodes, "pageInfo": page_info}
    return issue


def _all_issue_history(repo):
    rows, after, total = [], None, None
    cursors = set()
    issue_numbers = set()
    while True:
        page_total, nodes, page_info = _issue_history_page(repo, after)
        if total is None:
            total = page_total
        elif total != page_total:
            raise ValueError("GitHub issue history changed during pagination")
        for row in nodes:
            if row["number"] in issue_numbers:
                raise ValueError("GitHub issue history contains a duplicate issue")
            issue_numbers.add(row["number"])
            rows.append(_complete_closed_pull_references(repo, row))
        if not page_info["hasNextPage"]:
            break
        after = page_info.get("endCursor")
        if not isinstance(after, str) or not after or after in cursors:
            raise ValueError("GitHub issue history pagination cursor is invalid")
        cursors.add(after)
    if len(rows) != total:
        raise ValueError("GitHub issue history pagination is incomplete")
    return rows


def fetch_sources(repo, now, previous=None):
    cutoff = (now - timedelta(days=14)).strftime("%Y-%m-%d")
    common = ["--repo", repo, "--limit", "1000"]
    issue_fields = "number,title,url,state,createdAt,closedAt"
    history_ready = (isinstance(previous, dict) and previous.get("issue_history_complete") is True
                     and previous.get("issue_history_version") == ISSUE_HISTORY_VERSION)
    history = [] if history_ready else _all_issue_history(repo)
    commands = [
        ["gh", "issue", "list", *common, "--state", "all", "--search", f"updated:>={cutoff}", "--json", issue_fields],
        ["gh", "pr", "list", *common, "--state", "all", "--search", f"updated:>={cutoff}", "--json",
         "number,url,createdAt,closedAt,mergedAt,closingIssuesReferences"],
    ]
    with ThreadPoolExecutor(max_workers=len(commands)) as pool:
        updated_issues, pulls = list(pool.map(_gh_rows, commands))
    issues = _merge_issues(previous if history_ready else None, history + updated_issues)
    limited = any(len(rows) >= 1000 for rows in (updated_issues, pulls))
    return {"repo": repo, "fetched_epoch": now.timestamp(), "fetched_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "issues": issues, "pulls": pulls, "limited": limited,
            "issue_history_initialized": True, "issue_history_complete": True,
            "issue_history_version": ISSUE_HISTORY_VERSION}


def _pull_batch(repo, numbers):
    owner, name = repo.split("/", 1)
    fields = " ".join(
        f"p{number}: pullRequest(number: {number}) {{ number url createdAt mergedAt }}"
        for number in numbers
    )
    query = ("query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { "
             + fields + " } }")
    result = gh_caller.run_gh(
        ["gh", "api", "graphql", "-F", f"owner={owner}", "-F", f"name={name}", "-f", f"query={query}"],
        capture_output=True, text=True, timeout=60)
    if result.returncode != 0:
        raise RuntimeError("GitHub pull request lookup failed")
    payload = json.loads(result.stdout or "{}")
    repository = ((payload.get("data") or {}).get("repository"))
    if payload.get("errors") or not isinstance(repository, dict):
        raise ValueError("GitHub pull request response is incomplete")
    rows = []
    for number in numbers:
        row = repository.get(f"p{number}")
        if not isinstance(row, dict) or row.get("number") != number:
            raise ValueError("GitHub pull request metadata is unavailable")
        rows.append({**row, "repo": repo})
    return rows


def fetch_pull_details(repo, numbers):
    ordered = sorted({issue_number(number) for number in numbers} - {None})
    if not ordered:
        return []
    groups = [ordered[offset:offset + 50] for offset in range(0, len(ordered), 50)]
    with ThreadPoolExecutor(max_workers=2) as pool:
        return [row for group in pool.map(lambda values: _pull_batch(repo, values), groups) for row in group]
