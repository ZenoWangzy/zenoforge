"""Admission must run one real codex call, not only codex login status (issue 2177)."""
import importlib.util
import pathlib

spec = importlib.util.spec_from_file_location("worker_remote", pathlib.Path(__file__).with_name("worker-remote.py"))
wr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wr)


class Result:
    def __init__(self, returncode, stderr=""):
        self.returncode, self.stdout, self.stderr = returncode, "", stderr


def fake_remote(exec_rc, exec_err=""):
    def call(host, command, **kwargs):
        if "codex login status" in command:
            return Result(0)
        if "codex exec" in command:
            return Result(exec_rc, exec_err)
        raise AssertionError(f"unexpected remote command: {command}")
    return call


def run_admission(exec_rc, exec_err=""):
    wr.remote_call = fake_remote(exec_rc, exec_err)
    return wr.probe_backend("worker-host", "luna")


reason = run_admission(1, "Failed to refresh token: error sending request for url (https://auth.openai.com/oauth/token)")
assert reason and "codex exec probe failed (rc=1)" in reason and "auth.openai.com" in reason, reason
assert run_admission(0) is None
print("worker_remote_admission_test: ok")
