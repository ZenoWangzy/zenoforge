import os
import re


def state_dir(agent_home, repo=None):
    identity = (repo if repo is not None else os.environ.get("ZF_REPO") or os.environ.get("REPO") or "").lower()
    configured = os.environ.get("STATE_DIR") or ""
    scope = (os.environ.get("ZF_STATE_REPO_SCOPE") or "").lower()
    if configured and scope == identity:
        return configured
    root = configured if configured and not scope else os.path.join(agent_home, "state")
    if not identity or identity == "zenowangzy/zenoforge":
        return root
    if not re.fullmatch(r"[a-z0-9_.-]+/[a-z0-9_.-]+", identity):
        raise ValueError("invalid repository identity")
    return os.path.join(root, identity.replace("/", "__"))
