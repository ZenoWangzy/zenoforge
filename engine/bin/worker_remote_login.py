import shlex
import subprocess
import time
from pathlib import Path

LOGIN_PROMPT = "Reply with exactly: ok"
LOGIN_OK_SECONDS = 900
LOGIN_FAIL_SECONDS = 300


def run_probe(host, remote_call, connect_timeout_seconds):
    command = (f'd=$(mktemp -d) || exit 1; NODE_USE_ENV_PROXY=1 timeout 60 zcode --prompt {shlex.quote(LOGIN_PROMPT)} '
               f'--cwd "$d" --mode "${{ZC_MODE:-yolo}}" --output-format stream-json --no-color; rc=$?; rm -rf -- "$d"; exit $rc')
    try:
        result = remote_call(host, command, capture_output=True, text=True,
                             timeout=60 + connect_timeout_seconds() + 15)
    except (OSError, subprocess.SubprocessError) as error:
        return f"ssh:{type(error).__name__}"
    if result.returncode: return f"rc={result.returncode}"
    if '"turn.failed"' in result.stdout: return "turn.failed"
    return "ok" if '"turn.completed"' in result.stdout else "no turn.completed"


def cached_detail(cache):
    try:
        stamp, detail = cache.read_text().split(None, 1)
        lifetime = LOGIN_OK_SECONDS if detail.strip() == "ok" else LOGIN_FAIL_SECONDS
        return detail.strip() if time.time() - int(stamp) <= lifetime else None
    except (OSError, ValueError):
        return None


def probe(host, factory, scratch, run_login_probe):
    cache_root = Path(scratch) / "tmp" / "zc-login"
    if factory != "default": cache_root /= factory
    cache = cache_root / host
    detail = cached_detail(cache)
    if detail is None:
        detail = run_login_probe(host)
        cache.parent.mkdir(parents=True, exist_ok=True)
        cache.write_text(f"{int(time.time())} {detail}\n")
    return None if detail == "ok" else f"zcode login probe failed ({detail})"
