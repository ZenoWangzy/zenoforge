import json
import os
import re
import subprocess


def _included_config_paths(path, seen):
    path = os.path.realpath(path)
    if path in seen:
        return ()
    seen.add(path)
    paths = {path}
    include_section = False
    section = re.compile(r'^\s*\[\s*include(?:If\s+"(?:[^"\\]|\\.)*")?\s*\]\s*$', re.I)
    include_path = re.compile(r'^\s*path\s*=\s*(.*?)\s*$', re.I)
    try:
        with open(path, encoding="utf-8") as source:
            for line in source:
                if line.lstrip().startswith("["):
                    include_section = bool(section.fullmatch(line))
                elif include_section:
                    match = include_path.fullmatch(line)
                    if match:
                        value = match[1]
                        if value.startswith('"') and value.endswith('"'):
                            try:
                                value = json.loads(value)
                            except ValueError:
                                value = value[1:-1]
                        included = os.path.expanduser(os.path.expandvars(value))
                        if not os.path.isabs(included):
                            included = os.path.join(os.path.dirname(path), included)
                        paths.update(_included_config_paths(included, seen))
    except OSError:
        pass
    return tuple(paths)


def origin_config_paths(cwd):
    if not isinstance(cwd, str) or not os.path.isabs(cwd):
        return ()
    input_path = os.path.abspath(cwd)
    path = os.path.realpath(cwd)
    if not os.path.isdir(path):
        path = os.path.dirname(path)
    paths = {input_path}
    while True:
        control = os.path.join(path, ".git")
        if os.path.isdir(control):
            gitdir = control
        elif os.path.isfile(control):
            try:
                with open(control, encoding="utf-8") as source:
                    marker = source.readline(4096).strip()
            except OSError:
                return tuple(sorted(paths | {control}))
            prefix, separator, value = marker.partition("gitdir:")
            if prefix or not separator or not value.strip():
                return tuple(sorted(paths | {control}))
            gitdir = value.strip()
            if not os.path.isabs(gitdir):
                gitdir = os.path.join(path, gitdir)
            gitdir = os.path.realpath(gitdir)
        else:
            paths.add(control)
            parent = os.path.dirname(path)
            if parent == path:
                return tuple(sorted(paths))
            path = parent
            continue
        paths.update((control, os.path.join(gitdir, "commondir")))
        config_paths = [os.path.join(gitdir, name) for name in ("config", "config.worktree")]
        try:
            with open(os.path.join(gitdir, "commondir"), encoding="utf-8") as source:
                common_dir = source.readline(4096).strip()
        except OSError:
            common_dir = ""
        if common_dir:
            if not os.path.isabs(common_dir):
                common_dir = os.path.join(gitdir, common_dir)
            common_dir = os.path.realpath(common_dir)
            config_paths.extend(os.path.join(common_dir, name) for name in ("config", "config.worktree"))
        for config_path in config_paths:
            paths.update(_included_config_paths(config_path, set()))
        return tuple(sorted(paths))


def global_config_paths():
    paths = []
    if os.environ.get("GIT_CONFIG_GLOBAL"):
        paths.append(os.environ["GIT_CONFIG_GLOBAL"])
    else:
        home = os.path.expanduser("~")
        xdg = os.environ.get("XDG_CONFIG_HOME") or os.path.join(home, ".config")
        paths.extend((os.path.join(home, ".gitconfig"), os.path.join(xdg, "git", "config")))
    if not os.environ.get("GIT_CONFIG_NOSYSTEM"):
        paths.append(os.environ.get("GIT_CONFIG_SYSTEM") or "/etc/gitconfig")
    included = set()
    for path in paths:
        included.update(_included_config_paths(path, set()))
    return tuple(sorted(included))


def origin_repo(cwd):
    if not cwd:
        return None
    try:
        url = subprocess.run(["git", "-C", cwd, "config", "--get", "remote.origin.url"],
                             capture_output=True, text=True, timeout=3).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return None
    match = re.search(r"github\.com[:/]([\w.-]+)/([\w.-]+?)(?:\.git)?$", url)
    return f"{match[1]}/{match[2]}" if match else None
