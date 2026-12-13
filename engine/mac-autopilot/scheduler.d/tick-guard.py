import errno
import fcntl
import os
from pathlib import Path
import resource
import sys
import traceback


def parent_pid(pid):
    try:
        return int(Path(f"/proc/{pid}/stat").read_text().rsplit(") ", 1)[1].split()[1])
    except (OSError, ValueError, IndexError):
        return 0


def old_tick_running(here):
    proc = Path("/proc")
    if not proc.is_dir():
        return False
    ancestors = set()
    pid = os.getpid()
    while pid and pid not in ancestors:
        ancestors.add(pid)
        pid = parent_pid(pid)
    root = Path(os.environ["MAC_AUTOPILOT_ROOT"]).resolve()
    live = os.path.abspath(Path(os.environ["MAC_AUTOPILOT_SUPERVISOR_DIR"]) / "autopi-live/scheduler.sh")
    expected = (here / "scheduler.sh").resolve()
    versions = here.parents[2] if here.parents[2].name == "engine-versions" else None
    supervisor_versions = (Path(os.environ["MAC_AUTOPILOT_SUPERVISOR_DIR"]) / "autopi-versions").resolve()
    for entry in proc.iterdir():
        if not entry.name.isdecimal() or int(entry.name) in ancestors:
            continue
        try:
            argv = (entry / "cmdline").read_bytes().split(b"\0")
            if len(argv) != 3 or argv[-1] or os.path.basename(argv[0]) != b"bash":
                continue
            cwd = Path(os.readlink(entry / "cwd"))
            script = os.path.abspath(cwd / os.fsdecode(argv[1]))
            resolved = Path(script).resolve()
            in_root = cwd == root or root in cwd.parents
            same_tree = (versions is not None and versions in resolved.parents or supervisor_versions in resolved.parents) and resolved.parts[-3:] == ("engine", "mac-autopilot", "scheduler.sh")
            if script == live or (in_root and (resolved == expected or same_tree)):
                return True
        except (OSError, ValueError):
            continue
    return False


def log_tick_exit(here, rc):
    if os.environ.get("AUTOPI_TICK_GUARD_STATION_CPU") != "true":
        return rc
    os.environ["AUTOPI_FULL_TICK_GUARDED"] = "true"
    os.execvp("bash", ["bash", str(here / "scheduler.sh"), "--tick-guard-skipped", str(rc)])


def main():
    here = Path(sys.argv[1]).resolve()
    runtime = Path(os.environ["MAC_AUTOPILOT_RUNTIME_DIR"])
    runtime.mkdir(parents=True, exist_ok=True)
    original = os.open(runtime / ".full-tick.lock", os.O_CREAT | os.O_WRONLY, 0o600)
    limit = resource.getrlimit(resource.RLIMIT_NOFILE)[0]
    minimum = 200 if limit == resource.RLIM_INFINITY or limit > 200 else 10 if limit > 10 else 3
    try:
        fd = fcntl.fcntl(original, fcntl.F_DUPFD, minimum)
    except OSError as error:
        if error.errno != errno.EMFILE or minimum <= 10:
            raise
        fd = fcntl.fcntl(original, fcntl.F_DUPFD, 10)
    os.close(original)
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as error:
        if error.errno in (errno.EACCES, errno.EAGAIN):
            return log_tick_exit(here, 75)
        raise
    version = runtime / ".full-tick-guard-version"
    try:
        prior = version.read_text().rstrip("\n")
    except FileNotFoundError:
        prior = ""
    if prior != str(here):
        if old_tick_running(here):
            return log_tick_exit(here, 75)
        version.write_text(f"{here}\n")
    os.set_inheritable(fd, True)
    os.environ["AUTOPI_FULL_TICK_GUARDED"] = "true"
    os.execvp("bash", ["bash", str(here / "scheduler.sh"), *sys.argv[2:]])


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception:
        traceback.print_exc()
        if os.environ.get("AUTOPI_TICK_GUARD_STATION_CPU") == "true":
            log_tick_exit(Path(sys.argv[1]).resolve(), 1)
        raise
