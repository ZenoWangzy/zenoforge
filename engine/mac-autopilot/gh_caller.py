import inspect
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
ENGINE_ROOT = REPO_ROOT / "engine"
SEARCH_CURSORS = {}
STAGE_CURSORS = {}


def fallback_script(command):
    if len(command) >= 3 and command[:2] in (["gh", "issue"], ["gh", "pr"]) and command[2] in ("view", "list"):
        return ENGINE_ROOT / "lib.d" / "gh-rest-fallback.py"
    if len(command) >= 3 and command[:3] == ["gh", "api", "graphql"]:
        query = next((arg[6:] for arg in command[3:] if arg.startswith("query=")), "").lstrip()
        if ((query.startswith("{") or re.match(r"query(?:\s|\()", query))
                and re.search(r"issue|Issue|pullRequest|PullRequest|search", query)
                and not re.search(r"\bmutation\b", query)):
            return ENGINE_ROOT / "lib.d" / "gh-graphql-rest.py"
    return None


def gateway_failure(result):
    error = result.stderr or ""
    if isinstance(error, bytes):
        error = error.decode("utf-8", "replace")
    return result.returncode != 0 and bool(re.search(r"HTTP(?:/[0-9.]+)?\s+(?:502|503|504)(?:\D|$)", error, re.I))


def record_metric(path, env, result, fallback=False):
    try:
        with open(path, encoding="utf-8") as stream:
            row = stream.readline().rstrip("\n").split("\t")
        if len(row) < 8:
            return
        row[5] = str(result)
        if fallback:
            row[7] = "fallback"
        home = env.get("AGENT_HOME") or env.get("ZF_HOME") or str(Path(env.get("HOME", "")) / ".zenoforge")
        log = env.get("ZF_GH_MEASURE_FILE") or str(Path(home) / "measure" / "gh-calls.tsv")
        with open(log, "a", encoding="utf-8") as stream:
            stream.write("\t".join(row) + "\n")
    except OSError:
        pass


def search_variables(command):
    if command[:3] != ["gh", "api", "graphql"]:
        return {}
    values = {}
    for arg in command[3:]:
        if isinstance(arg, str) and "=" in arg:
            key, value = arg.split("=", 1)
            if key in {"query", "q", "after", "owner", "name"}:
                values[key] = value
    return values


def remember_search_cursor(command, result):
    variables = search_variables(command)
    if result.returncode or not variables.get("q"):
        return
    try:
        search = json.loads(result.stdout)["data"]["search"]
        nodes, page = search["nodes"], search["pageInfo"]
        previous = SEARCH_CURSORS.get((variables.get("query"), variables["q"], variables["after"])) if variables.get("after") else []
        if previous is None or not isinstance(nodes, list) or not all(type(row.get("number")) is int for row in nodes):
            return
        cursor = page.get("endCursor")
        if page.get("hasNextPage") is True and isinstance(cursor, str) and cursor:
            SEARCH_CURSORS[(variables.get("query"), variables["q"], cursor)] = previous + [row["number"] for row in nodes]
    except (KeyError, TypeError, ValueError, AttributeError):
        return


def stage_repo(variables, env):
    owner, name = variables.get("owner", ""), variables.get("name", "")
    if owner == "{owner}" or name == "{repo}":
        repo = env.get("GH_REPO") or env.get("ZF_REPO") or ""
        if "/" in repo:
            owner, name = repo.split("/", 1)
    return owner, name


def remember_stage_cursor(command, result, env):
    variables = search_variables(command)
    if result.returncode or not variables.get("query"):
        return
    pattern = r'(a[0-9]+)\s*:\s*issues\s*\([^)]*?labels\s*:\s*\[\s*("(?:[^"\\]|\\.)*")'
    try:
        repository = json.loads(result.stdout)["data"]["repository"]
        owner, name = stage_repo(variables, env)
        if variables.get("after"):
            label = re.search(r'\bissues\s*\([^)]*?labels\s*:\s*\[\s*("(?:[^"\\]|\\.)*")', variables["query"])
            if label:
                label = json.loads(label.group(1))
                previous = STAGE_CURSORS.get((owner, name, label, variables["after"]))
                block = repository["issues"]
                page, nodes = block["pageInfo"], block["nodes"]
                cursor = page.get("endCursor")
                if previous is not None and page.get("hasNextPage") is True and isinstance(cursor, str) and cursor and all(type(row.get("number")) is int for row in nodes):
                    STAGE_CURSORS[(owner, name, label, cursor)] = previous + [row["number"] for row in nodes]
        for match in re.finditer(pattern, variables["query"]):
            alias, label = match.groups()
            block = repository[alias]
            page, nodes = block["pageInfo"], block["nodes"]
            cursor = page.get("endCursor")
            if page.get("hasNextPage") is True and isinstance(cursor, str) and cursor and all(type(row.get("number")) is int for row in nodes):
                STAGE_CURSORS[(owner, name, json.loads(label), cursor)] = [row["number"] for row in nodes]
    except (KeyError, TypeError, ValueError, AttributeError):
        return


def run_with_fallback(command, options, script):
    env = options["env"]
    check = options.get("check", False)
    attempt_options = {**options, "check": False}
    with tempfile.TemporaryDirectory() as directory:
        metrics = str(Path(directory) / "metrics")
        attempt_options["env"] = {**env, "ZF_GH_MEASURE_DEFER_FILE": metrics}
        result = subprocess.run(command, **attempt_options)
        if gateway_failure(result):
            backoff = env.get("ZF_GH_RETRY_BACKOFF_SECONDS", "2")
            time.sleep(min(int(backoff), 30) if backoff.isdigit() else 2)
            result = subprocess.run(command, **attempt_options)
            if gateway_failure(result):
                text_mode = bool(options.get("text") or options.get("universal_newlines") or options.get("encoding") or options.get("errors"))
                fallback_options = {key: options[key] for key in ("cwd", "timeout") if key in options}
                fallback_env = env.copy()
                variables = search_variables(command)
                prefix = SEARCH_CURSORS.get((variables.get("query"), variables.get("q"), variables.get("after")))
                if prefix is not None:
                    fallback_env["ZF_GH_GRAPHQL_PREFIX"] = json.dumps(prefix)
                label = re.search(r'\bissues\s*\([^)]*?labels\s*:\s*\[\s*("(?:[^"\\]|\\.)*")', variables.get("query", ""))
                if label and variables.get("after"):
                    owner, name = stage_repo(variables, env)
                    stage_prefix = STAGE_CURSORS.get((owner, name, json.loads(label.group(1)), variables["after"]))
                    if stage_prefix is not None:
                        fallback_env["ZF_GH_GRAPHQL_STAGE_PREFIX"] = json.dumps(stage_prefix)
                fallback_options.update({"capture_output": True, "text": text_mode, "env": fallback_env})
                fallback = subprocess.run([sys.executable, str(script), *command[1:]], **fallback_options)
                if fallback.returncode == 0:
                    result = subprocess.CompletedProcess(command, 0, fallback.stdout, fallback.stderr)
                    record_metric(metrics, env, 0, True)
                    return result
                separator = b"\n" if isinstance(result.stderr, bytes) else "\n"
                stderr = separator.join((fallback.stderr.rstrip(), result.stderr))
                result = subprocess.CompletedProcess(command, fallback.returncode, fallback.stdout, stderr)
        record_metric(metrics, env, result.returncode)
    if check and result.returncode:
        raise subprocess.CalledProcessError(result.returncode, command, output=result.stdout, stderr=result.stderr)
    return result


def run_gh(command, caller_frame=None, **options):
    frame = caller_frame or inspect.currentframe().f_back
    try:
        filename = Path(frame.f_code.co_filename)
        try:
            source = filename.resolve().relative_to(REPO_ROOT).as_posix()
        except ValueError:
            source = filename.name
        caller = f"{source}:{frame.f_lineno}"
    finally:
        del frame
    env = options.get("env")
    env = os.environ.copy() if env is None else env.copy()
    env["ZF_GH_CALLER"] = caller
    options["env"] = env
    script = fallback_script(command)
    if script and options.get("capture_output"):
        result = run_with_fallback(command, options, script)
        remember_search_cursor(command, result)
        remember_stage_cursor(command, result, env)
        return result
    return subprocess.run(command, **options)
