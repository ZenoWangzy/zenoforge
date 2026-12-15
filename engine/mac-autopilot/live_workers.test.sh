#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# live_workers.collect：只列 /proc 上还活着的 pipeline worker，owner 由单元名推断
python3 -I - "$script_dir" <<'PY'
import sys; sys.path.insert(0, sys.argv[1]); import live_workers as L
import os, subprocess, tempfile, time
hd = tempfile.mkdtemp(); os.makedirs(hd + "/.scratch/hotfix/wt")
os.chdir(hd + "/.scratch/hotfix/wt")
os.makedirs(hd + "/cg/u"); open(hd + "/cg/u/cgroup.procs", "w").write(str(os.getpid()))
assert L._under_hotfix("/u", hd + "/cg") and not L._under_hotfix("/nope", hd + "/cg")
# 进程已退出时，.scratch/hotfix/wt-<key 去掉 -rN> 目录存在也算热修
os.makedirs(hd + "/.scratch/hotfix/wt-adr-x"); os.makedirs(hd + "/.scratch/luna")
slice_fixture = hd + "/slice-1"; os.makedirs(slice_fixture + "/luna-adr-x-r2-9.scope")
os.environ["LUNA_WORKER_SLICE_DIR"] = slice_fixture
L._active_units = lambda pats: ["luna-adr-x-r2-9.scope"]; L._unit_props = lambda names: {}
assert L.collect([], [], "example", hd + "/.scratch/luna", "/nonexistent")["items"][0]["owner"] == "hotfix"
slice_fixture = hd + "/slice-2"; os.makedirs(slice_fixture + "/luna-zc-opt-4779-9.scope"); os.makedirs(slice_fixture + "/luna-hotfix-x-3.scope")
os.environ["LUNA_WORKER_SLICE_DIR"] = slice_fixture
L._active_units = lambda pats: ["example-release-batch-1.service", "opt-feeder.service"]
L._unit_props = lambda names: {}
r = L.collect([{"alive": True, "unit": "u1", "type": "repair", "elapsed_min": 2}, {"alive": False, "unit": "u2"}],
              [{"id": "u1", "issue": 5, "title": "T", "pr": 9}], "example", "/nonexistent", "/nonexistent")
got = sorted((i["owner"], i["task"][:2]) for i in r["items"])
assert len(r["items"]) == 4 and got == [("hotfix", "ho"), ("opt", "op"), ("pipeline", "T"), ("release", "发布")], got
# 流量与 token：流水线 worker 用 wt:<工作树目录去掉 wt-> 取值，没见过的 worker 为 None
slice_fixture = hd + "/slice-3"; os.makedirs(slice_fixture + "/luna-zc-opt-i9-5.scope")
os.environ["LUNA_WORKER_SLICE_DIR"] = slice_fixture
L._active_units = lambda pats: ["luna-zc-opt-i9-5.scope", "opt-i9.service", "opt-i8.service"]
L._unit_props = lambda names: {}
assert sorted(i["tip"].split(" · ")[0] for i in L.collect([], [], "example", "/nonexistent", "/nonexistent")["items"]) == ["i8", "opt-i9"]
slice_fixture = hd + "/slice-4"; os.makedirs(slice_fixture + "/luna-t-1.scope")
os.environ["LUNA_WORKER_SLICE_DIR"] = slice_fixture
L._active_units = lambda pats: ["luna-t-1.scope"]
r = L.collect([{"alive": True, "unit": "u1", "type": "repair", "workdir": "/h/autopilot-wt/wt-issue-1", "tokens": 5}], [], "example", "/nonexistent", "/nonexistent", "",
              {"wt:issue-1": {"rx": 7, "tx": 3}, "unit:luna-t-1.scope": {"rx": 1, "tx": 2}})
got = {i["owner"]: (i["tokens"], i["rx"], i["tx"]) for i in r["items"]}
assert got == {"pipeline": (5, 7, 3), "opt": (None, 1, 2)}, got
assert L.collect([{"alive": True, "unit": "u9"}], [], "example", "/nonexistent", "/nonexistent")["items"][0]["rx"] is None
# 实时 token：codex rollout 末尾累计、ZCode events 逐请求累加；没有来源时 None
import json
rd = tempfile.mkdtemp(); os.makedirs(rd + "/2026/10/30")
open(rd + "/2026/10/30/rollout-t-sess1.jsonl", "w").write('{"payload":{"cwd":"/w"}}\n' + "".join(json.dumps({"type": "event_msg", "payload": {"type": "token_count", "info": {"total_token_usage": {"input_tokens": i * 100, "output_tokens": i}}}}) + "\n" for i in (1, 2)))
p = L._rollout_for(rd, session_id="sess1")
assert L._tail_total(p) == 202 and L._tail_total(rd + "/nope") is None and L._rollout_for(rd, cwd="/w") == p and L._rollout_for(rd, cwd="/x") is None
assert L._worker_tokens({"session_id": "sess1", "token_usage_start": {"raw": 100}}, rd) == 102 and L._worker_tokens({"session_id": "zz"}, rd) is None
open(rd + "/ev.jsonl", "w").write('{"type":"x"}\n' + "".join('{"payload":{"type": "model_request_completed", "usage": {"inputTokens": 1, "totalTokens": %d}}}\n' % n for n in (5, 7)))
assert L._zc_total(rd + "/ev.jsonl") == 12 and L._zc_total(rd + "/none") is None
model_scratch = tempfile.mkdtemp(); model_luna = model_scratch + "/luna"; model_slice = model_scratch + "/slice"; model_sessions = model_scratch + "/sessions/2026/11/29"
os.makedirs(model_luna + "/task"); os.makedirs(model_luna + "/glm"); os.makedirs(model_luna + "/unknown")
os.makedirs(model_slice + "/luna-task-1.scope"); os.makedirs(model_slice + "/luna-zc-glm-2.scope"); os.makedirs(model_slice + "/luna-unknown-3.scope"); os.makedirs(model_sessions)
open(model_luna + "/task/backend", "w").write("luna\n")
open(model_luna + "/task/codex.pid", "w").write(str(os.getpid()))
open(model_luna + "/task/events.jsonl", "w").write(json.dumps({"type": "thread.started", "thread_id": "own-session"}) + "\n")
open(model_luna + "/glm/backend", "w").write("zc\n")
open(model_luna + "/glm/events.jsonl", "w").write(json.dumps({"type": "system", "subtype": "init", "model": "GLM-5.3"}) + "\n")
open(model_luna + "/unknown/codex.pid", "w").write(str(os.getpid()))
for sid, model in (("own-session", "gpt-6.1-terra"), ("other-session", "gpt-6-luna")):
    with open(model_sessions + "/rollout-test-" + sid + ".jsonl", "w") as f:
        f.write(json.dumps({"type": "session_meta", "payload": {"cwd": os.getcwd()}}) + "\n")
        f.write(json.dumps({"type": "turn_context", "payload": {"model": model}}) + "\n")
os.utime(model_sessions + "/rollout-test-own-session.jsonl", (time.time() - 1000, time.time() - 1000))
os.environ["LUNA_WORKER_SLICE_DIR"] = model_slice
L._active_units = lambda pats: ["example-release-batch-1.service"]
L._unit_props = lambda names: {}
workers = [{"alive": True, "unit": "u1", "model": "GLM-5.3"},
           {"alive": True, "unit": "u2", "session_id": "other-session"},
           {"alive": True, "unit": "u3"}, {"alive": True, "unit": "u4", "model": "claude-sonnet-5-5"}]
rows = L.collect(workers, [], "example", model_luna, "/nonexistent", codex_root=model_scratch + "/sessions")["items"]
assert [row["model"] for row in rows[:4]] == ["GLM-5.3", "gpt-6-luna", "", "claude-sonnet-5-5"], rows
assert next(row for row in rows if row.get("key") == "task")["model"] == "gpt-6.1-terra", rows
assert next(row for row in rows if row.get("key") == "glm")["model"] == "GLM-5.3", rows
assert next(row for row in rows if row.get("key") == "unknown")["model"] == "", rows
assert next(row for row in rows if row["owner"] == "release")["model"] == "", rows
# 步骤轨道按真实类型：repair 在第 3 步，supervise 单步
r = L.collect([{"alive": True, "unit": "a", "type": "repair"}, {"alive": True, "unit": "b", "type": "supervise"}], [], "example", "/nonexistent", "/nonexistent")
assert [(i["steps"][i["step"]], len(i["steps"])) for i in r["items"][:2]] == [("repair", 5), ("supervise", 1)], r["items"][:2]
slice_dir = tempfile.mkdtemp(); scratch = tempfile.mkdtemp(); luna_dir = scratch + "/luna"; slots = scratch + "/tmp/luna-slots"
os.makedirs(luna_dir); os.makedirs(slots)
repos = {"zen": ("example-owner/engine-fixture", "luna-issue-1537-101.scope"), "other": ("example-maintainer/other-repo", "zc-issue-77-202.scope")}
children = []
try:
    launcher = hd + "/launcher"; os.makedirs(launcher)
    subprocess.run(["git", "init", "-q", launcher], check=True)
    subprocess.run(["git", "-C", launcher, "remote", "add", "origin", "https://github.com/example-maintainer/launcher.git"], check=True)
    for key, (slug, scope) in repos.items():
        clone = hd + "/clone-" + key; os.makedirs(clone)
        subprocess.run(["git", "init", "-q", clone], check=True)
        subprocess.run(["git", "-C", clone, "remote", "add", "origin", "https://github.com/" + slug + ".git"], check=True)
        child = subprocess.Popen(["sleep", "30"], cwd=launcher); children.append(child)
        run_dir = os.path.join(luna_dir, "issue-1537" if key == "zen" else "issue-77"); os.makedirs(run_dir)
        open(run_dir + "/cwd", "w").write(clone)
        scope_dir = os.path.join(slice_dir, scope); os.makedirs(scope_dir)
        open(scope_dir + "/cgroup.procs", "w").write(str(child.pid))
    waiters = [("zen-wait", "normal", repos["zen"][0], int(time.time()) - 120),
               ("other-ahead", "hotfix", repos["other"][0], int(time.time()) - 60),
               ("low-wait", "low", repos["zen"][0], int(time.time()) - 180)]
    for key, priority, slug, ticket_time in waiters:
        clone = hd + "/wait-" + key; os.makedirs(clone)
        subprocess.run(["git", "init", "-q", clone], check=True)
        subprocess.run(["git", "-C", clone, "remote", "add", "origin", "https://github.com/" + slug + ".git"], check=True)
        child = subprocess.Popen(["sleep", "30"], cwd=launcher); children.append(child)
        run_dir = os.path.join(luna_dir, key); os.makedirs(run_dir)
        open(run_dir + "/cwd", "w").write(clone)
        open(run_dir + "/wrapper.pid", "w").write(str(child.pid))
        open(run_dir + "/gate-wait", "w").write(str(ticket_time))
        open(os.path.join(slots, f"wait-{priority}-{child.pid}"), "w").write(str(ticket_time))
    os.environ["LUNA_WORKER_SLICE_DIR"] = slice_dir
    os.environ["LUNA_SLOTS"] = slots
    os.environ["WORKER_SCRATCH_ROOT"] = scratch
    L._active_units = lambda pats: []
    uptime = float(open("/proc/uptime").read().split()[0])
    L._unit_props = lambda names: {name: {"Id": name, "ActiveEnterTimestampMonotonic": str(int((uptime - 300) * 1e6))} for name in names}
    rows = L.collect([], [], "example", luna_dir, "/nonexistent")["items"]
    actual = {(row.get("key"), row.get("repo"), row.get("waiting"), row.get("waiter_ahead")) for row in rows}
    assert ("issue-1537", "example-owner/engine-fixture", False, None) in actual, actual
    assert ("issue-77", "example-maintainer/other-repo", False, None) in actual, actual
    assert ("zen-wait", "example-owner/engine-fixture", True, "other-ahead") in actual, actual
    assert ("other-ahead", "example-maintainer/other-repo", True, None) in actual, actual
    assert ("low-wait", "example-owner/engine-fixture", True, "zen-wait") in actual, actual
    assert all(isinstance(row.get("started_epoch"), int) for row in rows), rows
    assert all(row["model"] == "" for row in rows), rows
finally:
    for child in children:
        child.terminate(); child.wait()

fixture = tempfile.mkdtemp()
os.environ["HOME"] = fixture
os.environ["ZF_REPO"] = "EXAMPLE-MAINTAINER/TARGET"
configured = os.path.join(fixture, "configured", "luna")
launcher = os.path.join(fixture, ".zenoforge", "scratch", "luna")
slice_dir = os.path.join(fixture, "slice")
sessions = os.path.join(fixture, "sessions", "2026", "11", "29")
slots = os.path.join(fixture, "slots")
for path in (configured, launcher, slice_dir, sessions, slots): os.makedirs(path)
for name in ("target", "engine"):
    repo = os.path.join(fixture, name)
    subprocess.run(["git", "init", "-q", repo], check=True)
    subprocess.run(["git", "-C", repo, "remote", "add", "origin", f"https://github.com/example-maintainer/{name}.git"], check=True)
for key in ("issue-2012", "issue-2013", "issue-2014", "issue-2015"):
    os.makedirs(os.path.join(slice_dir, f"luna-{key}-1.scope"))
for root, key, name, sid in ((launcher, "issue-2012", "engine", "launcher-session"),
                              (launcher, "issue-2013", "engine", "launcher-session"),
                              (configured, "issue-2013", "target", "configured-session")):
    run = os.path.join(root, key); os.makedirs(run)
    open(os.path.join(run, "cwd"), "w").write(os.path.join(fixture, name))
    open(os.path.join(run, "events.jsonl"), "w").write(json.dumps({"type": "thread.started", "thread_id": sid}) + "\n")
os.makedirs(os.path.join(configured, "issue-2014"))
os.makedirs(os.path.join(launcher, "issue-2015"))
os.makedirs(os.path.join(fixture, "state"))
open(os.path.join(launcher, "issue-2015", "cwd"), "w").write(os.path.join(fixture, "state"))
open(os.path.join(launcher, "issue-2012", "brief.md"), "w").write("# Engine task\nRefs #2012\n")
for sid, model in (("launcher-session", "launcher-model"), ("configured-session", "configured-model")):
    open(os.path.join(sessions, f"rollout-test-{sid}.jsonl"), "w").write(json.dumps({"type": "turn_context", "payload": {"model": model}}) + "\n")
waiter = os.path.join(configured, "issue-2012-r2"); os.makedirs(waiter)
open(os.path.join(waiter, "cwd"), "w").write(os.path.join(fixture, "engine"))
open(os.path.join(waiter, "wrapper.pid"), "w").write(str(os.getpid()))
open(os.path.join(waiter, "gate-wait"), "w").write(str(int(time.time())))
open(os.path.join(slots, f"wait-normal-{os.getpid()}"), "w").write(str(int(time.time())))
os.environ["LUNA_WORKER_SLICE_DIR"] = slice_dir
os.environ["LUNA_SLOTS"] = slots
L._active_units = lambda pats: []
L._unit_props = lambda names: {}
units = [{"issue": 2012, "title": "Target issue 2012", "pr": 22},
         {"issue": 2013, "title": "Target issue 2013", "pr": 23},
         {"issue": 2014, "title": "Target issue 2014", "pr": 24}]
rows = L.collect([], units, "example", configured, "/nonexistent", codex_root=os.path.join(fixture, "sessions"), engine_repo="example-maintainer/override")["items"]
by_key = {row["key"]: row for row in rows}
assert (by_key["issue-2012"]["repo"], by_key["issue-2012"]["model"], by_key["issue-2012"]["task"], by_key["issue-2012"]["pr"]) == ("example-maintainer/engine", "launcher-model", "Engine task", None), by_key
assert (by_key["issue-2013"]["repo"], by_key["issue-2013"]["model"], by_key["issue-2013"]["task"], by_key["issue-2013"]["pr"]) == ("example-maintainer/target", "configured-model", "Target issue 2013", 23), by_key
assert (by_key["issue-2014"]["repo"], by_key["issue-2014"]["task"], by_key["issue-2014"]["pr"]) == (None, "issue-2014", None), by_key
assert by_key["issue-2015"]["repo"] == "example-maintainer/override", by_key
assert (by_key["issue-2012-r2"]["task"], by_key["issue-2012-r2"]["pr"]) == ("issue-2012-r2", None), by_key
open(os.path.join(waiter, "cwd"), "w").write(os.path.join(fixture, "target"))
rows = L.collect([], units, "example", configured, "/nonexistent")["items"]
matched_waiter = next(row for row in rows if row.get("key") == "issue-2012-r2")
assert (matched_waiter["task"], matched_waiter["pr"]) == ("Target issue 2012", 22), matched_waiter
os.environ["ZF_ENGINE_REPO"] = "example-maintainer/env-engine"
os.environ["ZF_ENGINE_REPO_DIR"] = os.path.join(fixture, "engine")
os.environ["ZF_ENGINE_DIR"] = os.path.join(fixture, "target")
rows = L.collect([], units, "example", configured, "/nonexistent")["items"]
assert next(row for row in rows if row.get("key") == "issue-2015")["repo"] == "example-maintainer/env-engine", rows
os.environ.pop("ZF_ENGINE_REPO")
rows = L.collect([], units, "example", configured, "/nonexistent")["items"]
assert next(row for row in rows if row.get("key") == "issue-2015")["repo"] == "example-maintainer/engine", rows
os.environ.pop("ZF_ENGINE_REPO_DIR")
rows = L.collect([], units, "example", launcher, "/nonexistent")["items"]
by_key = {row["key"]: row for row in rows}
assert by_key["issue-2015"]["repo"] == "example-maintainer/target", by_key
assert by_key["issue-2014"]["repo"] is None, by_key

null_root = tempfile.mkdtemp(); os.makedirs(null_root + "/2026/11/30")
open(null_root + "/2026/11/30/rollout-null.jsonl", "w").write("null\n")
null_luna = tempfile.mkdtemp(); os.makedirs(null_luna + "/null-run")
open(null_luna + "/null-run/codex.pid", "w").write(str(os.getpid()))
null_slice = tempfile.mkdtemp(); os.makedirs(null_slice + "/luna-null-run-1.scope")
os.environ["LUNA_WORKER_SLICE_DIR"] = null_slice
L._active_units = lambda pats: ["luna-null-run-1.scope"]
L._unit_props = lambda names: {}
null_rows = L.collect([None], [None], "example", null_luna, "/nonexistent", codex_root=null_root)["items"]
assert len(null_rows) == 1 and null_rows[0]["key"] == "null-run", null_rows

L._unit_props = lambda names: {name: None for name in names}
try:
    L.collect([], [], "example", null_luna, "/nonexistent")
except Exception as exc:
    error = L.error_with_traceback(exc)
    assert "live_workers.py:" in error and "NoneType" in error, error
else:
    raise AssertionError("the forced live worker census error did not raise")
PY
echo "live_workers.test.sh: PASS"
