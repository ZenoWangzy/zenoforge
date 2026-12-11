#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$(readlink -f -- "$0")")/test-env.sh"
engine_dir="$(cd -- "$(dirname -- "$(readlink -f -- "$0")")" && pwd -P)"
root="$(mktemp -d)"
second_root=""
mkdir -p "$root/bin" "$root/repo/.zenoforge/systemd" "$root/agent" "$root/units" "$root/state"
printf '%s\n' 'zenoforge-probe.timer - timer-alerted-zenoforge-probe.timer' > "$root/repo/.zenoforge/systemd/pipeline-timers.list"
printf '%s\n' '[Unit]' 'Description=probe' '[Service]' 'Type=oneshot' 'ExecStart=/bin/true' > "$root/repo/.zenoforge/systemd/zenoforge-probe.service"
printf '%s\n' '[Unit]' 'Description=probe' '[Timer]' 'OnActiveSec=1h' '[Install]' 'WantedBy=timers.target' > "$root/repo/.zenoforge/systemd/zenoforge-probe.timer"
cat > "$root/bin/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$CALL_LOG"
unit="$(printf '%s\n' "$@" | tail -n1)"
case "${2:-}" in
  daemon-reload) exit 0 ;;
  is-enabled)
    if [[ -f "$UNIT_DIR/$unit" ]]; then
      if [[ -f "$TIMER_STATE_DIR/$unit.enabled" ]]; then
        [[ ${3:-} == --quiet ]] || printf 'enabled\n'
      else
        [[ ${3:-} == --quiet ]] || printf 'disabled\n'
        exit 1
      fi
    else
      [[ ${3:-} == --quiet ]] || printf 'not-found\n'
      exit 1
    fi
    ;;
  is-active) [[ -f "$UNIT_DIR/$unit" && -f "$TIMER_STATE_DIR/$unit.active" ]] ;;
  enable)
    [[ -f "$UNIT_DIR/$unit" ]] || exit 1
    touch "$TIMER_STATE_DIR/$unit.enabled" "$TIMER_STATE_DIR/$unit.active"
    ;;
  start)
    [[ -f "$UNIT_DIR/$unit" ]] || exit 1
    touch "$TIMER_STATE_DIR/$unit.active"
    ;;
esac
SYSTEMCTL
chmod +x "$root/bin/systemctl"
export PATH="$root/bin:$PATH"
export CALL_LOG="$root/systemctl.log" TIMER_STATE_DIR="$root/state" UNIT_DIR="$root/units"
export AGENT_HOME="$root/agent" ZF_HOME="$root/agent" ZF_REPO_DIR="$root/repo"
export ZF_CONFIG_ROOT="$root/repo/.zenoforge" ZF_ENGINE_DIR="$engine_dir" ZF_REPO=example/repo
export SYSTEMD_USER_UNIT_DIR="$root/units" ZF_TIMERS=systemd
export ZF_UNIT_PREFIX=acme
run_pipeline_timers() {
  bash "$engine_dir/pipeline-timers.sh"
}
run_pipeline_timers
[[ -f "$UNIT_DIR/acme-probe.timer" ]]
[[ -f "$UNIT_DIR/acme-probe.service" ]]
grep -Fxq -- '--user enable --now acme-probe.timer' "$CALL_LOG"
[[ -f "$TIMER_STATE_DIR/acme-probe.timer.enabled" ]]
[[ -f "$TIMER_STATE_DIR/acme-probe.timer.active" ]]
[[ ! -e "$AGENT_HOME/timer-alerted-acme-probe.timer" ]]

rm "$TIMER_STATE_DIR/acme-probe.timer.enabled" "$TIMER_STATE_DIR/acme-probe.timer.active"
: > "$CALL_LOG"
run_pipeline_timers
[[ ! -f "$TIMER_STATE_DIR/acme-probe.timer.enabled" ]] || {
  echo 'pipeline-timers: re-enabled an existing disabled timer' >&2
  exit 1
}
if grep -Eq -- '--user (enable|start)( --now)? acme-probe.timer' "$CALL_LOG"; then
  echo 'pipeline-timers: changed the state of an existing disabled timer' >&2
  exit 1
fi

second_root="$(mktemp -d)"
mkdir -p "$second_root/bin" "$second_root/repo/.zenoforge/systemd" "$second_root/agent" "$second_root/units" "$second_root/state"
cp "$root/repo/.zenoforge/systemd/pipeline-timers.list" "$second_root/repo/.zenoforge/systemd/pipeline-timers.list"
cp "$root/repo/.zenoforge/systemd/zenoforge-probe.service" "$second_root/repo/.zenoforge/systemd/zenoforge-probe.service"
cp "$root/repo/.zenoforge/systemd/zenoforge-probe.timer" "$second_root/repo/.zenoforge/systemd/zenoforge-probe.timer"
cp "$root/bin/systemctl" "$second_root/bin/systemctl"
touch "$second_root/state/zenoforge-probe.timer.enabled" "$second_root/state/zenoforge-probe.timer.active"
run_second_pipeline_timers() {
  CALL_LOG="$second_root/systemctl.log" TIMER_STATE_DIR="$second_root/state" UNIT_DIR="$second_root/units" \
  AGENT_HOME="$second_root/agent" ZF_HOME="$second_root/agent" ZF_REPO_DIR="$second_root/repo" \
  ZF_CONFIG_ROOT="$second_root/repo/.zenoforge" ZF_ENGINE_DIR="$engine_dir" ZF_REPO=example/repo \
  SYSTEMD_USER_UNIT_DIR="$second_root/units" ZF_TIMERS=systemd ZF_UNIT_PREFIX=zenoforge PATH="$second_root/bin:$PATH" \
    bash "$engine_dir/pipeline-timers.sh"
}
run_second_pipeline_timers >/dev/null 2>&1
: > "$second_root/systemctl.log"
before="$(find "$second_root/units" -type f -printf '%P\n' | LC_ALL=C sort)"
run_second_pipeline_timers
after="$(find "$second_root/units" -type f -printf '%P\n' | LC_ALL=C sort)"
[[ "$before" == "$after" ]]
if grep -Eq -- '--user (enable|start) ' "$second_root/systemctl.log"; then exit 1; fi
[[ ! -e "$second_root/agent/timer-alerted-zenoforge-probe.timer" ]]
[[ ! -e "$second_root/agent/supervisor-inbox" ]]

printf '%s\n' 'zenoforge-retro.timer - timer-alerted-zenoforge-retro.timer' >> "$root/repo/.zenoforge/systemd/pipeline-timers.list"
printf '%s\n' '[Service]' 'ExecStart=/bin/true' > "$root/repo/.zenoforge/systemd/acme-retro.service"
printf '%s\n' '[Timer]' 'OnCalendar=*-*-01/3 03:30:00 UTC' > "$root/repo/.zenoforge/systemd/acme-retro.timer"
printf '%s\n' '{"reason":"operator stop","caller":"operator","issue":"none","provider":"none","model":"none","timestamp":"2026-11-30T00:00:00Z"}' > "$AGENT_HOME/PAUSE"
run_pipeline_timers
cmp -s "$root/repo/.zenoforge/systemd/acme-retro.service" "$UNIT_DIR/acme-retro.service"
cmp -s "$root/repo/.zenoforge/systemd/acme-retro.timer" "$UNIT_DIR/acme-retro.timer"
[[ ! -e "$TIMER_STATE_DIR/acme-retro.timer.enabled" && ! -e "$TIMER_STATE_DIR/acme-retro.timer.active" ]]
if grep -Eq -- '--user (enable|start)( --now)? acme-retro.timer' "$CALL_LOG"; then
  echo 'pipeline-timers: enabled a previously installed timer when it entered the list' >&2
  exit 1
fi
reloads="$(grep -Fc -- '--user daemon-reload' "$CALL_LOG")"
run_pipeline_timers
[[ "$(grep -Fc -- '--user daemon-reload' "$CALL_LOG")" == "$reloads" ]]

host_systemd="$AGENT_HOME/host-ops/scripts/agent/systemd"
mkdir -p "$host_systemd"
printf '%s\n' 'zenoforge-probe.timer - timer-alerted-zenoforge-probe.timer' > "$host_systemd/pipeline-timers.list"
printf '%s\n' '[Unit]' 'Description=host-probe' '[Service]' 'Type=oneshot' 'ExecStart=/bin/true' > "$host_systemd/zenoforge-probe.service"
printf '%s\n' '[Unit]' 'Description=host-probe' '[Timer]' 'OnActiveSec=2h' '[Install]' 'WantedBy=timers.target' > "$host_systemd/zenoforge-probe.timer"
printf '%s\n' scripts/agent/systemd/pipeline-timers.list scripts/agent/systemd/zenoforge-probe.service \
  scripts/agent/systemd/zenoforge-probe.timer > "$AGENT_HOME/host-ops/config-files.list"
: > "$CALL_LOG"
run_pipeline_timers
grep -Fq 'Description=host-probe' "$UNIT_DIR/acme-probe.service"
grep -Fq 'OnActiveSec=2h' "$UNIT_DIR/acme-probe.timer"
if grep -Fq 'acme-retro.timer' "$CALL_LOG"; then exit 1; fi
mv "$AGENT_HOME/host-ops/config-files.list" "$AGENT_HOME/host-ops/config-files.saved"
run_pipeline_timers
grep -Fq 'Description=probe' "$UNIT_DIR/acme-probe.service"
grep -Fq 'OnActiveSec=1h' "$UNIT_DIR/acme-probe.timer"
printf '%s\n' '[Unit]' 'Description=target-prefixed' '[Service]' 'Type=oneshot' 'ExecStart=/bin/true' > "$root/repo/.zenoforge/systemd/acme-probe.service"
printf '%s\n' '[Unit]' 'Description=target-prefixed' '[Timer]' 'OnActiveSec=3h' '[Install]' 'WantedBy=timers.target' > "$root/repo/.zenoforge/systemd/acme-probe.timer"
mv "$AGENT_HOME/host-ops/config-files.saved" "$AGENT_HOME/host-ops/config-files.list"
run_pipeline_timers
grep -Fq 'Description=host-probe' "$UNIT_DIR/acme-probe.service" || { echo 'declared host service lost to prefixed target' >&2; exit 1; }
grep -Fq 'OnActiveSec=2h' "$UNIT_DIR/acme-probe.timer" || { echo 'declared host timer lost to prefixed target' >&2; exit 1; }
mv "$AGENT_HOME/host-ops/config-files.list" "$AGENT_HOME/host-ops/config-files.saved"
run_pipeline_timers
grep -Fq 'Description=target-prefixed' "$UNIT_DIR/acme-probe.service"
grep -Fq 'OnActiveSec=3h' "$UNIT_DIR/acme-probe.timer"

printf '%s\n' '[Unit]' 'Description=host-only' '[Service]' 'Type=oneshot' 'ExecStart=/bin/true' > "$host_systemd/zenoforge-hostonly.service"
printf '%s\n' '[Unit]' 'Description=host-only' '[Timer]' 'OnActiveSec=4h' > "$host_systemd/zenoforge-hostonly.timer"
printf '%s\n' '[Unit]' 'Description=host-alias' '[Timer]' 'OnActiveSec=5h' > "$host_systemd/zenoforge-alias.timer"
printf '%s\n' '[Unit]' 'Description=target-alias' '[Timer]' 'OnActiveSec=6h' > "$root/repo/.zenoforge/systemd/acme-alias.timer"
run_pipeline_timers
grep -Fq 'Description=host-only' "$UNIT_DIR/acme-hostonly.service"
grep -Fq 'OnActiveSec=4h' "$UNIT_DIR/acme-hostonly.timer"
grep -Fq 'OnActiveSec=6h' "$UNIT_DIR/acme-alias.timer"
printf '%s\n' '[Unit]' 'Description=installed-host-only' '[Service]' 'Type=oneshot' 'ExecStart=/bin/true' > "$UNIT_DIR/acme-hostonly.service"
run_pipeline_timers
grep -Fq 'Description=installed-host-only' "$UNIT_DIR/acme-hostonly.service"

stop_root="$(mktemp -d)"
mkdir -p "$stop_root/bin" "$stop_root/repo/.zenoforge/systemd" "$stop_root/agent/state" "$stop_root/units" "$stop_root/state"
cp "$root/repo/.zenoforge/systemd/pipeline-timers.list" "$stop_root/repo/.zenoforge/systemd/"
cp "$root/repo/.zenoforge/systemd/zenoforge-probe.service" "$root/repo/.zenoforge/systemd/zenoforge-probe.timer" "$stop_root/repo/.zenoforge/systemd/"
cp "$root/bin/systemctl" "$stop_root/bin/systemctl"
run_stop_timers() {
  CALL_LOG="$stop_root/systemctl.log" TIMER_STATE_DIR="$stop_root/state" UNIT_DIR="$stop_root/units" \
  AGENT_HOME="$stop_root/agent" ZF_HOME="$stop_root/agent" ZF_REPO_DIR="$stop_root/repo" \
  ZF_CONFIG_ROOT="$stop_root/repo/.zenoforge" ZF_ENGINE_DIR="$engine_dir" ZF_REPO=example/repo \
  SYSTEMD_USER_UNIT_DIR="$stop_root/units" ZF_TIMERS=systemd ZF_UNIT_PREFIX=zenoforge PATH="$stop_root/bin:$PATH" \
    bash "$engine_dir/pipeline-timers.sh"
}
: > "$stop_root/agent/state/ZENOFORGE-STOP"
run_stop_timers 2> "$stop_root/stderr"
grep -Fq 'left zenoforge-probe.timer alone: ZENOFORGE-STOP is set' "$stop_root/stderr" || { echo 'pipeline-timers: no log line for ZENOFORGE-STOP skip' >&2; exit 1; }
if grep -Eq -- '--user (enable|start)' "$stop_root/systemctl.log"; then
  echo 'pipeline-timers: enabled or started a factory timer while ZENOFORGE-STOP is set' >&2
  exit 1
fi
[[ ! -e "$stop_root/state/zenoforge-probe.timer.enabled" && ! -e "$stop_root/state/zenoforge-probe.timer.active" ]]
rm "$stop_root/agent/state/ZENOFORGE-STOP"
: > "$stop_root/systemctl.log"
run_stop_timers
grep -Fxq -- '--user enable --now zenoforge-probe.timer' "$stop_root/systemctl.log" || { echo 'pipeline-timers: no enable without ZENOFORGE-STOP' >&2; exit 1; }
[[ -f "$stop_root/state/zenoforge-probe.timer.enabled" ]]

home_stop_root="$(mktemp -d)"
mkdir -p "$home_stop_root/home/.zenoforge/state" "$home_stop_root/bin" "$home_stop_root/repo/.zenoforge/systemd" "$home_stop_root/agent" "$home_stop_root/units" "$home_stop_root/state"
cp "$root/repo/.zenoforge/systemd/pipeline-timers.list" "$home_stop_root/repo/.zenoforge/systemd/"
cp "$root/repo/.zenoforge/systemd/zenoforge-probe.service" "$root/repo/.zenoforge/systemd/zenoforge-probe.timer" "$home_stop_root/repo/.zenoforge/systemd/"
cp "$root/bin/systemctl" "$home_stop_root/bin/systemctl"
run_home_stop_timers() {
  env -u ZF_HOME -u ZF_STATE_HOME -u ZF_STOP_FILE HOME="$home_stop_root/home" \
  CALL_LOG="$home_stop_root/systemctl.log" TIMER_STATE_DIR="$home_stop_root/state" UNIT_DIR="$home_stop_root/units" \
  AGENT_HOME="$home_stop_root/agent" ZF_REPO_DIR="$home_stop_root/repo" \
  ZF_CONFIG_ROOT="$home_stop_root/repo/.zenoforge" ZF_ENGINE_DIR="$engine_dir" ZF_REPO=example/repo \
  SYSTEMD_USER_UNIT_DIR="$home_stop_root/units" ZF_TIMERS=systemd ZF_UNIT_PREFIX=zenoforge PATH="$home_stop_root/bin:$PATH" \
    bash "$engine_dir/pipeline-timers.sh"
}
: > "$home_stop_root/home/.zenoforge/state/ZENOFORGE-STOP"
run_home_stop_timers 2> "$home_stop_root/stderr"
grep -Fq 'left zenoforge-probe.timer alone: ZENOFORGE-STOP is set' "$home_stop_root/stderr" || { echo 'pipeline-timers: STOP under HOME not read when AGENT_HOME points elsewhere' >&2; exit 1; }
if grep -Eq -- '--user (enable|start)' "$home_stop_root/systemctl.log"; then
  echo 'pipeline-timers: enabled a factory timer while HOME ZENOFORGE-STOP is set' >&2
  exit 1
fi
rm "$home_stop_root/home/.zenoforge/state/ZENOFORGE-STOP"
: > "$home_stop_root/systemctl.log"
run_home_stop_timers
grep -Fxq -- '--user enable --now zenoforge-probe.timer' "$home_stop_root/systemctl.log" || { echo 'pipeline-timers: no enable without HOME ZENOFORGE-STOP' >&2; exit 1; }
