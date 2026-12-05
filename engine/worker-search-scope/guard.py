#!/usr/bin/env python3
import os
import shutil
import sys
import tempfile


tool = os.path.basename(sys.argv[0])
args = sys.argv[1:]
home = os.path.realpath(os.environ.get("HOME") or os.path.expanduser("~"))
protected = {
    home,
    os.path.realpath(os.path.join(home, ".zenoforge")),
    os.path.realpath(os.path.join(home, "project")),
    os.path.realpath(os.sep),
    os.path.realpath(os.path.join(os.sep, "home")),
}
agent_root = os.environ.get("ZF_WORKER_SEARCH_AGENT_ROOT")
if agent_root:
    protected.add(os.path.realpath(agent_root))


def roots_from_file(path):
    replay = tempfile.TemporaryFile() if path == "-" else None
    try:
        source = sys.stdin.buffer if path == "-" else open(path, "rb")
    except OSError:
        return []
    roots = []
    pending = bytearray()
    try:
        try:
            while True:
                chunk = source.read(65536)
                if not chunk:
                    break
                if replay is not None:
                    replay.write(chunk)
                pending.extend(chunk)
                while True:
                    separator = pending.find(0)
                    if separator < 0:
                        break
                    root = os.fsdecode(bytes(pending[:separator]))
                    del pending[: separator + 1]
                    if root:
                        roots.append(root)
                        if normalized_root(root) in protected:
                            return roots
            if pending:
                root = os.fsdecode(bytes(pending))
                roots.append(root)
                if normalized_root(root) in protected:
                    return roots
        except OSError:
            pass
    finally:
        if path != "-":
            source.close()
    if replay is not None:
        replay.flush()
        replay.seek(0)
        os.dup2(replay.fileno(), 0)
    return roots


def rg_roots(values):
    value_options = {
        "-e", "--regexp", "-f", "--file", "-r", "--replace", "-g", "--glob", "--iglob",
        "-t", "--type", "-T", "--type-not", "--type-add", "--type-clear", "-m", "--max-count",
        "-d", "--max-depth", "--max-filesize", "-M", "--max-columns", "-A", "--after-context", "-B",
        "--before-context", "-C", "--context", "--context-separator", "--field-context-separator",
        "--field-match-separator", "--sort", "--sortr", "--engine", "-E", "--encoding",
        "--pre", "--pre-glob", "--path-separator", "--hostname-bin", "--hyperlink-format",
        "--ignore-file", "--color", "--colors", "--generate", "-j", "--threads", "--dfa-size-limit",
        "--regex-size-limit",
    }
    pattern_options = {"-e", "--regexp", "-f", "--file"}
    positionals = []
    pattern_seen = False
    list_mode = False
    options_enabled = True
    i = 0
    while i < len(values):
        value = values[i]
        if options_enabled and value == "--":
            options_enabled = False
            i += 1
            continue
        if options_enabled and value == "--files":
            list_mode = True
            i += 1
            continue
        if options_enabled and value in value_options:
            pattern_seen = pattern_seen or (value in pattern_options and i + 1 < len(values))
            i += 2
            continue
        if options_enabled and value.startswith("--") and "=" in value:
            option = value.split("=", 1)[0]
            pattern_seen = pattern_seen or option in pattern_options
            i += 1
            continue
        if options_enabled and value.startswith("--"):
            i += 1
            continue
        if options_enabled and value.startswith("-") and value != "-":
            cluster = value[1:]
            consumed_value = False
            for index, letter in enumerate(cluster):
                if letter in "efgrjdtETmMABC":
                    if letter in "ef" and (index < len(cluster) - 1 or i + 1 < len(values)):
                        pattern_seen = True
                    consumed_value = index == len(cluster) - 1
                    break
            i += 2 if consumed_value else 1
            continue
        if not list_mode and not pattern_seen:
            pattern_seen = True
        else:
            positionals.append(value)
        i += 1
    if list_mode:
        return positionals if positionals else [os.curdir]
    if pattern_seen:
        return positionals if positionals else [os.curdir]
    return []


def find_roots(values):
    if "--help" in values or "--version" in values:
        return []
    roots = []
    i = 0
    literal_path = False
    files0_from = None
    while i < len(values):
        value = values[i]
        if literal_path:
            roots.append(value)
            literal_path = False
            i += 1
            continue
        if value == "--":
            literal_path = True
            i += 1
            continue
        if value in {"-H", "-L", "-P"}:
            i += 1
            continue
        if value in {"-files0-from", "--files0-from"}:
            files0_from = values[i + 1] if i + 1 < len(values) else ""
            i += 2
            continue
        if value.startswith(("-files0-from=", "--files0-from=")):
            files0_from = value.split("=", 1)[1]
            i += 1
            continue
        if value in {"-D", "-O"}:
            i += 2
            continue
        if value == "-regextype":
            i += 2
            continue
        if value.startswith("-D") or value.startswith("-O"):
            i += 1
            continue
        if value.startswith("-") or value in {"!", "(", ")"}:
            break
        roots.append(value)
        i += 1
    if files0_from is not None:
        return roots + roots_from_file(files0_from)
    return roots if roots else [os.curdir]


def grep_roots(values):
    value_options = {
        "-e", "--regexp", "-f", "--file", "-m", "--max-count", "-A",
        "--after-context", "-B", "--before-context", "-C", "--context", "-d",
        "--directories", "-D", "--devices", "--exclude", "--exclude-dir",
        "--exclude-from", "--include", "--label", "--binary-files",
        "--group-separator",
    }
    pattern_options = {"-e", "--regexp", "-f", "--file"}
    positionals = []
    pattern_seen = False
    recursive = False
    options_enabled = True
    i = 0
    while i < len(values):
        value = values[i]
        if options_enabled and value == "--":
            options_enabled = False
            i += 1
            continue
        if options_enabled and value.startswith("--di") and "--directories".startswith(value):
            recursive = i + 1 < len(values) and values[i + 1] == "recurse"
            i += 2
            continue
        if options_enabled and value in value_options:
            pattern_seen = pattern_seen or (value in pattern_options and i + 1 < len(values))
            if value in {"-d", "--directories"} and i + 1 < len(values) and values[i + 1] == "recurse":
                recursive = True
            i += 2
            continue
        if options_enabled and value.startswith("--") and "=" in value:
            option, setting = value.split("=", 1)
            pattern_seen = pattern_seen or option in pattern_options
            if option.startswith("--di") and "--directories".startswith(option) and setting == "recurse":
                recursive = True
            i += 1
            continue
        if options_enabled and value.startswith(("--rec", "--der")):
            recursive = True
            i += 1
            continue
        if options_enabled and value.startswith("--"):
            i += 1
            continue
        if options_enabled and value.startswith("-") and value != "-":
            cluster = value[1:]
            consumed_value = False
            for index, letter in enumerate(cluster):
                if letter in "rR":
                    recursive = True
                if letter in "efmABCDd":
                    attached = cluster[index + 1 :]
                    setting = attached if attached else (values[i + 1] if i + 1 < len(values) else "")
                    if letter in "ef" and (attached or i + 1 < len(values)):
                        pattern_seen = True
                    if letter == "d" and setting == "recurse":
                        recursive = True
                    consumed_value = not attached
                    break
            i += 2 if consumed_value else 1
            continue
        if not pattern_seen:
            pattern_seen = True
        else:
            positionals.append(value)
        i += 1
    if not recursive:
        return []
    return positionals if positionals else ([os.curdir] if pattern_seen else [])


def normalized_root(value):
    if value == "-":
        return None
    return os.path.realpath(value if os.path.isabs(value) else os.path.join(os.getcwd(), value))


def roots_for_command():
    if tool == "rg":
        return rg_roots(args)
    if tool == "find":
        return find_roots(args)
    if tool == "grep":
        return grep_roots(args)
    return []


roots = roots_for_command()
if any(normalized_root(root) in protected for root in roots if normalized_root(root) is not None):
    kind = "recursive grep" if tool == "grep" else tool
    print(f"zf-search-scope: refused {kind} at a protected tree root; scope it to a named subdirectory or use git -C <repo> grep", file=sys.stderr)
    sys.exit(2)


shim_dir = os.path.realpath(os.path.dirname(sys.argv[0]))
real = shutil.which(tool, path=os.pathsep.join(
    entry for entry in os.environ.get("PATH", "").split(os.pathsep)
    if os.path.realpath(entry or os.curdir) != shim_dir
))
if real is None or os.path.realpath(real) == os.path.realpath(sys.argv[0]):
    print(f"zf-search-scope: no real {tool} on PATH outside the shim directory", file=sys.stderr)
    sys.exit(127)
os.execv(real, [real, *args])
