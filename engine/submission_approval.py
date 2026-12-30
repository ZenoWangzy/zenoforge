import hashlib
import json
import re
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "duplicate field")
    return obj


def digest(value):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value)


def read_object(home, key):
    require(digest(key), "invalid evidence digest")
    path = Path(home, "delivery-evidence", "objects", key)
    require(path.is_file() and not path.is_symlink(), "missing original evidence")
    raw = path.read_bytes()
    require(hashlib.sha256(raw).hexdigest() == key, "evidence changed")
    return json.loads(raw, object_pairs_hook=unique)


def verify_submission(kind, role, request, main, root, home, *, merged_at=None):
    def git(*args):
        return subprocess.check_output(["git", "--no-replace-objects", "-C", root, *args])

    path = f".zenoforge/evidence/{kind}/{request['issue']}/{request['episode']}.json"
    require(git("ls-tree", main, "--", path).startswith(b"100644 blob "), "missing approval on main")
    receipt = json.loads(git("show", f"{main}:{path}"), object_pairs_hook=unique)
    base = receipt["base"]
    require(re.fullmatch("[0-9a-f]{40}", base), "invalid reviewed base")
    git("merge-base", "--is-ancestor", base, main)
    require(git("diff", "--no-renames", "--name-only", "-z", base, main) == path.encode() + b"\0",
            "refresh the request against current main")
    keys = {"version", "repo", "issue", "episode", "model"}
    require(all(type(receipt[k]) is type(request[k]) and receipt[k] == request[k] for k in keys),
            "wrong approval scope")
    identities = [receipt[k + "_sha256"] for k in ("requester", role, "approver")]
    require(all(map(digest, identities)) and len(set(identities)) == 3, "independent approval required")
    expires = datetime.strptime(receipt["expires_at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    require((merged_at.timestamp() if merged_at else time.time()) < expires.timestamp(), "approval expired")
    require(read_object(home, receipt["request_sha256"]) == dict(request, base=base), "request changed")
    result = read_object(home, receipt["result_sha256"])
    return receipt, result
