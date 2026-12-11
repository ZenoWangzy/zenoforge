#!/usr/bin/env bash
# proc.sh: pid_live, pid_start_id, host_boot_id, pids_with_cwd_under.
# Part 1 runs the native branch against real processes (Linux and macOS). On Linux it also checks the helpers against the
# inline /proc parsing they replace. Part 2 forces the macOS branch with fake ps, sysctl and lsof on PATH, so Linux CI covers it too.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fail() { echo "proc.test.sh: $*" >&2; exit 1; }
t="$test_env_root/proc"
mkdir -p "$t/fakebin" "$t/ps"
source "$engine/platform-env.sh" # macOS: GNU date for pid_start_id; a no-op on Linux
source "$engine/proc.sh"
pids=()
trap 'kill "${pids[@]}" 2>/dev/null || true; rm -rf -- "$test_env_root"' EXIT
spawn() { "$@" & pids+=("$!"); }

# What the engine did inline before proc.sh (scheduler pid_start, unit loop pid_running); Linux only.
old_start() { sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}'; }
old_running() { local stat; read -r stat 2>/dev/null < "/proc/$1/stat" || return 1; stat="${stat##*) }"; [[ "${stat%% *}" != Z ]]; }

# Ratchet: inline /proc/PID/stat parsing lives only in these files, and each one is a later ticket; the list may shrink, never grow.
stat_readers="$(cd "$engine/.." && grep -rl --include='*.sh' -e '/proc/[^ "]*/stat' engine | grep -v -e '\.test\.sh$' -e '^engine/proc\.sh$' | sort || true)"
[[ "$stat_readers" == $'engine/night/hand-agent-watchdog.sh' ]] || fail "inline /proc/PID/stat parse outside proc.sh: $stat_readers"

# ---- Part 1: native branch, real processes ----
spawn sleep 60; child=$!
pid_live $$ || fail 'own pid not live'
pid_live "$child" || fail 'sleeping child not live'
for bad in "" 0 abc -1 99999999; do ! pid_live "$bad" || fail "pid_live accepted '$bad'"; done
dead="$(sleep 0.1 & echo $!)"; sleep 0.3; ! pid_live "$dead" || fail 'dead pid is live'

# A zombie: the parent execs into sleep and never waits for its short-lived child.
spawn "$BASH" -c 'sleep 0.5 & echo $! > "$1"; exec sleep 60' _ "$t/zpid"; z=0
for _ in $(seq 50); do sleep 0.1; [[ -s $t/zpid ]] && z="$(cat "$t/zpid")" && [[ "$(ps -o stat= -p "$z" 2>/dev/null)" == Z* ]] && break; done
[[ "$(ps -o stat= -p "$z" 2>/dev/null)" == Z* ]] || fail 'could not make a zombie'
! pid_live "$z" || fail 'zombie reported live'

if [[ -d /proc/$$ ]]; then
  (
    mkdir -p "$t/no-ps"
    cat > "$t/no-ps/ps" <<'EOF'
#!/usr/bin/env bash
printf x > "$PID_LIVE_PS_CALLS"
exit 97
EOF
    chmod +x "$t/no-ps/ps"
    export PID_LIVE_PS_CALLS="$t/pid-live-ps.calls"
    PATH="$t/no-ps:$PATH"
    export PATH
    assert_pid_live_without_ps() {
      local label="$1" pid="$2" expected="$3" actual
      : > "$PID_LIVE_PS_CALLS"
      if pid_live "$pid"; then actual=live; else actual=dead; fi
      [[ ! -s "$PID_LIVE_PS_CALLS" ]] || fail "pid_live invoked ps for $label probe"
      [[ "$actual" == "$expected" ]] || fail "pid_live classified $label as $actual"
    }
    assert_pid_live_without_ps live $$ live
    assert_pid_live_without_ps dead "$dead" dead
    assert_pid_live_without_ps zombie "$z" dead
  )
fi

a="$(pid_start_id $$)"; b="$(pid_start_id "$child")"
[[ $a =~ ^[0-9]+$ && $b =~ ^[0-9]+$ ]] || fail "start ids not numeric: '$a' '$b'"
[[ "$(pid_start_id $$)" == "$a" ]] || fail 'start id of one pid changed between calls'
! pid_start_id "$dead" >/dev/null 2>&1 || fail 'start id of a dead pid succeeded'
[[ -z "$(pid_start_id "$dead" 2>&1 || true)" ]] || fail 'start id of a dead pid printed something'
sleep 1.1; spawn sleep 60
[[ "$(pid_start_id $!)" != "$b" ]] || fail 'two processes started 1s apart share a start id'

id="$(host_boot_id)"
[[ -n $id && "$(host_boot_id)" == "$id" ]] || fail 'boot id empty or unstable'

mkdir -p "$t/wt/a/b" "$t/wt/ab"; wt="$(cd "$t/wt" && pwd -P)"
spawn "$BASH" -c 'cd "$1" && exec sleep 60' _ "$wt/a/b"; inner=$!
spawn "$BASH" -c 'cd "$1" && exec sleep 60' _ "$wt/ab"; sibling=$!
has() { [[ " $(pids_with_cwd_under "$1" | tr '\n' ' ') " == *" $2 "* ]]; }
for _ in $(seq 50); do has "$wt" "$inner" && has "$wt" "$sibling" && break; sleep 0.1; done
has "$wt/a" "$inner" || fail 'process below DIR not found'
has "$wt/a/" "$inner" || fail 'trailing slash on DIR not accepted'
! has "$wt/a" "$sibling" || fail 'sibling dir with the same prefix matched'
[[ -z "$(pids_with_cwd_under "$wt/a/b/c")" ]] || fail 'a directory nobody sits in matched'
pids_with_cwd_under "$wt/nothing" || fail 'no match must still return 0'

if [[ -d /proc/$$ ]]; then
  [[ "$(host_boot_id)" == "$(cat /proc/sys/kernel/random/boot_id)" ]] || fail 'boot id differs from the file the engine read'
  # A comm holding ") " and spaces: the helpers must split after the LAST ") ".
  odd=; cp "$(type -P sleep)" "$t/a) 1 (b" && "$t/a) 1 (b" 0 2>/dev/null && { spawn "$t/a) 1 (b" 60; odd=$!; } # not for a multi-call sleep
  for p in $$ "$child" ${odd:+"$odd"} "$z"; do
    [[ "$(pid_start_id "$p")" == "$(old_start "$p")" ]] || fail "start id of $p differs from the old inline parse"
    if pid_live "$p"; then old_running "$p" || fail "pid_live and the old check disagree on $p"; else ! old_running "$p" || fail "pid_live and the old check disagree on $p"; fi
  done
  [[ -z $odd || "$(pid_start_id "$odd")" =~ ^[0-9]+$ ]] || fail 'odd comm broke the start id'
fi

# ---- Part 2: macOS branch forced on any OS, with fake ps, sysctl and lsof ----
cat > "$t/fakebin/ps" <<'EOF'
#!/usr/bin/env bash
# fake ps: ps -o FIELD= -p PID prints the contents of $FAKE_PS_DIR/PID.FIELD; unknown pid: no output, rc 1
[[ "$1" == -o && "$2" == *= && "$3" == -p ]] || { echo "fake ps: unexpected args: $*" >&2; exit 2; }
f="$FAKE_PS_DIR/$4.${2%=}"; [[ -f $f ]] || exit 1; cat "$f"
EOF
printf '#!/usr/bin/env bash\n[[ "$*" == "-n kern.bootsessionuuid" ]] || exit 2\necho 7B0C1D2E-0000-4000-8000-ABCDEF012345\n' > "$t/fakebin/sysctl"
printf '#!/usr/bin/env bash\n[[ "$*" == "-a -d cwd -Fpn" ]] || exit 2\ncat "$FAKE_LSOF_OUT"\n' > "$t/fakebin/lsof"
chmod +x "$t/fakebin/"*
cat > "$t/lsof.out" <<'EOF'
p101
n/work/a
p102
n/work/a/sub
p103
n/work/ab
p104
n/other
EOF
darwin() { # run a snippet with proc.sh sourced as on macOS and the fakes first on PATH
  env "PATH=$t/fakebin:$PATH" "FAKE_PS_DIR=$t/ps" "FAKE_LSOF_OUT=$t/lsof.out" TZ=UTC \
    "$BASH" -u -c 'OSTYPE=darwin24.0; source "$1/proc.sh"; eval "$2"' _ "$engine" "$1"
}
cat > "$t/fakebin/python3" <<'EOF'
#!/usr/bin/env bash
[[ "${1##*/}" == hostinfo.py ]] || exit 2
printf '%s\n' "$2" >> "$HOSTINFO_CALLS"
case "$2" in
  mem_avail_mb) printf '6144\n' ;;
  load1) printf '0.875\n' ;;
  ncpu) printf '8\n' ;;
  cpu_busy_pct) printf '30\n' ;;
  mem_pressure_pct) printf '25.9\n' ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$t/fakebin/python3"
HOSTINFO_CALLS="$t/hostinfo.calls"
export HOSTINFO_CALLS
hostinfo_output="$(darwin 'printf "%s\n" "$(host_mem_avail_mb)" "$(host_load1)" "$(host_ncpu)" "$(host_cpu_busy_pct)" "$(host_mem_pressure_pct)"')"
[[ "$hostinfo_output" == $'6144\n0.875\n8\n30\n25' ]] || fail "macOS host helpers returned '$hostinfo_output'"
[[ "$(cat "$HOSTINFO_CALLS")" == $'mem_avail_mb\nload1\nncpu\ncpu_busy_pct\nmem_pressure_pct' ]] || fail 'macOS host helpers did not use hostinfo subcommands'
printf 'MemAvailable: 3145728 kB\n' > "$t/override-meminfo"
printf '1.25 2.00 3.00 1/1 1\n' > "$t/override-loadavg"
printf 'some 0\nfull avg10=7.75 avg60=6.00 avg300=5.00 total=1\n' > "$t/override-pressure"
export AGENT_DISPATCH_MEMINFO_FILE="$t/override-meminfo"
export AGENT_DISPATCH_LOADAVG_FILE="$t/override-loadavg"
export LUNA_PROC_PSI_MEMORY="$t/override-pressure"
override_output="$(darwin 'printf "%s\n" "$(host_mem_avail_mb "$AGENT_DISPATCH_MEMINFO_FILE")" "$(host_load1 "$AGENT_DISPATCH_LOADAVG_FILE")" "$(host_mem_pressure_pct "$LUNA_PROC_PSI_MEMORY")"')"
[[ "$override_output" == $'3072\n1.25\n7' ]] || fail "host test overrides returned '$override_output'"
[[ "$(cat "$HOSTINFO_CALLS")" == $'mem_avail_mb\nload1\nncpu\ncpu_busy_pct\nmem_pressure_pct' ]] || fail 'host test overrides did not take priority'
unset AGENT_DISPATCH_MEMINFO_FILE AGENT_DISPATCH_LOADAVG_FILE LUNA_PROC_PSI_MEMORY HOSTINFO_CALLS
live=$$
printf 'S+\n' > "$t/ps/$live.stat"
darwin "pid_live $live" || fail 'macOS: S+ not live'
printf ' Ss  \n' > "$t/ps/$live.stat"
darwin "pid_live $live" || fail 'macOS: padded Ss not live'
for st in Z Z+; do printf '%s\n' "$st" > "$t/ps/$live.stat"; ! darwin "pid_live $live" || fail "macOS: $st reported live"; done
rm "$t/ps/$live.stat"
! darwin "pid_live $live" || fail 'macOS: pid ps does not know reported live'
printf 'S\n' > "$t/ps/$dead.stat"
! darwin "pid_live $dead" || fail 'macOS: dead pid reported live'
! darwin "pid_live abc" || fail 'macOS: non-numeric pid reported live'

printf 'Thu Oct 29 12:00:00 2026\n' > "$t/ps/$live.lstart"
[[ "$(darwin "pid_start_id $live")" == 1793275200 ]] || fail "macOS: start id of 12:00:00 UTC is '$(darwin "pid_start_id $live")', wanted 1793275200"
printf 'Sun Nov  1 08:05:09 2026\n' > "$t/ps/$live.lstart"
[[ "$(darwin "pid_start_id $live")" == 1793520309 ]] || fail 'macOS: single-digit day with two spaces not parsed'
rm "$t/ps/$live.lstart"
out="$(darwin "pid_start_id $live" || true)"; [[ -z $out ]] || fail 'macOS: unknown pid printed a start id'
! darwin "pid_start_id $live" || fail 'macOS: unknown pid start id succeeded'

[[ "$(darwin host_boot_id)" == 7B0C1D2E-0000-4000-8000-ABCDEF012345 ]] || fail 'macOS: boot id not from sysctl'

[[ "$(darwin 'process_cwds | tr "\0" "\n"')" == $'101\t/work/a\n102\t/work/a/sub\n103\t/work/ab\n104\t/other' ]] || fail 'macOS: process_cwds record format'
got() { darwin "pids_with_cwd_under $1" | tr '\n' ' '; }
[[ "$(got /work/a)" == '101 102 ' ]] || fail "macOS: /work/a -> '$(got /work/a)'"
[[ "$(got /work/a/)" == '101 102 ' ]] || fail 'macOS: trailing slash'
[[ "$(got /work)" == '101 102 103 ' ]] || fail 'macOS: /work'
[[ "$(got /)" == '101 102 103 104 ' ]] || fail 'macOS: /'
[[ -z "$(got /nope)" ]] || fail 'macOS: /nope matched'
darwin 'pids_with_cwd_under /nope' || fail 'macOS: no match must still return 0'

echo 'proc.test.sh: PASS'
