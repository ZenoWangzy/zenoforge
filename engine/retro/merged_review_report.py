import argparse
import json
import os
import re
import subprocess
import sys
from datetime import date, datetime, timezone
from pathlib import Path


PR_SEARCH_QUERY = (
    "query($q:String!,$after:String){search(query:$q,type:ISSUE,first:100,after:$after){"
    "issueCount pageInfo{hasNextPage endCursor} nodes{... on PullRequest{number mergedAt headRefName "
    "headRefOid mergeCommit{oid} body closingIssuesReferences(first:100){nodes{number "
    "repository{name owner{login}}}}}}}}"
)
MAX_PR_PAGES = 10
SHA_RE = re.compile(r"^[0-9a-f]{40}$", re.IGNORECASE)
ISSUE_BRANCH_RE = re.compile(r"(?:^|[/_-])issue-n?([1-9][0-9]*)(?:$|[/_-])", re.IGNORECASE)
ISSUE_REFERENCE_RE = re.compile(r"#([1-9][0-9]*)")
VERDICT_RE = re.compile(r"(READY|NOT_READY|INPUT_INCOMPLETE|REQUEST-CHANGES|APPROVE|BLOCK)([^A-Z0-9_-]|$)")
VERDICT_NAMES = {
    "READY": "READY",
    "NOT_READY": "NOT_READY",
    "INPUT_INCOMPLETE": "INPUT_INCOMPLETE",
    "REQUEST-CHANGES": "NOT_READY",
    "APPROVE": "READY",
    "BLOCK": "INPUT_INCOMPLETE",
}


def gh_json(arguments):
    result = subprocess.run(["gh", *arguments], capture_output=True, text=True, timeout=60, check=False)
    if result.returncode != 0:
        raise RuntimeError(f"GitHub command failed with exit code {result.returncode}")
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise RuntimeError("GitHub returned invalid JSON") from error


def parse_utc_day(value):
    try:
        parsed = date.fromisoformat(value)
    except ValueError as error:
        raise ValueError("UTC day must use YYYY-MM-DD") from error
    if parsed.isoformat() != value:
        raise ValueError("UTC day must use YYYY-MM-DD")
    return parsed


def utc_date(value):
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as error:
        raise ValueError("GitHub returned an invalid merge timestamp") from error
    if parsed.tzinfo is None:
        raise ValueError("GitHub returned a merge timestamp without a timezone")
    return parsed.astimezone(timezone.utc).date()


def valid_repo(value):
    return re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", value) is not None


def fetch_merged_prs(repo, merge_day):
    query_text = f"repo:{repo} is:pr is:merged merged:{merge_day.isoformat()}"
    rows = []
    seen_numbers = set()
    after = None
    issue_count = None
    cursors = set()
    for page_number in range(MAX_PR_PAGES):
        arguments = ["api", "graphql", "-f", f"query={PR_SEARCH_QUERY}", "-f", f"q={query_text}"]
        if after:
            arguments.extend(["-f", f"after={after}"])
        payload = gh_json(arguments)
        if not isinstance(payload, dict) or payload.get("errors"):
            raise RuntimeError("GitHub merged-PR search failed")
        data = payload.get("data")
        search = data.get("search") if isinstance(data, dict) else None
        page_info = search.get("pageInfo") if isinstance(search, dict) else None
        nodes = search.get("nodes") if isinstance(search, dict) else None
        total = search.get("issueCount") if isinstance(search, dict) else None
        if (not isinstance(search, dict) or type(total) is not int or total < 0 or not isinstance(nodes, list)
                or not isinstance(page_info, dict) or type(page_info.get("hasNextPage")) is not bool):
            raise RuntimeError("GitHub merged-PR search response is incomplete")
        if issue_count is None:
            issue_count = total
        elif issue_count != total:
            raise RuntimeError("GitHub merged-PR search changed during pagination")
        if issue_count >= MAX_PR_PAGES * 100:
            raise RuntimeError("GitHub merged-PR search exceeds its complete-result limit")
        for pull in nodes:
            if not isinstance(pull, dict) or type(pull.get("number")) is not int or pull["number"] < 1:
                raise RuntimeError("GitHub merged-PR search contains an invalid PR")
            number = pull["number"]
            if number in seen_numbers:
                raise RuntimeError("GitHub merged-PR search contains a duplicate PR")
            seen_numbers.add(number)
            merged_at = pull.get("mergedAt")
            if not isinstance(merged_at, str):
                raise RuntimeError(f"GitHub returned no merge time for PR #{number}")
            if utc_date(merged_at) != merge_day:
                continue
            merge_commit = pull.get("mergeCommit")
            merge_sha = merge_commit.get("oid") if isinstance(merge_commit, dict) else None
            if not isinstance(merge_sha, str) or not SHA_RE.fullmatch(merge_sha):
                raise RuntimeError(f"GitHub returned no merge SHA for PR #{number}")
            head_sha = pull.get("headRefOid")
            if not isinstance(head_sha, str) or not SHA_RE.fullmatch(head_sha):
                head_sha = ""
            rows.append({
                "number": number,
                "merged_at": merged_at,
                "merge_sha": merge_sha,
                "head_sha": head_sha,
                "head_ref": pull.get("headRefName") if isinstance(pull.get("headRefName"), str) else "",
                "body": pull.get("body") if isinstance(pull.get("body"), str) else "",
                "closing_issues": pull.get("closingIssuesReferences"),
            })
        if not page_info["hasNextPage"]:
            if issue_count is not None and len(seen_numbers) != issue_count:
                raise RuntimeError("GitHub merged-PR search pagination is incomplete")
            return sorted(rows, key=lambda row: (row["merged_at"], row["number"]))
        after = page_info.get("endCursor")
        if not isinstance(after, str) or not after or after in cursors:
            raise RuntimeError("GitHub merged-PR search returned an invalid pagination cursor")
        cursors.add(after)
        if page_number + 1 == MAX_PR_PAGES:
            break
    raise RuntimeError("GitHub merged-PR search exceeded its page limit")


def closing_issue_numbers(pull, repo):
    connection = pull.get("closing_issues")
    nodes = connection.get("nodes") if isinstance(connection, dict) else None
    if not isinstance(nodes, list):
        return set()
    owner, name = repo.lower().split("/", 1)
    numbers = set()
    for node in nodes:
        if not isinstance(node, dict) or type(node.get("number")) is not int or node["number"] < 1:
            continue
        repository = node.get("repository")
        repository_owner = repository.get("owner") if isinstance(repository, dict) else None
        login = repository_owner.get("login") if isinstance(repository_owner, dict) else None
        repository_name = repository.get("name") if isinstance(repository, dict) else None
        if isinstance(login, str) and isinstance(repository_name, str) and (login.lower(), repository_name.lower()) == (owner, name):
            numbers.add(node["number"])
    return numbers


def issue_number_for_pull(pull, repo):
    branch_matches = ISSUE_BRANCH_RE.findall(pull["head_ref"])
    if len(set(branch_matches)) == 1:
        return int(branch_matches[0])
    closing = closing_issue_numbers(pull, repo)
    if len(closing) == 1:
        return next(iter(closing))
    body_matches = set(ISSUE_REFERENCE_RE.findall(pull["body"]))
    if len(body_matches) == 1:
        return int(next(iter(body_matches)))
    return None


def issue_created_at(repo, number):
    payload = gh_json(["issue", "view", str(number), "--repo", repo, "--json", "number,createdAt"])
    if not isinstance(payload, dict) or payload.get("number") != number or not isinstance(payload.get("createdAt"), str):
        raise RuntimeError(f"GitHub returned no creation time for issue #{number}")
    return payload["createdAt"]


def verdict_from_report(contents):
    found = []
    lines = contents.splitlines()
    for line in lines:
        marker = re.search(r"VERDICT\s*:\s*", line, re.IGNORECASE)
        if marker is None:
            continue
        suffix = line[marker.end():].upper()
        first = VERDICT_RE.match(suffix)
        if first is None:
            continue
        found.append(VERDICT_NAMES[first.group(1)])
        for match in VERDICT_RE.finditer(suffix, first.end()):
            found.append(VERDICT_NAMES[match.group(1)])
    if not found:
        for index, line in enumerate(lines):
            if re.fullmatch(r"#+\s*VERDICT\s*", line.strip(), re.IGNORECASE):
                following = next((item.strip().upper() for item in lines[index + 1:] if item.strip()), "")
                if following in ("READY", "NOT_READY", "INPUT_INCOMPLETE"):
                    found.append(following)
                break
    normalized = set(found)
    return next(iter(normalized)) if len(normalized) == 1 else None


def first_review_verdicts(reviews_dir, pr_numbers):
    wanted = set(pr_numbers)
    pattern = re.compile(r"review-([1-9][0-9]*)-(?:r-)?([0-9]{8}T[0-9]{6}Z)\.md")
    candidates = {}
    for path in reviews_dir.iterdir():
        match = pattern.fullmatch(path.name)
        if match is None or not path.is_file() or int(match.group(1)) not in wanted:
            continue
        pr_number = int(match.group(1))
        stamp = match.group(2)
        try:
            parsed = datetime.strptime(stamp, "%Y%m%dT%H%M%SZ").replace(tzinfo=timezone.utc)
        except ValueError:
            continue
        contents = path.read_text(encoding="utf-8", errors="replace")
        verdict = verdict_from_report(contents)
        if verdict is not None:
            candidates.setdefault(pr_number, []).append((parsed, path.name, verdict))
    first = {}
    for pr_number, reports in candidates.items():
        _, filename, verdict = min(reports)
        first[pr_number] = {"filename": filename, "verdict": verdict}
    return first


def percent(numerator, denominator):
    return "N/A" if denominator == 0 else f"{100 * numerator / denominator:.1f}%"


def render_report(repo, merge_day, pulls, reviews_dir):
    pull_issues = {pull["number"]: issue_number_for_pull(pull, repo) for pull in pulls}
    issue_numbers = {number for number in pull_issues.values() if number is not None}
    issue_dates = {number: issue_created_at(repo, number) for number in sorted(issue_numbers)}
    reviews = first_review_verdicts(reviews_dir, (pull["number"] for pull in pulls))
    rows = []
    for pull in pulls:
        issue_number = pull_issues[pull["number"]]
        review = reviews.get(pull["number"])
        rows.append({
            "pull": pull,
            "issue_number": issue_number,
            "issue_created_at": issue_dates.get(issue_number, "") if issue_number is not None else "",
            "review": review,
        })
    total = len(rows)
    matched = sum(row["review"] is not None for row in rows)
    first_pass = sum(row["review"] is not None and row["review"]["verdict"] == "READY" for row in rows)
    output = [
        f"UTC merge day: {merge_day.isoformat()}",
        f"Merged PR SHAs: {total}",
        f"SHA coverage: {matched}/{total} ({percent(matched, total)})",
        f"First-pass rate: {first_pass}/{matched} ({percent(first_pass, matched)})",
        "PR\tMERGE_SHA\tHEAD_SHA\tISSUE\tISSUE_CREATED_AT\tFIRST_VERDICT\tFIRST_REVIEW",
    ]
    for row in rows:
        pull = row["pull"]
        review = row["review"]
        output.append("\t".join((
            f"#{pull['number']}",
            pull["merge_sha"],
            pull["head_sha"] or "UNKNOWN",
            f"#{row['issue_number']}" if row["issue_number"] is not None else "UNKNOWN",
            row["issue_created_at"] or "UNKNOWN",
            review["verdict"] if review is not None else "MISSING",
            review["filename"] if review is not None else "",
        )))
    return "\n".join(output) + "\n"


def main(argv=None):
    parser = argparse.ArgumentParser(description="Join one UTC merge day to first factory review verdicts.")
    parser.add_argument("utc_day")
    parser.add_argument("--repo", required=True)
    parser.add_argument("--reviews-dir", default=os.environ.get("MAC_AUTOPILOT_SUPERVISOR_DIR"))
    arguments = parser.parse_args(argv)
    try:
        merge_day = parse_utc_day(arguments.utc_day)
        if not valid_repo(arguments.repo):
            raise ValueError("repo must use OWNER/REPO")
        if not isinstance(arguments.reviews_dir, str) or not arguments.reviews_dir:
            raise ValueError("reviews directory is unavailable; source runtime-env.sh or pass --reviews-dir")
        reviews_dir = Path(arguments.reviews_dir)
        if not reviews_dir.is_dir():
            raise ValueError("reviews directory does not exist")
        pulls = fetch_merged_prs(arguments.repo, merge_day)
        sys.stdout.write(render_report(arguments.repo, merge_day, pulls, reviews_dir))
    except (OSError, RuntimeError, ValueError, subprocess.TimeoutExpired) as error:
        print(f"merged-review-report: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
