#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export PYTHONPATH="$here" PYTHONDONTWRITEBYTECODE=1
unset ZF_CDP_BROWSER_LEASE_METRICS_FILE

python3 - "$test_env_root/proof-browser-run-retention" <<'PY'
import fcntl
import json
import multiprocessing
import os
import subprocess
import sys
import threading
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch

import proof_browser_health as health
import proof_browser_run as recorder

root = Path(sys.argv[1])
root.mkdir()
now = datetime(2026, 12, 3, 12, tzinfo=timezone.utc)


class FrozenDatetime(datetime):
    @classmethod
    def now(cls, tz=None):
        return now.astimezone(tz)


def sample(stamp, wait=100, **fields):
    return {"completed_at": stamp, "lock_wait_ms": wait, "run_ms": 250, **fields}


rows = [
    sample("2026-11-26T11:59:59.999999Z"),
    sample("2026-11-26T12:00:00Z"),
    {"at": "2026-11-26T14:00:00+02:00", "lock_wait_ms": 200, "run_ms": 250},
    sample("2026-12-02T12:00:00Z", 300, exit_code=0),
    {"at": "2026-11-26T11:59:59Z", "lock_wait_ms": 200, "run_ms": 250},
    {"at": "2026-12-03T11:00:00", "lock_wait_ms": 1500, "run_ms": 250},
    sample("2026-12-03T11:30:00+00:00", 100, exit_code=0),
    sample("2026-12-03T11:40:00Z", 9000, exit_code=23),
    sample("2026-12-03T11:45:00Z", "invalid", exit_code=0),
    sample("2026-12-03T12:00:01Z", 9999, exit_code=0),
    sample("invalid timestamp"),
]
raw = [json.dumps(row) + "\n" for row in rows] + ["malformed row\n", "[]\n"]
runtime = root / "retained"
runtime.mkdir()
metrics = runtime / recorder.SAMPLES_FILE
metrics.write_text("".join(raw), encoding="utf-8")
proof = root / "retention-proof.json"
proof.write_text('{"source_sha":"fixture","features":[]}', encoding="utf-8")
with patch.object(recorder, "datetime", FrozenDatetime), patch.object(
    recorder.time, "monotonic_ns", return_value=1_000_000_000
):
    status = recorder.main([
        "--record", "--started-ns", "1000000000", "--json", str(proof),
        "--metrics-file", str(metrics), "--", sys.executable, "-c", "pass",
    ])
assert status == 0
retained = metrics.read_text(encoding="utf-8").splitlines(keepends=True)
assert retained[:-1] == [line for index, line in enumerate(raw) if index not in (0, 4)], retained
new_sample = json.loads(retained[-1])
assert new_sample["completed_at"] == "2026-12-03T12:00:00.000Z"

before = root / "before"
before.mkdir()
(before / recorder.SAMPLES_FILE).write_text("".join(raw) + retained[-1], encoding="utf-8")
before_counts = {}
after_counts = {}
before_health = health.collect(str(before), str(before), now - timedelta(hours=24), now, before_counts)
after_health = health.collect(str(runtime), str(runtime), now - timedelta(hours=24), now, after_counts)
assert after_health == before_health, (before_health, after_health)
assert after_counts == before_counts, (before_counts, after_counts)
assert after_health[health.LOCK_WAIT_P50] == 300
assert after_health[health.LOCK_WAIT_P90] == 1500
assert after_health[health.WAIT_OVER_THRESHOLD] == 25
assert after_health[health.FAILED_SAMPLE_COUNT] == 2
assert after_counts[health.LOCK_WAIT_P50] == 4
assert after_counts[health.FAILED_SAMPLE_COUNT] == 2
print("ok - seven-day retention preserves order, cutoff rows and the rolling-24-hour health view")

concurrent = root / "concurrent"
concurrent.mkdir()
concurrent_metrics = concurrent / recorder.SAMPLES_FILE
seed = [sample("2026-11-20T12:00:00Z", exit_code=61),
        sample("2026-12-03T11:00:00Z", exit_code=62)]
concurrent_metrics.write_text("".join(json.dumps(row) + "\n" for row in seed), encoding="utf-8")
for code in (31, 32):
    (concurrent / f"proof-{code}.json").write_text('{"features":[]}', encoding="utf-8")
context = multiprocessing.get_context("fork")
prune_ready = context.Event()
allow_replace = context.Event()
writer_waiting = context.Event()


def concurrent_recorder(code):
    real_replace = os.replace
    real_flock = fcntl.flock

    def replace(source, target):
        if code == 31 and Path(target) == concurrent_metrics:
            prune_ready.set()
            if not allow_replace.wait(15):
                raise TimeoutError("reader did not release the pruning recorder")
        return real_replace(source, target)

    def flock(descriptor, operation):
        if code == 32 and operation == fcntl.LOCK_EX:
            writer_waiting.set()
        return real_flock(descriptor, operation)

    with patch.object(recorder, "datetime", FrozenDatetime), patch.object(os, "replace", replace), patch.object(
        fcntl, "flock", flock
    ):
        raise SystemExit(recorder.main([
            "--record", "--started-ns", str(time.monotonic_ns()),
            "--json", str(concurrent / f"proof-{code}.json"),
            "--metrics-file", str(concurrent_metrics), "--", sys.executable,
            "-c", "import sys; sys.exit(int(sys.argv[1]))", str(code),
        ]))


observed = set()
reader_errors = []
reader_ready = threading.Event()
stop_reader = threading.Event()


def read_generation():
    content = concurrent_metrics.read_bytes()
    assert content.endswith(b"\n"), content
    generation = tuple(json.loads(line)["exit_code"] for line in content.splitlines())
    assert generation in {(61, 62), (61, 62, 31), (62, 31), (62, 31, 32)}, generation
    observed.add(generation)


def read_generations():
    try:
        while not stop_reader.is_set():
            read_generation()
            reader_ready.set()
            time.sleep(0.001)
    except BaseException as error:
        reader_errors.append(error)
        reader_ready.set()


first = context.Process(target=concurrent_recorder, args=(31,))
second = context.Process(target=concurrent_recorder, args=(32,))
reader = threading.Thread(target=read_generations)
first.start()
try:
    assert prune_ready.wait(10), "recorder did not reach atomic pruning"
    lock_inode = concurrent_metrics.with_name(concurrent_metrics.name + ".lock").stat().st_ino
    with concurrent_metrics.open("rb") as old_generation:
        second.start()
        assert writer_waiting.wait(10), "second recorder did not attempt the file lock"
        reader.start()
        assert reader_ready.wait(10), "reader did not observe a generation"
        allow_replace.set()
        first.join(10)
        second.join(10)
        assert first.exitcode == 31, first.exitcode
        assert second.exitcode == 32, second.exitcode
        assert [json.loads(line)["exit_code"] for line in old_generation] == [61, 62, 31]
    assert concurrent_metrics.with_name(concurrent_metrics.name + ".lock").stat().st_ino == lock_inode
    read_generation()
    result = [json.loads(line) for line in concurrent_metrics.read_bytes().splitlines()]
    assert [row["exit_code"] for row in result] == [62, 31, 32], result
    assert result[0] == seed[1]
    assert all(row["completed_at"] == "2026-12-03T12:00:00.000Z" for row in result[1:])
finally:
    allow_replace.set()
    stop_reader.set()
    if reader.ident is not None:
        reader.join(10)
    for process in (first, second):
        if process.pid is not None:
            if process.is_alive():
                process.kill()
            process.join(10)
assert not reader.is_alive(), "reader did not stop"
assert not reader_errors, reader_errors
assert (61, 62, 31) in observed and (62, 31, 32) in observed, observed
print("ok - concurrent recorders retain both samples and readers see complete generations")

commands = root / "commands"
commands.mkdir()
lease = commands / "lease"
lease.write_text(
    "#!/usr/bin/env python3\nimport os, sys, time\nassert sys.argv[1] == '--'\n"
    "time.sleep(0.05)\nos.execv(sys.argv[2], sys.argv[2:])\n",
    encoding="utf-8",
)
lease.chmod(0o700)
command_metrics = commands / "samples" / recorder.SAMPLES_FILE
command_metrics.parent.mkdir()
argument_value = "proof-private-argument-fixture"
environment_value = "proof-private-environment-fixture"
fake_command = (
    "import json, sys, time; time.sleep(0.05); "
    "json.dump({'source_sha':'fixture','features':[]}, open(sys.argv[1], 'w')) "
    "if sys.argv[3] == 'valid' else None; sys.exit(int(sys.argv[2]))"
)
for name, exit_code, valid in (("pass", 0, True), ("fail", 23, True),
                               ("malformed-pass", 0, False), ("malformed-fail", 23, False)):
    proof_path = commands / f"{name}.json"
    malformed = b'{"source_sha":'
    if not valid:
        proof_path.write_bytes(malformed)
    with command_metrics.open("a", encoding="utf-8") as output:
        output.write(json.dumps(sample("1980-01-01T00:00:00Z", exit_code=99)) + "\n")
    result = subprocess.run([
        sys.executable, recorder.__file__, "--json", str(proof_path),
        "--metrics-file", str(command_metrics), "--lease-script", str(lease), "--",
        sys.executable, "-c", fake_command, str(proof_path), str(exit_code),
        "valid" if valid else "malformed", argument_value,
    ], check=False, capture_output=True, text=True,
        env={**os.environ, "PROOF_COMMAND_ENV": environment_value})
    assert result.returncode == exit_code, (name, result.returncode, result.stderr)
    records = [json.loads(line) for line in command_metrics.read_bytes().splitlines()]
    recorded = records[-1]
    assert recorded["exit_code"] == exit_code
    assert recorded["lock_wait_ms"] >= 40, recorded
    assert recorded["run_ms"] >= 40, recorded
    assert recorded["completed_at"].endswith("Z"), recorded
    assert all(row["exit_code"] != 99 for row in records), records
    if valid:
        proof_data = json.loads(proof_path.read_bytes())
        assert proof_data["source_sha"] == "fixture" and proof_data["features"] == []
        assert all(proof_data[field] == recorded[field] for field in ("lock_wait_ms", "run_ms", "exit_code"))
    else:
        assert proof_path.read_bytes() == malformed
        assert "proof metrics JSON update failed:" in result.stderr
assert len(records) == 4, records
assert all(set(row) == {"completed_at", "lock_wait_ms", "run_ms", "exit_code"} for row in records)
metrics_text = command_metrics.read_text(encoding="utf-8")
assert argument_value not in metrics_text and environment_value not in metrics_text
print("ok - proof commands preserve exit codes, timing and malformed JSON without logging arguments or environment")
PY
