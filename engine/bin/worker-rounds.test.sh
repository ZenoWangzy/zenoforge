#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
fixture="$test_env_root/worker-rounds"
mkdir -p "$fixture/bin" "$fixture/worktree" "$fixture/scratch/luna" "$fixture/scratch/tmp"
cp "$script_dir/worker" "$script_dir/worker-brief.sh" "$fixture/bin/"
ln -s "$script_dir/../mac-autopilot" "$fixture/mac-autopilot"
cp "$script_dir/../config.sh" "$fixture/config.sh"
mkdir -p "$fixture/lib.d"
cp "$script_dir/../lib.d/model-policy.sh" "$script_dir/../lib.d/model-routing.sh" \
  "$script_dir/../lib.d/model-policy-restrictions.sh" "$fixture/lib.d/"
jq '.forbidden |= map(select(. != "terra")) | del(.allow_roles.terra)' "$script_dir/../model-policy.default.json" > "$fixture/model-policy.default.json"
cat > "$fixture/bin/worker-remote.py" <<'PY'
print('local')
PY
cat > "$fixture/bin/luna" <<'BACKEND'
#!/usr/bin/env bash
set -euo pipefail
out="$WORKER_SCRATCH_ROOT/luna/$1"
printf '%s\n' "$CODEX_MODEL" > "$out/model"
printf '%s\n' "$$" > "$out/codex.pid"
printf '%s\n' 'done' > "$out/last.md"
printf '%s\n' '0' > "$out/rc"
BACKEND
chmod +x "$fixture/bin/luna"
git -C "$fixture/worktree" init -q
git -C "$fixture/worktree" remote add origin https://github.com/ZenoWangzy/zenoforge.git
git -C "$fixture/worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
printf '%s\n' 'Inspect the worktree.' > "$fixture/prompt.md"

run_worker() {
  local key=$1 expected=$2
  env AGENT_HOME="$fixture/agent-home" WORKER_SCRATCH_ROOT="$fixture/scratch" WORKER_BACKEND=luna CODEX_MODEL=gpt-6-luna \
    ZF_WORKER_HOST=local WORKER_STALL_SECONDS=8 WORKER_HEALTH_INTERVAL_SECONDS=0.05 \
    bash "$fixture/bin/worker" "$key" "$fixture/worktree" "$fixture/prompt.md"
  [[ $(cat "$fixture/scratch/luna/$key/model") == "$expected" ]] || {
    printf 'wrong model for %s\n' "$key" >&2
    exit 1
  }
}

cat > "$fixture/scratch/luna/rounds.log" <<'ROUNDS'
2026-11-01T00:00:00Z zf-issue-n2 gpt-6-luna rc=1
2026-11-01T01:00:00Z review-2 gpt-6-luna rc=1
ROUNDS
run_worker retro1129-gates-r2 gpt-6-luna
run_worker zf-issue-n2 gpt-6-luna
run_worker review-2 gpt-6-luna
cat > "$fixture/scratch/luna/rounds.log" <<'ROUNDS'
2026-11-01T00:00:00Z zf-issue-n2046-r1 gpt-6-luna rc=1
2026-11-01T01:00:00Z zf-issue-n2046-r2 gpt-6-luna rc=75
2026-11-01T02:00:00Z zf-issue-n20460-r1 gpt-6-luna rc=1
ROUNDS
run_worker zf-issue-n2046-r3 gpt-6.1-terra
cat > "$fixture/scratch/luna/rounds.log" <<'ROUNDS'
2026-11-01T00:00:00Z zf-issue-n2046-r1 gpt-6-luna rc=1
2026-11-01T01:00:00Z zf-issue-n2046-r2 gpt-6-luna rc=0
2026-11-01T02:00:00Z zf-issue-n20460-r1 gpt-6-luna rc=1
ROUNDS
run_worker zf-issue-n2046-r4 gpt-6-luna
cat > "$fixture/scratch/luna/rounds.log" <<'ROUNDS'
2026-11-01T00:00:00Z zf-issue-n1449 gpt-6-luna rc=143
2026-11-01T01:00:00Z zf-issue-n1449-r1 gpt-6-luna rc=1
ROUNDS
run_worker zf-issue-n1449-r3 gpt-6-luna
cat > "$fixture/scratch/luna/rounds.log" <<'ROUNDS'
2026-11-01T00:00:00Z example-issue-n2046-r1 gpt-6-luna rc=1
2026-11-01T01:00:00Z example-issue-n2046-r2 gpt-6-luna rc=1
ROUNDS
run_worker zf-issue-n2046-r5 gpt-6-luna
run_worker example-issue-n2046-r3 gpt-6.1-terra
cat > "$fixture/scratch/luna/rounds.log" <<'ROUNDS'
2026-10-27T00:00:00Z go1-3861 gpt-6-luna rc=1
2026-10-27T01:00:00Z review-3861 gpt-6-luna rc=75
2026-10-27T02:00:00Z go1-13861 gpt-6-luna rc=1
ROUNDS
run_worker legacy-issue-n3861-r1 gpt-6-luna
run_worker go3-3861 gpt-6.1-terra
run_worker review-3861 gpt-6.1-terra
