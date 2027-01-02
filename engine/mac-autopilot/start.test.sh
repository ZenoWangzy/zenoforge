#!/usr/bin/env bash
# start.sh --sync-only / runtime-env.sh / loop 与 systemd 单元接线（WSL 接管）回归。
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd -- "$script_dir/../.." && pwd -P)"
fail() { echo "start.test.sh: $*" >&2; exit 1; }
fixture="$test_env_root/start"
root="$fixture/root"
mkdir -p "$root/.scratch-supervisor/autopi" "$fixture/bin"
export AGENT_HOME="$fixture/agent-home"
for tool in pkill systemctl nohup; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/started"\nexit 1\n' "$tool" "$fixture" > "$fixture/bin/$tool"
done
# The pin self-check lists open PRs through gh; this fake answers with one open PR, so the suite needs neither network nor a GitHub login.
cat > "$fixture/bin/gh" <<'SH'
#!/usr/bin/env bash
printf 'HTTP/2 200 OK\r\n\r\n%s\n' '[{"number":1,"state":"open","draft":false,"head":{"ref":"agent/issue-1","sha":"1111111111111111111111111111111111111111"},"base":{"ref":"main"},"title":"t","body":"","labels":[],"mergeable":null,"created_at":"2026-11-03T00:00:00Z","updated_at":"2026-11-03T00:00:00Z"}]'
SH
chmod +x "$fixture/bin/"*
echo '{"max_workers":1,"keep":"operator"}' > "$root/.scratch-supervisor/autopi/config.json"

# Materialize committed tree contents, including future modules, without a file manifest.
# scheduler.sh rides along as a copy root: start.sh self-checks the pinned scheduler before
# switching the live pointer, so every helper that scheduler sources must be in the fixture.
mkdir -p "$root/engine"
cp -a "$script_dir" "$root/engine/mac-autopilot"
mkdir -p "$root/engine/systemd/templates"
cp "$repo_root"/engine/systemd/templates/*-autopilot-*.service.in "$root/engine/systemd/templates/"
copy_agent_library "$root/engine" mac-autopilot/scheduler.sh
cp "$repo_root/engine/lib.d/model-not-found-cache.bash" "$root/engine/lib.d/"
# Cross-tree $HERE references the pin self-check resolves inside the version worktree;
# copy_agent_library walks only engine and skips .md, so these two travel explicitly.
mkdir -p "$root/engine/ci" "$root/engine/prompts"
cp "$repo_root/engine/ci/pr-required-aggregate.mjs" "$root/engine/ci/"
cp "$repo_root/engine/prompts/supervisor-arbiter.md" "$root/engine/prompts/"
git -C "$root" init -q
git -C "$root" add engine
git -C "$root" -c user.name=t -c user.email=t@e commit -qm one
first="$(git -C "$root" rev-parse HEAD)"
PATH="$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$root" bash "$script_dir/start.sh" --sync-only > "$fixture/out"
[[ ! -e "$fixture/started" ]] || fail "--sync-only started something: $(cat "$fixture/started")"
state="$root/.scratch-supervisor/autopi"
live="$root/.scratch-supervisor/autopi-live"
versions="$root/.scratch-supervisor/autopi-versions"
[[ "$(readlink "$live")" == "autopi-versions/$first/engine/mac-autopilot" ]] || fail 'live pointer not pinned to HEAD'
diff -r "$root/engine/mac-autopilot" "$live" || fail 'committed runtime tree not materialized'
cmp -s "$root/engine/production-deployment-read.sh" "$live/../production-deployment-read.sh" || fail 'relative deployment reader missing'
cmp -s "$root/engine/closing-keywords.sh" "$live/../closing-keywords.sh" || fail 'shared closing-keyword helper missing'
cmp -s "$root/engine/state/mechanism-registry.json" "$live/../state/mechanism-registry.json" || fail 'mechanism registry missing from versioned runtime'
cmp -s "$root/engine/open-pr-snapshot.py" "$live/../open-pr-snapshot.py" || fail 'PR snapshot client missing from pinned runtime'
diff -u "$live/config.template.json" "$state/config.json" || fail 'install did not reconcile runtime config to repository config'
grep -Fq 'config-reconcile' "$fixture/out" || fail 'install did not report detected config drift'
grep -Fq 'config-reconcile keys=' "$state/scheduler.log" || fail 'install did not record config drift in the scheduler log'
grep -Fq 'config-reconcile' "$AGENT_HOME/supervisor-inbox" || fail 'install did not send config drift to the supervisor inbox'
[[ "$(grep -c 'config-reconcile' "$AGENT_HOME/supervisor-inbox")" == 1 ]] || fail 'install emitted more than one drift event'
rm "$state/config.json"
PATH="$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$root" bash "$script_dir/start.sh" --sync-only >/dev/null
diff -u "$live/config.template.json" "$state/config.json" || fail 'install did not initialize a missing runtime config'
[[ "$(grep -c 'config-reconcile' "$AGENT_HOME/supervisor-inbox")" == 1 ]] || fail 'missing runtime config emitted a drift event'
jq -e '.units == []' "$state/units.json" >/dev/null || fail 'empty ledger not initialised'
[[ "$(readlink "$state/dashboard.html")" == ../autopi-live/dashboard.html ]] || fail 'dashboard not linked next to state data'
grep -Fq "dashboard: $state/dashboard.html" "$fixture/out" || fail 'dashboard path not printed'

# A dirty checkout cannot alter the committed version, or overwrite legacy running code/state.
printf '# legacy loop still running\n' > "$state/loop.sh"
printf '# uncommitted change\n' > "$root/engine/mac-autopilot/loop.sh"
PATH="$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$root" bash "$script_dir/start.sh" --sync-only >/dev/null
[[ "$(cat "$state/loop.sh")" == '# legacy loop still running' ]] || fail 'legacy code changed during transition'
git -C "$root" show "$first:engine/mac-autopilot/loop.sh" > "$fixture/committed-loop"
cmp -s "$fixture/committed-loop" "$live/loop.sh" || fail 'dirty checkout leaked into pinned runtime'
printf 'new module\n' > "$root/engine/mac-autopilot/future-module.txt"
mkdir -p "$root/.agents/skills/code-review" && printf 'vendored skill\n' > "$root/.agents/skills/code-review/SKILL.md"
git -C "$root" add engine .agents
git -C "$root" -c user.name=t -c user.email=t@e commit -qm two
second="$(git -C "$root" rev-parse HEAD)"
PATH="$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$root" bash "$script_dir/start.sh" --sync-only >/dev/null
[[ "$(readlink "$live")" == "autopi-versions/$second/engine/mac-autopilot" ]] || fail 'second commit not activated'
[[ -d "$versions/$first" && "$(cat "$live/future-module.txt")" == 'new module' ]] || fail 'previous version or new module missing'
[[ -f "$live/../../.agents/skills/code-review/SKILL.md" ]] || fail 'published version lacks the vendored .agents/skills'
git -C "$root" -c user.name=t -c user.email=t@e commit -qm three --allow-empty
third="$(git -C "$root" rev-parse HEAD)"
PATH="$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$root" bash "$script_dir/start.sh" --sync-only >/dev/null
[[ -d "$versions/$second" && -d "$versions/$third" && ! -e "$versions/$first" ]] || fail 'did not retain exactly current and previous versions'
PATH="$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$root" bash "$script_dir/start.sh" --sync-only >/dev/null
[[ -d "$versions/$second" ]] || fail 'same-HEAD sync removed previous version'
diff -u "$live/config.template.json" "$state/config.json" || fail 'resync left runtime config different from repository config'
[[ "$(grep -c 'config-reconcile' "$AGENT_HOME/supervisor-inbox")" == 1 ]] || fail 'unchanged config emitted a duplicate drift event'
[[ -z "$(git -C "$root" worktree list --porcelain | grep -F "autopi-versions/$first" || true)" ]] \
  || fail 'removed version left a stale worktree record'

# The pin self-check: a repository with zero open PRs is a valid (empty) census; a failed gh read still refuses the switch.
mkdir -p "$fixture/gh-empty" "$fixture/gh-fail"
printf '#!/usr/bin/env bash\nprintf "HTTP/2 200 OK\\r\\n\\r\\n[]\\n"\n' > "$fixture/gh-empty/gh"
printf '#!/usr/bin/env bash\nexit 1\n' > "$fixture/gh-fail/gh"
chmod +x "$fixture/gh-empty/gh" "$fixture/gh-fail/gh"
PATH="$fixture/gh-empty:$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$root" bash "$script_dir/start.sh" --sync-only >/dev/null 2>&1 \
  || fail 'a repository with no open PRs failed the pin self-check'
if PATH="$fixture/gh-fail:$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$root" bash "$script_dir/start.sh" --sync-only >/dev/null 2>&1; then
  fail 'a failed open-PR read passed the pin self-check'
fi

# An operator pause must preserve the pin and config work without restarting units.
cat > "$fixture/bin/systemctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$START_SYSTEMCTL_CALLS"
exit 0
SH
export START_SYSTEMCTL_CALLS="$fixture/systemctl-calls"
: > "$START_SYSTEMCTL_CALLS"
mkdir -p "$AGENT_HOME"
printf '%s\n' '{"caller":"operator","reason":"maintenance","issue":"1","provider":"manual","model":"manual","timestamp":"2026-10-01T00:00:00Z"}' > "$AGENT_HOME/PAUSE"
PATH="$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$root" bash "$script_dir/start.sh" > "$fixture/paused-out"
! grep -Eq '^--user (restart|start) ' "$START_SYSTEMCTL_CALLS" || fail 'restarted units during operator pause'
grep -Fq 'paused, not restarting' "$fixture/paused-out" || fail 'missing pause message'
mv "$AGENT_HOME/PAUSE" "$AGENT_HOME/PAUSE.saved"
export ZF_RUNNER=systemd ZF_TIMERS=systemd
export START_SYSTEMCTL_CALLS="$fixture/systemctl-calls"
export START_SYSTEMD_FRAGMENT_DIR="$fixture/systemd-units"
export START_LIVE="$live"
mkdir -p "$START_SYSTEMD_FRAGMENT_DIR"
for template in "$live/../systemd/templates/"*-autopilot-*.service.in; do
  unit="${template##*/}"
  unit="fixture-${unit#zenoforge-}"
  unit="${unit%.in}"
  sed "s|@LIVE@|$live|g" "$template" > "$START_SYSTEMD_FRAGMENT_DIR/$unit"
done
cat > "$fixture/systemctl-env.sh" <<'SH'
systemctl() {
  local mode="${START_SYSTEMCTL_MODE:-valid}" unit entry pid fragment active=active sub=running argv
  printf '%s\n' "$*" >> "$START_SYSTEMCTL_CALLS"
  case "${2:-}" in
    is-active) [[ "$mode" == duplicate && "$4" == other-dispatch.timer ]] || return 3 ;;
    cat)
      [[ "$mode" != missing-unit || "$3" != fixture-autopilot-scheduler.service ]] || return 1
      cat "$START_SYSTEMD_FRAGMENT_DIR/$3"
      ;;
    restart) [[ "$mode" != restart-fail ]] ;;
    show)
      unit="$3"
      case "$unit" in
        *-autopilot-scheduler.service) entry="$START_LIVE/loop.sh"; pid=$$ ;;
        *-autopilot-bell.service) entry="$START_LIVE/bell-loop.sh"; pid=$$ ;;
        *) return 1 ;;
      esac
      fragment="$START_SYSTEMD_FRAGMENT_DIR/$unit"
      case "$mode" in
        transient) fragment="/run/user/1000/systemd/transient/$unit" ;;
        conflict) entry="$START_LIVE/other-scheduler.sh" ;;
        zero-pid) pid=0 ;;
        dead-pid) pid=99999999 ;;
        inactive) active=failed; sub=failed ;;
      esac
      argv="$entry"
      if [[ "$unit" == *-bell.service ]]; then argv="/bin/bash $entry"; entry=/bin/bash; fi
      printf 'FragmentPath=%s\nExecStart={ path=%s ; argv[]=%s ; ignore_errors=no }\nActiveState=%s\nSubState=%s\nMainPID=%s\n' \
        "$fragment" "$entry" "$argv" "$active" "$sub" "$pid"
      ;;
    *) return 1 ;;
  esac
}
SH
export BASH_ENV="$fixture/systemctl-env.sh"
export ZF_AUTOPILOT_CONFLICT_UNITS="other-dispatch.timer other-dispatch.service"
: > "$START_SYSTEMCTL_CALLS"
if PATH="$fixture/bin:$PATH" START_SYSTEMCTL_MODE=duplicate ZF_UNIT_PREFIX=fixture MAC_AUTOPILOT_ROOT="$root" \
  bash "$script_dir/start.sh" > "$fixture/duplicate-out" 2>&1; then
  fail 'a second dispatcher was allowed to claim the same queue'
fi
grep -Fq 'other-dispatch.timer' "$fixture/duplicate-out" || fail 'missing conflicting dispatcher name'
! grep -Eq '^--user restart ' "$START_SYSTEMCTL_CALLS" || fail 'restarted with a conflicting dispatcher'
: > "$START_SYSTEMCTL_CALLS"
if PATH="$fixture/bin:$PATH" START_SYSTEMCTL_MODE=transient ZF_UNIT_PREFIX=fixture MAC_AUTOPILOT_ROOT="$root" \
  bash "$script_dir/start.sh" > "$fixture/transient-out" 2>&1; then
  grep -Eq '^--user restart fixture-autopilot-' "$START_SYSTEMCTL_CALLS" || fail 'systemctl stub was not invoked for the transient unit'
  fail 'a transient-only service reported a successful native start'
fi
! grep -Eq '^--user restart ' "$START_SYSTEMCTL_CALLS" || fail 'a transient unit was restarted'
: > "$START_SYSTEMCTL_CALLS"
rm -f "$fixture/started"
if PATH="$fixture/bin:$PATH" START_SYSTEMCTL_MODE=missing-unit ZF_UNIT_PREFIX=fixture MAC_AUTOPILOT_ROOT="$root" \
  bash "$script_dir/start.sh" > "$fixture/missing-unit-out" 2>&1; then
  fail 'an incomplete native service set reported a successful start'
fi
! grep -Eq '^--user restart ' "$START_SYSTEMCTL_CALLS" || fail 'an incomplete native service set was restarted'
[[ ! -e "$fixture/started" ]] || fail 'an incomplete native service set fell back to nohup'
: > "$START_SYSTEMCTL_CALLS"
if PATH="$fixture/bin:$PATH" START_SYSTEMCTL_MODE=conflict ZF_UNIT_PREFIX=fixture MAC_AUTOPILOT_ROOT="$root" \
  bash "$script_dir/start.sh" > "$fixture/conflict-out" 2>&1; then
  fail 'a conflicting scheduler entrypoint reported a successful native start'
fi
! grep -Eq '^--user restart ' "$START_SYSTEMCTL_CALLS" || fail 'a conflicting scheduler was restarted'
: > "$START_SYSTEMCTL_CALLS"
if PATH="$fixture/bin:$PATH" START_SYSTEMCTL_MODE=zero-pid ZF_UNIT_PREFIX=fixture MAC_AUTOPILOT_ROOT="$root" \
  bash "$script_dir/start.sh" > "$fixture/zero-pid-out" 2>&1; then
  fail 'MainPID=0 reported a successful native start'
fi
grep -Fq -- '--user restart fixture-autopilot-bell.service fixture-autopilot-scheduler.service' "$START_SYSTEMCTL_CALLS" \
  || fail "native services were not restarted after preflight passed: $(tr '\n' ' ' < "$START_SYSTEMCTL_CALLS")"
: > "$START_SYSTEMCTL_CALLS"
if PATH="$fixture/bin:$PATH" START_SYSTEMCTL_MODE=dead-pid ZF_UNIT_PREFIX=fixture MAC_AUTOPILOT_ROOT="$root" \
  bash "$script_dir/start.sh" > "$fixture/dead-pid-out" 2>&1; then
  fail 'a nonexistent MainPID reported a successful start'
fi
: > "$START_SYSTEMCTL_CALLS"
if PATH="$fixture/bin:$PATH" START_SYSTEMCTL_MODE=inactive ZF_UNIT_PREFIX=fixture MAC_AUTOPILOT_ROOT="$root" \
  bash "$script_dir/start.sh" > "$fixture/inactive-out" 2>&1; then
  fail 'inactive native services reported a successful start'
fi
: > "$START_SYSTEMCTL_CALLS"
if PATH="$fixture/bin:$PATH" START_SYSTEMCTL_MODE=restart-fail ZF_UNIT_PREFIX=fixture MAC_AUTOPILOT_ROOT="$root" \
  bash "$script_dir/start.sh" > "$fixture/restart-fail-out" 2>&1; then
  fail 'a failed native restart reported success'
fi
: > "$START_SYSTEMCTL_CALLS"
PATH="$fixture/bin:$PATH" START_SYSTEMCTL_MODE=valid ZF_UNIT_PREFIX=fixture MAC_AUTOPILOT_ROOT="$root" \
  bash "$script_dir/start.sh" > "$fixture/unpaused-out"
grep -Fq -- '--user restart fixture-autopilot-bell.service fixture-autopilot-scheduler.service' "$START_SYSTEMCTL_CALLS" \
  || fail "native service units were not restarted from their templates: $(tr '\n' ' ' < "$START_SYSTEMCTL_CALLS")"
! grep -Fq 'fixture-autopilot-zombie.service' "$START_SYSTEMCTL_CALLS" || fail 'a non-native zombie unit was restarted'
grep -Fq 'verified systemd units' "$fixture/unpaused-out" || fail 'native start was not verified before reporting success'
unset BASH_ENV ZF_AUTOPILOT_CONFLICT_UNITS
printf '#!/usr/bin/env bash\necho "systemctl $*" >> "%s/started"\nexit 1\n' "$fixture" > "$fixture/bin/systemctl"

# nohup fallback (no systemd units): stop legacy autopi/ loops as well as autopi-live/ ones before starting new ones.
rm -f "$fixture/started"
PATH="$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$root" bash "$script_dir/start.sh" >/dev/null 2>&1 || true
for loop in loop bell-loop zombie-loop; do
  grep -Fq "pkill -f autopi(-live)?/$loop[.]sh" "$fixture/started" || fail "nohup fallback does not stop legacy and live $loop"
done
rm -f "$fixture/started"

# zenoforge CLI layout: engine/ is an untracked symlink to an immutable versioned dir outside git; the pinned copy is keyed by that version.
cli_root="$fixture/cli-root"
mkdir -p "$cli_root/.scratch-supervisor/autopi" "$fixture/cli-engine/0.1.0"
git -C "$cli_root" init -q
git -C "$cli_root" -c user.name=t -c user.email=t@e commit -qm base --allow-empty
cp -a "$root/engine/." "$fixture/cli-engine/0.1.0/"
ln -s ../cli-engine/0.1.0 "$cli_root/engine"
printf '/engine\n/.scratch-supervisor\n' >> "$cli_root/.git/info/exclude"
PATH="$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$cli_root" bash "$cli_root/engine/mac-autopilot/start.sh" --sync-only > "$fixture/cli-out" || fail 'sync-only failed for a symlinked engine'
[[ "$(readlink "$cli_root/.scratch-supervisor/autopi-live")" == 'autopi-versions/0.1.0/engine/mac-autopilot' ]] || fail 'live pointer not pinned to the engine version'
diff -r "$fixture/cli-engine/0.1.0/mac-autopilot" "$cli_root/.scratch-supervisor/autopi-live" || fail 'symlinked engine not materialized'
[[ -z "$(git -C "$cli_root" status --porcelain)" ]] || fail 'engine link or runtime state shows up as untracked'

# live 副本（未设环境变量）从自身位置解析根目录。
resolved="$(env -u MAC_AUTOPILOT_ROOT -u MAC_AUTOPILOT_SUPERVISOR_DIR -u MAC_AUTOPILOT_RUNTIME_DIR \
  bash -c 'source "$1/runtime-env.sh"; printf "%s|%s" "$MAC_AUTOPILOT_ROOT" "$MAC_AUTOPILOT_RUNTIME_DIR"' _ "$live")"
[[ "$resolved" == "$root|$state" ]] || fail "live runtime resolved $resolved"
resolved="$(env -u MAC_AUTOPILOT_ROOT -u MAC_AUTOPILOT_SUPERVISOR_DIR -u MAC_AUTOPILOT_RUNTIME_DIR \
  bash -c 'source "$1/runtime-env.sh"; printf "%s" "$MAC_AUTOPILOT_ROOT"' _ "$script_dir")"
[[ "$resolved" == "$repo_root" ]] || fail "repo copy resolved $resolved"
factory_repo="$(env HOME="$fixture/temp-home" AGENT_HOME="$fixture/default-factory-home" ZF_REPO=fixture/target \
  bash -c 'source "$1/runtime-env.sh"; source "$1/runtime-env.sh"; printf %s "$ZF_REPO"' _ "$script_dir")"
[[ "$factory_repo" == fixture/target ]] || fail 'default factory identity overrode the issue repository on a repeated runtime env load'

# L27：已知年龄的旧时间戳必须解析出正确 epoch（age>0），不能静默回退 now。
source "$script_dir/runtime-env.sh"
[[ "$(ap_iso_epoch 2026-10-18T00:00:00Z)" == 1792281600 ]] || fail 'ap_iso_epoch wrong for a Z timestamp'
[[ -z "$(ap_iso_epoch not-a-time)" ]] || fail 'ap_iso_epoch must return empty on garbage'
[[ "$(ap_oom_command 5)" == journalctl* ]] || fail 'Linux OOM probe not journalctl'
declare -F platform_require pid_live pid_start_id >/dev/null || fail 'runtime-env.sh did not load the platform layer and the process helpers'

temp_home="$fixture/temp-home"
caller_tmp="$fixture/caller-tmp"
default_tmp="$(env -u AP_TMPDIR HOME="$temp_home" TMPDIR=/tmp bash -c 'uname() { printf "Linux\n"; }; stat() { printf "tmpfs\n"; }; source "$1/runtime-env.sh"; printf %s "$AP_TMPDIR"' _ "$script_dir")"
caller_tmp_actual="$(env HOME="$temp_home" TMPDIR=/tmp AP_TMPDIR="$caller_tmp" bash -c 'uname() { printf "Linux\n"; }; stat() { printf "tmpfs\n"; }; source "$1/runtime-env.sh"; printf %s "$AP_TMPDIR"' _ "$script_dir")"
[[ "$default_tmp" == "$temp_home/.zf-tmp" && "$caller_tmp_actual" == "$caller_tmp" ]] || fail 'runtime temp path did not use the configured default and caller override'

# worker 继承本机测试库地址；显式给出的 PGTEST_URL 优先。
[[ "$(env -u PGTEST_URL bash -c 'source "$1/runtime-env.sh"; printf %s "$PGTEST_URL"' _ "$script_dir")" == postgresql://example@127.0.0.1:5432/postgres ]] || fail 'runtime env does not give workers the local test Postgres'
[[ "$(PGTEST_URL=postgresql://x@h:1/postgres bash -c 'source "$1/runtime-env.sh"; printf %s "$PGTEST_URL"' _ "$script_dir")" == postgresql://x@h:1/postgres ]] || fail 'runtime env overrode an explicit PGTEST_URL'

# The target .zenoforge template takes precedence over the copy shipped beside the engine.
mkdir -p "$root/.zenoforge/mac-autopilot"
jq '.max_workers = 3' "$live/config.template.json" > "$root/.zenoforge/mac-autopilot/config.template.json"
PATH="$fixture/bin:$PATH" MAC_AUTOPILOT_ROOT="$root" \
  MAC_AUTOPILOT_SUPERVISOR_DIR="$root/.scratch-supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$state" \
  ZF_REPO_DIR="$root" bash "$script_dir/start.sh" --sync-only >/dev/null
jq -e '.max_workers == 3' "$state/config.json" >/dev/null || fail 'install reconcile did not follow the target config template'
rm -rf -- "$root/.zenoforge"

echo 'start.test.sh: PASS'
