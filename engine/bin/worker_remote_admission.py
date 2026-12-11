import os
import shlex
import subprocess
from pathlib import Path

import worker_remote_login

LUNA_PROBE_PROMPT = "Reply with exactly: ok"
BACKEND_CHECKS = {
    "luna": ("codex", 'PATH="$PATH:$HOME/.local/bin" codex login status'),
    "zc": ("zcode", "timeout 10 zcode --version"),
}


def validate_backend(backend):
    if backend not in BACKEND_CHECKS:
        raise ValueError("backend must be luna or zc")
    return backend


def probe_luna_exec(host, scope, remote_call, connect_timeout_seconds):
    scoped = (f"systemd-run --user --scope --quiet --unit={shlex.quote(scope)} -- "
              if scope else "")
    command = (f'd=$(mktemp -d) || exit 1; cd "$d" && PATH="$PATH:$HOME/.local/bin" {scoped}'
               f'timeout 60 codex exec {shlex.quote(LUNA_PROBE_PROMPT)}; rc=$?; rm -rf -- "$d"; exit $rc')
    try:
        result = remote_call(host, command, capture_output=True, text=True,
                             timeout=60 + connect_timeout_seconds() + 15)
    except (OSError, subprocess.SubprocessError) as error:
        return f"luna backend unusable: codex exec probe unavailable ({type(error).__name__})"
    if result.returncode:
        detail = result.stderr.decode(errors="replace") if isinstance(result.stderr, bytes) else result.stderr
        detail = "".join(f": {line[:200]}" for line in (detail or "").strip().splitlines()[-1:])
        return f"luna backend unusable: codex exec probe failed (rc={result.returncode}){detail}"
    return None


def probe_zc_login(host, remote_call, connect_timeout_seconds, factory_identity):
    scratch = Path(os.environ.get("WORKER_SCRATCH_ROOT", str(Path.home() / ".zenoforge/scratch")))
    return worker_remote_login.probe(
        host, factory_identity(), scratch,
        lambda target: worker_remote_login.run_probe(target, remote_call, connect_timeout_seconds))


def probe_backend(host, backend, scope, remote_call, connect_timeout_seconds, factory_identity):
    name, check = BACKEND_CHECKS[validate_backend(backend)]
    try:
        result = remote_call(host, f"{check} >/dev/null 2>&1", timeout=connect_timeout_seconds() + 15)
    except (OSError, subprocess.SubprocessError) as error:
        return f"{backend} backend check unavailable ({type(error).__name__})"
    if result.returncode == 0:
        if backend == "luna":
            return probe_luna_exec(host, scope, remote_call, connect_timeout_seconds)
        return probe_zc_login(host, remote_call, connect_timeout_seconds, factory_identity)
    if result.returncode == 127:
        return f"{backend} backend unusable: {name} not found on the remote host"
    return f"{backend} backend unusable: {check} returned rc={result.returncode}"


def record_stop_target(output, host, scope):
    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    (output / "remote.host").write_text(host + "\n")
    (output / "remote.scope").write_text(scope + "\n")


def clear_stop_target(output):
    for name in ("remote.host", "remote.scope"):
        try:
            (Path(output) / name).unlink()
        except FileNotFoundError:
            pass
