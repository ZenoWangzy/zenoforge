import json
import os
import subprocess
from pathlib import Path


def snapshot():
    engine_dir = Path(os.environ.get("ZF_ENGINE_DIR") or Path(__file__).resolve().parents[1])
    repo_dir = Path(os.environ.get("ZF_REPO_DIR") or engine_dir.parent)
    environment = os.environ.copy()
    environment["ZF_ENGINE_DIR"] = str(engine_dir)
    environment["ZF_REPO_DIR"] = str(repo_dir)
    script = (
        'source "$ZF_ENGINE_DIR/config.sh"; '
        'REPO_DIR="$ZF_REPO_DIR"; '
        'source "$ZF_ENGINE_DIR/lib.d/transport.sh"; '
        'coord_source_if_enabled; '
        'coord_observer_snapshot_json'
    )
    unknown = {
        "enabled": True,
        "status_readable": False,
        "claims_readable": False,
        "claims": [],
        "peers": [{"host": "unknown", "state": "unreadable", "claims": []}],
    }
    try:
        result = subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=45, env=environment
        )
        value = json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
        return unknown
    if result.returncode != 0 or not isinstance(value, dict):
        return unknown
    if not isinstance(value.get("enabled"), bool):
        return unknown
    if not isinstance(value.get("claims"), list) or not isinstance(value.get("peers"), list):
        return unknown
    if not isinstance(value.get("status_readable"), bool) or not isinstance(value.get("claims_readable"), bool):
        return unknown
    return value


def print_summary(value):
    if value.get("enabled") is not True:
        return
    peers = value.get("peers") or []
    if not peers and not value.get("claims") and value.get("status_readable") is True and value.get("claims_readable") is True:
        return
    print("coordination peers: " + (", ".join(f'{peer["host"]}={peer["state"]}' for peer in peers) or "none"))
    if value.get("claims_readable") is not True:
        print("coordination claims: unreadable")
