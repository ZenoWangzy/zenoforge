import json
import re
from concurrent.futures import ThreadPoolExecutor
from datetime import timedelta

import gh_caller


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


def _merge_issues(previous, open_issues, closed_issues):
    old_issues = previous.get("issues") if isinstance(previous, dict) else []
    by_number = {}
    for row in (old_issues if isinstance(old_issues, list) else []) + open_issues + closed_issues:
        if not isinstance(row, dict):
            continue
        number = issue_number(row.get("number"))
        if number is not None:
            by_number[number] = row
    return list(by_number.values())


def fetch_sources(repo, now, previous=None):
    cutoff = (now - timedelta(days=14)).strftime("%Y-%m-%d")
    common = ["--repo", repo, "--limit", "1000"]
    issue_fields = "number,title,url,state,createdAt,closedAt,closedByPullRequestsReferences"
    history_initialized = isinstance(previous, dict) and previous.get("issue_history_initialized") is True
    history_complete = previous.get("issue_history_complete") is True if history_initialized else False
    closed_command = ["gh", "issue", "list", *common, "--state", "closed"]
    if history_initialized:
        closed_command.extend(["--search", f"closed:>={cutoff}"])
    closed_command.extend(["--json", issue_fields])
    commands = [
        ["gh", "issue", "list", *common, "--state", "open", "--json", issue_fields],
        closed_command,
        ["gh", "pr", "list", *common, "--state", "all", "--search", f"updated:>={cutoff}", "--json",
         "number,url,createdAt,closedAt,mergedAt,closingIssuesReferences"],
    ]
    with ThreadPoolExecutor(max_workers=len(commands)) as pool:
        open_issues, closed_issues, pulls = list(pool.map(_gh_rows, commands))
    issues = _merge_issues(previous if history_initialized else None, open_issues, closed_issues)
    if not history_initialized:
        history_complete = len(closed_issues) < 1000
    limited = not history_complete or any(len(rows) >= 1000 for rows in (open_issues, closed_issues, pulls))
    return {"repo": repo, "fetched_epoch": now.timestamp(), "fetched_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "issues": issues, "pulls": pulls, "limited": limited,
            "issue_history_initialized": True, "issue_history_complete": history_complete}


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
