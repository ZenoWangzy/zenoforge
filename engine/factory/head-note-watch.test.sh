#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
root="$test_env_root/head-note-watch"
scratch="$root/scratch"
state="$root/state"
reports="$state/work/reports"
fakebin="$root/bin"
worker="$scratch/luna/live-worker"
mkdir -p "$reports" "$fakebin" "$worker" "$scratch/factory"
cat > "$fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 3
SH
chmod +x "$fakebin/systemctl"
export HOME="$root/home" WORKER_SCRATCH_ROOT="$scratch" ZF_STATE_HOME="$state"
export ZF_HEAD_NOTE_REPORTS_DIR="$reports" PATH="$fakebin:$PATH"
mkdir -p "$HOME"
printf '%s\n' "$$" > "$worker/worker.pid"
printf '%s\n' 'worker progress' > "$reports/live-worker.md"

head_line="$("$engine/bin/zf-head-note" live-worker 'finish the current step')"
[[ "$head_line" == '> head '*"Z：finish the current step" ]] || {
  printf 'zf-head-note did not add the required UTC head prefix: %s\n' "$head_line" >&2
  exit 1
}
grep -Fqx -- "$head_line" "$reports/live-worker.md"

printf '%s\n' 'replacement report' > "$reports/live-worker.md"
watch_output="$(bash "$engine/factory/watch.sh" --once)"
grep -Fqx -- "$head_line" "$reports/live-worker.md"
[[ "$watch_output" == *' HEAD-WATCH-ONCE completed'* ]]
[[ "$watch_output" == *'HEAD-NOTE-RESTORED worker=live-worker'* ]]
[[ "$watch_output" != *'HEAD-NOTE-UNREAD worker=live-worker'* ]]
jq -c '.sent_at_epoch = 1' "$worker/head-notes.jsonl" > "$worker/head-notes.next"
mv -- "$worker/head-notes.next" "$worker/head-notes.jsonl"
printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"已读 12:32Z"}}' > "$worker/events.jsonl"
aged_watch_output="$(bash "$engine/factory/watch.sh" --once)"
[[ "$aged_watch_output" == *'HEAD-NOTE-UNREAD worker=live-worker'*'停掉并用新任务书重派'* ]]
watch_repeat="$(bash "$engine/factory/watch.sh" --once)"
[[ "$watch_repeat" != *'HEAD-NOTE-UNREAD worker=live-worker'* ]]
source "$engine/lib.d/head-notes.sh"
head_notes_sync_worker "$worker" live-worker "$reports" "$(date +%s)" TEST
exec 8>>"$worker/head-notes.lock"
flock -n 8 || { printf 'head-note watcher kept its worker lock after sync\n' >&2; exit 1; }
flock -u 8
exec 8>&-
if ZF_HEAD_NOTE_REPORTS_DIR=relative head_notes_report_dir > "$root/relative.out" 2>&1; then
  printf 'head-note helper accepted a relative report directory\n' >&2
  exit 1
fi
grep -Fq 'absolute' "$root/relative.out"
if HOME=relative ZF_HEAD_NOTE_REPORTS_DIR= ZF_FACTORY_STATE_ROOT= ZF_STATE_HOME= head_notes_report_dir > "$root/relative-home.out" 2>&1; then
  printf 'head-note helper returned a relative default report directory\n' >&2
  exit 1
fi
grep -Fq 'absolute' "$root/relative-home.out"
default_root="$root/default-factory"
default_reports="$(ZF_FACTORY_CONFIGURED=0 ZF_FACTORY_STATE_ROOT="$default_root" ZF_STATE_HOME= ZF_HEAD_NOTE_REPORTS_DIR= head_notes_report_dir)"
[[ "$default_reports" == "$default_root/state/work/reports" ]]

body_worker="$scratch/luna/body-worker"
mkdir -p "$body_worker"
printf '%s\n' "$$" > "$body_worker/worker.pid"
body='continue the approved release check'
"$engine/bin/zf-head-note" body-worker "$body" >/dev/null
jq -c '.sent_at_epoch = 1' "$body_worker/head-notes.jsonl" > "$body_worker/head-notes.next"
mv -- "$body_worker/head-notes.next" "$body_worker/head-notes.jsonl"
printf '%s\n' "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"$body\"}}" > "$body_worker/events.jsonl"
body_watch_output="$(bash "$engine/factory/watch.sh" --once)"
[[ "$body_watch_output" != *'HEAD-NOTE-UNREAD worker=body-worker'* ]]

old_body_worker="$scratch/luna/old-body-worker"
mkdir -p "$old_body_worker"
printf '%s\n' "$$" > "$old_body_worker/worker.pid"
old_body='reopen the resolved issue'
printf '%s\n' "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"$old_body\"}}" > "$old_body_worker/events.jsonl"
"$engine/bin/zf-head-note" old-body-worker "$old_body" >/dev/null
jq -c '.sent_at_epoch = 1' "$old_body_worker/head-notes.jsonl" > "$old_body_worker/head-notes.next"
mv -- "$old_body_worker/head-notes.next" "$old_body_worker/head-notes.jsonl"
old_body_watch_output="$(bash "$engine/factory/watch.sh" --once)"
[[ "$old_body_watch_output" == *'HEAD-NOTE-UNREAD worker=old-body-worker'*'停掉并用新任务书重派'* ]]

rotated_worker="$scratch/luna/rotated-worker"
mkdir -p "$rotated_worker"
printf '%s\n' "$$" > "$rotated_worker/worker.pid"
rotated_body='continue after a fresh session'
printf '%s\n' "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"$rotated_body\"}}" > "$rotated_worker/events.jsonl"
"$engine/bin/zf-head-note" rotated-worker "$rotated_body" >/dev/null
jq -c '.sent_at_epoch = 1' "$rotated_worker/head-notes.jsonl" > "$rotated_worker/head-notes.next"
mv -- "$rotated_worker/head-notes.next" "$rotated_worker/head-notes.jsonl"
mv -- "$rotated_worker/events.jsonl" "$rotated_worker/events.previous"
printf '%s\n' "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"$rotated_body\"}}" > "$rotated_worker/events.jsonl"
rotated_watch_output="$(bash "$engine/factory/watch.sh" --once)"
[[ "$rotated_watch_output" != *'HEAD-NOTE-UNREAD worker=rotated-worker'* ]]

truncated_worker="$scratch/luna/truncated-worker"
mkdir -p "$truncated_worker"
printf '%s\n' "$$" > "$truncated_worker/worker.pid"
truncated_body='continue after remote retry'
for i in $(seq 1 4); do
  printf '%s\n' "{\"type\":\"item.completed\",\"item\":{\"type\":\"tool_call\",\"text\":\"previous event $i\"}}" >> "$truncated_worker/events.jsonl"
done
"$engine/bin/zf-head-note" truncated-worker "$truncated_body" >/dev/null
jq -c '.sent_at_epoch = 1' "$truncated_worker/head-notes.jsonl" > "$truncated_worker/head-notes.next"
mv -- "$truncated_worker/head-notes.next" "$truncated_worker/head-notes.jsonl"
python3 - "$engine/bin/worker-remote.py" "$truncated_worker" "$truncated_body" <<'PY'
import importlib.util
import io
import os
from pathlib import Path
import sys
import tarfile
from types import SimpleNamespace

script = Path(sys.argv[1])
worker = Path(sys.argv[2])
body = sys.argv[3]
sys.path.insert(0, str(script.parent))
spec = importlib.util.spec_from_file_location("worker_remote_under_test", script)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

def archive(entries):
    stream = io.BytesIO()
    with tarfile.open(fileobj=stream, mode="w") as output:
        for name, data in entries:
            info = tarfile.TarInfo(name)
            info.size = len(data)
            output.addfile(info, io.BytesIO(data))
    return stream.getvalue()

fresh = (f'{{"type":"item.completed","item":{{"type":"agent_message","text":"{body}"}}}}\n').encode()
more = b"".join(f'{{"type":"item.completed","item":{{"type":"tool_call","text":"fresh event {index}"}}}}\n'.encode() for index in range(8))
old_size = (worker / "events.jsonl").stat().st_size
responses = [
    archive([("events.size", str(len(fresh)).encode()), ("events.reset", b"1"), ("events.delta", fresh)]),
    archive([("events.size", str(len(fresh) + len(more)).encode()), ("events.delta", more)]),
]
module.remote_call = lambda *args, **kwargs: SimpleNamespace(returncode=0, stdout=responses.pop(0), stderr=b"")
offsets = (old_size, 0)
first = module.sync_remote("fake-host", "sync-script", str(worker), str(worker), offsets)
second = module.sync_remote("fake-host", "sync-script", str(worker), str(worker), first)
if second != (len(fresh) + len(more), 0) or (worker / "events.jsonl").stat().st_size <= old_size:
    raise SystemExit("remote retry fixture did not regrow events.jsonl")
PY
truncated_watch_output="$(bash "$engine/factory/watch.sh" --once)"
[[ "$truncated_watch_output" != *'HEAD-NOTE-UNREAD worker=truncated-worker'* ]]

stopped="$scratch/luna/stopped-worker"
mkdir -p "$stopped"
printf '%s\n' 99999999 > "$stopped/worker.pid"
if "$engine/bin/zf-head-note" stopped-worker 'do not write this note' > "$root/stopped.out" 2>&1; then
  printf 'zf-head-note accepted a stopped worker\n' >&2
  exit 1
fi
grep -Fq '工人未运行' "$root/stopped.out"
grep -Fq '新任务书重派' "$root/stopped.out"
[[ ! -e "$reports/stopped-worker.md" ]]

factory_state="$state/configured-factory"
factory_scratch="$factory_state/hosts/test-host/scratch"
factory_reports="$factory_state/work/reports"
factory_worker="$factory_scratch/luna/factory-worker"
mkdir -p "$factory_worker" "$factory_reports"
printf '%s\n' "$$" > "$factory_worker/worker.pid"
printf '%s\n' '{"schema_version":1,"factories":[{"name":"alpha","target_repository":"ZenoWangzy/zenoforge","issue_tracker":{"provider":"github","repository":"ZenoWangzy/zenoforge"},"engine_selector":"stable","state_root":"'"$factory_state"'","control_record":"'"$factory_state"'/PAUSE"}]}' > "$root/factories.json"
factory_line="$(ZF_FACTORY_NAME=alpha ZF_FACTORY_CONFIG_FILE="$root/factories.json" ZF_HOST_ID=test-host ZF_REPO=ZenoWangzy/zenoforge \
  WORKER_SCRATCH_ROOT= ZF_HEAD_NOTE_REPORTS_DIR= "$engine/bin/zf-head-note" factory-worker 'use configured factory paths')"
[[ "$factory_line" == '> head '*"Z：use configured factory paths" ]]
grep -Fqx -- "$factory_line" "$factory_reports/factory-worker.md"

cap_worker="$scratch/luna/cap-worker"
mkdir -p "$cap_worker"
printf '%s\n' "$$" > "$cap_worker/worker.pid"
for i in $(seq 1 256); do
  cap_record="{\"line\":\"bounded note $i\"}"
  head_notes_append_ledger "$cap_worker" "$cap_record"
done
if head_notes_append_ledger "$cap_worker" '{"line":"overflow note"}' > "$root/full.out" 2>&1; then
  printf 'head-note ledger accepted more than 256 records\n' >&2
  exit 1
fi
grep -Fq '新任务书重派' "$root/full.out"
[[ $(wc -l < "$cap_worker/head-notes.jsonl") -eq 256 ]]
[[ $(jq -r '.line' < "$cap_worker/head-notes.jsonl" | head -n 1) == 'bounded note 1' ]]
[[ $(jq -r '.line' < "$cap_worker/head-notes.jsonl" | tail -n 1) == 'bounded note 256' ]]
printf 'head-note-watch.test.sh: PASS\n'
