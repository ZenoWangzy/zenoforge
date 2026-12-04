#!/usr/bin/env python3
import argparse
from collections import Counter, defaultdict
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile


LINE = re.compile(r"^\s*(\d+)\s+(\d+\.\d+)\s+(.*)$")
START = re.compile(r"^(clone3?|fork|vfork|wait4|waitid)\(")
RESUMED = re.compile(r"^<\.\.\. (clone3?|fork|vfork|wait4|waitid) resumed>")
RESULT = re.compile(r"\)\s+=\s+(\d+)(?:\s|$)")
EXIT = re.compile(r"^\+\+\+ (?:exited with (\d+)|killed by (SIG[A-Z0-9]+))")


def trace_events(path):
    pending = {}
    events = []
    for line in path.read_text(errors="replace").splitlines():
        match = LINE.match(line)
        if not match:
            continue
        pid, stamp, call = match.groups()
        exit_match = EXIT.match(call)
        if exit_match:
            events.append((float(stamp), "exit", int(pid), exit_match.group(1), exit_match.group(2)))
            continue
        start_match = START.match(call)
        if start_match:
            syscall = start_match.group(1)
            started = stamp
            if "<unfinished ...>" in call:
                pending[pid] = (stamp, call)
                continue
        elif RESUMED.match(call) and pid in pending:
            syscall = RESUMED.match(call).group(1)
            started, first = pending.pop(pid)
            call = first + call
        else:
            continue
        result = RESULT.search(call)
        if result and syscall in ("clone", "clone3", "fork", "vfork"):
            events.append((float(started), "fork", int(pid), int(result.group(1)), "CLONE_THREAD" in call))
        elif result and syscall == "wait4" and int(result.group(1)) > 0:
            events.append((float(stamp), "wait", int(pid), int(result.group(1)), None))
        elif result and syscall == "waitid":
            child = re.search(r"si_pid=(\d+)", call)
            if child and int(child.group(1)) > 0:
                events.append((float(stamp), "wait", int(pid), int(child.group(1)), None))
    return events


def census(trace, markers, root_pid=None):
    events = trace_events(trace)
    root_exit = next((event[0] for event in events if event[1] == "exit" and event[2] == root_pid), None)
    for line in markers.read_text().splitlines():
        fields = line.split("\t")
        if len(fields) == 5:
            stamp, pid, kind, phase, cpu = fields
            if kind in ("start", "end", "detach"):
                events.append((float(stamp), kind, int(pid), phase, cpu))
    if root_exit is not None:
        events = [event for event in events if event[0] <= root_exit]
    events.sort(key=lambda event: (event[0], event[1] == "fork"))
    parents, inherited = {}, {}
    active = defaultdict(list)
    outstanding = defaultdict(dict)
    excluded = set()
    counts = Counter()
    cpus = defaultdict(float)
    unknown_cpu = set()
    phases = set()
    for _, kind, pid, value, detail in events:
        if kind == "start":
            active[pid].append(value)
            phases.add(value)
        elif kind == "end":
            phases.add(value)
            if value in outstanding[pid].values():
                unknown_cpu.add(value)
            if active[pid] and active[pid][-1] == value:
                active[pid].pop()
            try:
                cpus[value] += float(detail)
            except ValueError:
                unknown_cpu.add(value)
        elif kind == "detach":
            excluded.add(pid)
        elif kind == "wait":
            if value in outstanding[pid]:
                origin = outstanding[pid].pop(value)
                current = active[pid][-1] if active[pid] else None
                if value in excluded and current:
                    unknown_cpu.add(current)
                if origin != current:
                    if origin:
                        unknown_cpu.add(origin)
                    if current:
                        unknown_cpu.add(current)
        elif kind == "fork":
            child = value
            parents[child] = pid
            if pid in excluded:
                excluded.add(child)
                continue
            owner = pid
            phase = active[pid][-1] if active[pid] else inherited.get(pid)
            while owner and phase is None:
                if active[owner]:
                    phase = active[owner][-1]
                    break
                owner = parents.get(owner)
            inherited[child] = phase
            if not detail:
                counts[phase or "unattributed"] += 1
                outstanding[pid][child] = phase
    for stack in active.values():
        unknown_cpu.update(stack)
    phases.update(counts)
    rows = []
    for phase in sorted(phases, key=lambda name: (-counts[name], name)):
        cpu = "unknown" if phase == "unattributed" or phase in unknown_cpu else f"{cpus[phase]:.3f}s"
        waited = f"/waited_cpu={cpus[phase]:.3f}s" if phase != "unattributed" and phase in unknown_cpu else ""
        rows.append(f"{phase}:forks={counts[phase]}/cpu={cpu}{waited}")
    return ",".join(rows) if rows else "none"


def trace_command(command, trace, markers, root_file):
    env = os.environ.copy()
    env["AUTOPI_FORK_CENSUS_MARKERS"] = str(markers)
    script = 'printf "%s\\n" "$BASHPID" > "$1"; shift; exec "$@"'
    args = ["strace", "-f", "-ttt", "-q", "-I", "1", "-e", "trace=clone,clone3,fork,vfork,wait4,waitid", "-o", str(trace), "bash", "-c", script, "_", str(root_file), *command]
    process = subprocess.Popen(args, env=env)
    root_pid = None
    while True:
        try:
            return process.wait(timeout=0.1), root_pid
        except subprocess.TimeoutExpired:
            if root_pid is None and root_file.exists():
                try:
                    root_pid = int(root_file.read_text())
                except ValueError:
                    continue
            if root_pid is not None and not Path(f"/proc/{root_pid}").exists():
                try:
                    process.send_signal(signal.SIGINT)
                except ProcessLookupError:
                    pass
                process.wait()
                for _, kind, pid, code, sig in trace_events(trace):
                    if kind == "exit" and pid == root_pid:
                        return (int(code) if code is not None else 128 + signal.Signals[sig].value), root_pid
                return 125, root_pid


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--record", required=True)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("a scheduler command is required after --")
    with tempfile.TemporaryDirectory(prefix="scheduler-fork-census-") as tmp:
        trace = Path(tmp) / "trace"
        markers = Path(tmp) / "phases"
        markers.touch()
        try:
            rc, root_pid = trace_command(command, trace, markers, Path(tmp) / "root-pid")
        except FileNotFoundError:
            parser.error("strace is required for the fork census")
        summary = census(trace, markers, root_pid) if trace.exists() else "none"
        stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        record = f"[{stamp}] tick-fork-census rc={rc} phases={summary}\n"
        with open(args.record, "a", encoding="utf-8") as output:
            output.write(record)
        print(record, end="")
        return rc if rc >= 0 else 128 - rc


if __name__ == "__main__":
    raise SystemExit(main())
