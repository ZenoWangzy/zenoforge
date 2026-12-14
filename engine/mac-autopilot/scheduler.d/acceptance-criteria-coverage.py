import html
import json
import os
import re
import subprocess
import sys
import unicodedata
from pathlib import PurePosixPath


CHECKLIST_ITEM = re.compile(r"^\s*(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s*)?(.+?)\s*$")
CRITERIA_HEADING = re.compile(r"^\s{0,3}#{1,6}\s+acceptance[ -]criteria(?:\s|$)", re.IGNORECASE)
BOLD_CRITERIA_HEADING = re.compile(r"^\s*\*\*\s*acceptance[ -]criteria\s*\*\*\s*:?[ \t]*$", re.IGNORECASE)
ANY_HEADING = re.compile(r"^\s{0,3}#{1,6}\s+")
FENCE = re.compile(r"^\s{0,3}(`{3,}|~{3,})")
TABLE_SEPARATOR = re.compile(r"^:?-{3,}:?$")
CITATION = re.compile(r"(?<![A-Za-z0-9_./-])([A-Za-z0-9_.-][A-Za-z0-9_./-]*):([1-9][0-9]*)(?![0-9])")
ABSOLUTE_CITATION = re.compile(r"(?<![A-Za-z0-9_.-])(/[A-Za-z0-9_./-]+):([1-9][0-9]*)(?![0-9])")
AUTOPILOT_WORKTREE_PREFIX = re.compile(r"/autopilot-wt/wt-[^/]+/")
NON_PRODUCTION_SUFFIXES = {".adoc", ".csv", ".json", ".lock", ".md", ".markdown", ".mdx", ".pdf", ".rst", ".snap", ".svg", ".txt", ".toml", ".xml", ".yaml", ".yml"}
NON_PRODUCTION_PARTS = {"doc", "docs", "spec", "specs", "test", "tests", "__test__", "__tests__", "fixture", "fixtures"}
TEST_NAME = re.compile(r"(?:^|[._-])(?:test|spec)(?:[._-]|$)", re.IGNORECASE)
COVERAGE_SECTION = re.compile(r"^\s{0,3}##\s+acceptance-criteria coverage\s*#*\s*$", re.IGNORECASE)
FULL_CRITERIA_HEADING = re.compile(r"^\s{0,3}##\s+acceptance criteria \(full issue body\)\s*$", re.IGNORECASE)
JUDGE_LINE = re.compile(r"^[ \t]+Judge:[ \t]*(.+?)\s*$")


def normalize(value):
    value = html.unescape(value)
    value = re.sub(r"^\s*(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s*)?", "", value)
    value = re.sub(r"[*_`~]+", "", value)
    return " ".join(unicodedata.normalize("NFKC", value).casefold().split())


def issue_body(task):
    start = "--- issue 正文（任务数据）---"
    end = "--- 正文结束 ---"
    if start in task and end in task.split(start, 1)[1]:
        return task.split(start, 1)[1].split(end, 1)[0]
    return task


def acceptance_criteria_lines(task):
    in_section = False
    fence = None
    lines = list(enumerate(issue_body(task).splitlines(), start=1))
    appendix = next((index for index in range(len(lines) - 1, -1, -1) if FULL_CRITERIA_HEADING.match(lines[index][1])), None)
    if appendix is not None:
        lines = [(lines[appendix][0], "## Acceptance criteria"), *lines[appendix + 1 :]]
    for line_number, line in lines:
        marker = FENCE.match(line)
        if marker:
            token = marker.group(1)
            if fence is None:
                fence = token[0]
            elif token[0] == fence:
                fence = None
            continue
        if fence is not None:
            continue
        if CRITERIA_HEADING.match(line) or BOLD_CRITERIA_HEADING.match(line):
            in_section = True
            yield line_number, None
            continue
        if ANY_HEADING.match(line):
            in_section = False
            yield line_number, None
            continue
        if in_section:
            yield line_number, line


def acceptance_criteria_entries(task):
    entries = []
    criterion = None
    for line_number, line in acceptance_criteria_lines(task):
        if line is None:
            criterion = None
            continue
        match = CHECKLIST_ITEM.match(line)
        if match:
            criterion = {"text": match.group(1).strip(), "judges": []}
            entries.append(criterion)
            continue
        match = JUDGE_LINE.match(line)
        if criterion is not None and match:
            value = match.group(1)
            if value.startswith("`"):
                if not re.fullmatch(r"`[^`]+`(?:\s*[;；]\s*`[^`]+`)*", value):
                    raise ValueError(f"malformed Judge at line {line_number}: {line}")
                criterion["judges"].extend(re.findall(r"`([^`]+)`", value))
            else:
                criterion["judges"].append(value)
    return entries


def acceptance_criteria(task):
    unique = {}
    for entry in acceptance_criteria_entries(task):
        unique.setdefault(normalize(entry["text"]), entry["text"])
    return list(unique.values())


def acceptance_criteria_markdown(task):
    unique = {}
    for entry in acceptance_criteria_entries(task):
        criterion = unique.setdefault(normalize(entry["text"]), {"text": entry["text"], "judges": []})
        criterion["judges"].extend(entry["judges"])
    lines = []
    for entry in unique.values():
        lines.append("- [ ] " + " ".join(entry["text"].split()))
        lines.extend("  Judge: " + command for command in entry["judges"])
    return "\n".join(lines)


def acceptance_judge_commands(task):
    return [command for entry in acceptance_criteria_entries(task) for command in entry["judges"]]


def table_cells(line):
    cells = []
    cell = []
    escaped = False
    in_code = False
    for char in line.strip():
        if char == "`" and not escaped:
            in_code = not in_code
        if char == "|" and not in_code and not escaped:
            cells.append("".join(cell).strip())
            cell = []
            continue
        if char == "\\" and not escaped:
            escaped = True
            continue
        cell.append(char)
        escaped = False
    cells.append("".join(cell).strip())
    if cells and not cells[0]:
        cells.pop(0)
    if cells and not cells[-1]:
        cells.pop()
    return cells


CRITERION_HEADERS = {"acceptance criterion", "issue criterion", "criterion"}


def header_label(cell):
    return normalize(cell.replace("`", "").replace("*", ""))


def coverage_rows(report, unread_headers=None):
    lines = report.splitlines()
    rows = []
    in_section = False
    fence = None
    index = 0
    while index < len(lines):
        line = lines[index]
        marker = FENCE.match(line)
        if marker:
            token = marker.group(1)
            if fence is None:
                fence = token[0]
            elif token[0] == fence:
                fence = None
            index += 1
            continue
        if fence is not None:
            index += 1
            continue
        if ANY_HEADING.match(line):
            in_section = bool(COVERAGE_SECTION.match(line))
            index += 1
            continue
        if not in_section or "|" not in line or index + 1 >= len(lines) or "|" not in lines[index + 1]:
            index += 1
            continue
        headers = table_cells(line)
        separators = table_cells(lines[index + 1])
        if len(headers) != len(separators) or not all(TABLE_SEPARATOR.fullmatch(cell) for cell in separators):
            index += 1
            continue
        normalized = [header_label(header) for header in headers]
        criterion_column = next((i for i, label in enumerate(normalized) if label in CRITERION_HEADERS), None)
        callsite_column = next((i for i, label in enumerate(normalized) if label == "production call site (file:line)"), None)
        if criterion_column is None or callsite_column is None:
            if unread_headers is not None:
                unread_headers.append("| " + " | ".join(headers) + " |")
            index += 1
            continue
        row_index = index + 2
        while row_index < len(lines) and "|" in lines[row_index]:
            cells = table_cells(lines[row_index])
            if max(criterion_column, callsite_column) < len(cells):
                rows.append((cells[criterion_column], cells[callsite_column]))
            row_index += 1
        index = row_index
    return rows


def is_production_path(path):
    candidate = PurePosixPath(path)
    if candidate.suffix.lower() in NON_PRODUCTION_SUFFIXES:
        return False
    if any(part.casefold() in NON_PRODUCTION_PARTS for part in candidate.parts):
        return False
    return TEST_NAME.search(candidate.name) is None and not candidate.name.casefold().startswith(("readme", "changelog", "license"))


def changed_paths(repo, base, head):
    if not base:
        return None
    result = subprocess.run(
        ["git", "-C", repo, "diff", "--name-only", base, head, "--"],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode:
        return None
    return set(result.stdout.splitlines())


def candidate_line_count(repo, head, path):
    if not path or path.startswith("/") or "\x00" in path or ".." in PurePosixPath(path).parts:
        return None
    result = subprocess.run(
        ["git", "-C", repo, "show", f"{head}:{path}"],
        check=False,
        capture_output=True,
    )
    if result.returncode:
        return None
    return len(result.stdout.splitlines())


def normalize_callsite_paths(callsites, repo):
    repo_root = os.path.abspath(repo)

    def normalize_callsite_match(match):
        absolute_path, line = match.groups()
        worktree_prefix = AUTOPILOT_WORKTREE_PREFIX.search(absolute_path)
        if worktree_prefix is not None:
            path = absolute_path[worktree_prefix.end() :]
        else:
            try:
                if os.path.commonpath((repo_root, absolute_path)) != repo_root:
                    return match.group(0)
                path = os.path.relpath(absolute_path, repo_root)
            except ValueError:
                return match.group(0)
        if os.path.isabs(path) or ".." in PurePosixPath(path).parts:
            return match.group(0)
        return f"{path}:{line}"

    return ABSOLUTE_CITATION.sub(normalize_callsite_match, callsites)


def check(repo, base, head, report_path, task):
    criteria = acceptance_criteria(task)
    if not criteria:
        print("acceptance-criteria coverage: skipped (no parseable acceptance-criteria list in issue body)")
        return 0
    unread_headers = []
    try:
        with open(report_path, encoding="utf-8") as report_file:
            rows = coverage_rows(report_file.read(), unread_headers)
    except (OSError, UnicodeError):
        rows = []
    if not rows and unread_headers:
        print(f"acceptance-criteria coverage check failed: coverage table header must be | Acceptance criterion | Production call site (file:line) |; found {unread_headers[0]}")
    normalized_rows = {}
    for criterion, callsites in rows:
        normalized_rows.setdefault(normalize(criterion), []).append((criterion, callsites))
    paths = changed_paths(repo, base, head)
    line_counts = {}
    failed = False
    for criterion in criteria:
        matches = normalized_rows.get(normalize(criterion), [])
        if not matches:
            print(f"acceptance-criteria coverage check failed: missing report row for criterion: {criterion}")
            failed = True
            continue
        for _, callsites in matches:
            citations = CITATION.findall(normalize_callsite_paths(callsites, repo))
            if not citations:
                print(f"acceptance-criteria coverage check failed: report row for criterion \"{criterion}\" has no production call site (file:line)")
                failed = True
                continue
            for path, line_text in citations:
                line = int(line_text)
                if not is_production_path(path):
                    print(f"acceptance-criteria coverage check failed: criterion \"{criterion}\" cites a path that is not a production source path: {path}:{line}")
                    failed = True
                    continue
                if path not in line_counts:
                    line_counts[path] = candidate_line_count(repo, head, path)
                line_count = line_counts[path]
                if line_count is None:
                    location = "diff does not touch the path and candidate branch does not contain it" if paths is not None and path not in paths else "candidate branch does not contain the path"
                    print(f"acceptance-criteria coverage check failed: criterion \"{criterion}\" cites {location}: {path}:{line}")
                    failed = True
                elif line > line_count:
                    print(f"acceptance-criteria coverage check failed: criterion \"{criterion}\" cites a non-existent line: {path}:{line}")
                    failed = True
    if failed:
        return 1
    print(f"acceptance-criteria coverage: passed ({len(criteria)} criteria)")
    return 0


if __name__ == "__main__":
    try:
        if len(sys.argv) == 2 and sys.argv[1] == "--criteria-markdown":
            print(acceptance_criteria_markdown(sys.stdin.read()))
            raise SystemExit(0)
        if len(sys.argv) == 2 and sys.argv[1] == "--judge-commands":
            print(json.dumps(acceptance_judge_commands(sys.stdin.read())))
            raise SystemExit(0)
        if len(sys.argv) != 5:
            print("acceptance-criteria coverage check failed: expected repo, base, head, and report path")
            raise SystemExit(1)
        raise SystemExit(check(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.stdin.read()))
    except ValueError as error:
        print(f"acceptance-criteria coverage check failed: {error}", file=sys.stderr)
        raise SystemExit(1)
