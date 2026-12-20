#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
# Founder policy zenoforge_no_sandbox_speed_first_2026_11_28: workers run on the host, not inside an isolation wrapper.
bin=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
fail() { echo "FAIL: $*" >&2; exit 1; }
test_root=$(mktemp -d)
cleanup() { rm -rf -- "$test_root" "$test_env_root"; }
trap cleanup EXIT

for launcher in "$bin/luna" "$bin/zc"; do
  grep -Eq 'unshare|bwrap|PrivateUsers' "$launcher" \
    && fail "$(basename "$launcher") wraps workers in isolation: founder-policy zenoforge_no_sandbox_speed_first_2026_11_28 禁止给工人套隔离"
done
printf 'PASS luna and zc launch lines carry no isolation wrapper\n'

mkdir -p "$test_root/bin" "$test_root/home" "$test_root/agent" "$test_root/cwd"
cat > "$test_root/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
while (($#)) && [[ $1 != -- ]]; do shift; done
[[ ${1:-} == -- ]] || exit 90
shift
exec "$@"
EOF
cat > "$test_root/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$test_root/bin/codex" <<'EOF'
#!/usr/bin/env bash
readlink /proc/self/ns/pid > "$PIDNS_PROBE"
printf '%s\n' '{"type":"result","response":"stub"}'
EOF
chmod +x "$test_root/bin/systemd-run" "$test_root/bin/systemctl" "$test_root/bin/codex"
printf 'Prompt for the namespace probe.\n' > "$test_root/prompt"

env HOME="$test_root/home" AGENT_HOME="$test_root/agent" WORKER_SCRATCH_ROOT="$test_root/scratch" \
  ZF_WORKER_REMOTE_INNER=1 ZF_WORKER_REMOTE_SCOPE_NAME=zf-remote-test-1234abcd LUNA_MEM_HIGH=1536M LUNA_MEM_MAX=2G \
  PIDNS_PROBE="$test_root/luna.pidns" PATH="$test_root/bin:$PATH" \
  "$bin/luna" stderr "$test_root/cwd" "$test_root/prompt" > "$test_root/luna.stdout" 2> "$test_root/luna.stderr" || true
[[ -s "$test_root/luna.pidns" ]] || fail "luna did not start the backend stub: $(cat "$test_root/luna.stderr")"
shell_ns=$(readlink /proc/$$/ns/pid)
worker_ns=$(cat "$test_root/luna.pidns")
[[ "$worker_ns" == "$shell_ns" ]] || fail "luna worker is in PID namespace $worker_ns, launching shell is in $shell_ns"
printf 'PASS luna worker shares the launching shell PID namespace\n'
