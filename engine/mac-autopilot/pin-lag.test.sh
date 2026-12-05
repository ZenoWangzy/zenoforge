#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pin-lag-test.XXXXXX"); trap 'rm -rf "$tmp" "$test_env_root"' EXIT
fail() { echo "pin-lag.test.sh: $*" >&2; exit 1; }
source "$here/pin-lag.sh"
st=$tmp/stamp

# pure function: match clears, first sight records, limit reports, a pin resets the clock
echo "old 1" > "$st"
pin_lag_check a a "$st" 100 1800 && fail 'match must not report'; [[ ! -e $st ]] || fail 'match must clear the stamp'
pin_lag_check a b "$st" 100 1800 && fail 'first sight must not report'; [[ $(cat "$st") == "a 100" ]] || fail "first sight stamp: $(cat "$st")"
pin_lag_check a c "$st" 1899 1800 && fail 'under the limit must not report'; [[ $(cat "$st") == "a 100" ]] || fail 'main moving must not reset the clock'
lag=$(pin_lag_check a c "$st" 1900 1800) || fail 'at the limit must report'; [[ $lag == 1800 ]] || fail "lag $lag"
pin_lag_check b c "$st" 2000 1800 && fail 'a new last must restart the clock'; [[ $(cat "$st") == "b 2000" ]] || fail 'new last stamp'

# bell wiring: skip without state, skip on --check-only, event once past the limit
git init -q --bare "$tmp/origin.git"; git init -q --initial-branch=main "$tmp/root"
git -C "$tmp/root" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m one
git -C "$tmp/root" remote add origin "$tmp/origin.git"; git -C "$tmp/root" push -q origin main
main=$(git -C "$tmp/root" rev-parse HEAD)
pin_clone_repo="$tmp/home/clones/pz-zf-review-verdict-clobber"
pin_clone="$pin_clone_repo/engine"
pin_engine_dir="$tmp/agent/engine-live"
neutral_engine_dir="$tmp/default-home/.zenoforge/engine-live"
test_home=$HOME
mkdir -p "$pin_clone" "$pin_engine_dir" "$neutral_engine_dir" "$tmp/home"
cat > "$pin_clone/engine-pin.sh" <<'PIN'
#!/usr/bin/env bash
exit 2
PIN
cat > "$pin_engine_dir/engine-pin.sh" <<'PIN'
#!/usr/bin/env bash
case "${1:-}" in
  report) printf '%s\n' "$AGENT_HOME" > "$PIN_HOME_CAPTURE"; printf '{"requested_selector":"%s","active_sha":"%s"}\n' "$PIN_REQUESTED" "$PIN_ACTIVE" ;;
  resolve) [[ "$2" != stable ]] || { printf '%s\n' "$PIN_DESIRED"; exit 0; }; printf '%s\n' "$2" ;;
  *) exit 2 ;;
esac
PIN
cp "$pin_engine_dir/engine-pin.sh" "$neutral_engine_dir/engine-pin.sh"
unset ZF_ENGINE_DIR
ZF_AUTO_PIN_CLONE="$pin_clone_repo"; export ZF_AUTO_PIN_CLONE
events=(); add_event() { events+=("$1 $2"); msg=$3; }
ROOT=$tmp/nonexistent A=$tmp ZF_AUTO_PIN_HOME=$tmp/home CHECK_ONLY=0 now=100
HOME="$tmp/default-home"; export HOME
mkdir -p "$HOME/.local"
ln -s "$test_home/.local/lib" "$HOME/.local/lib"
unset AGENT_HOME ZF_HOME ZF_ENGINE_PIN_LEGACY_NAMESPACE
PIN_HOME_CAPTURE="$tmp/pin-home-capture"; export PIN_HOME_CAPTURE
mkdir -p "$tmp/home"
auto_pin_scan; ((${#events[@]} == 0)) && [[ ! -e $tmp/auto-pin-lag.stamp ]] || fail 'absent state must skip'
pin_active=$(printf 'a%.0s' {1..40})
pin_desired=$(printf 'b%.0s' {1..40})
PIN_REQUESTED=stable PIN_ACTIVE="$pin_active" PIN_DESIRED="$pin_desired"; export PIN_REQUESTED PIN_ACTIVE PIN_DESIRED
echo '10:00:00 PINNED deadbeef0000 committed=x' > "$tmp/home/auto-pin.log"
CHECK_ONLY=1 auto_pin_scan; [[ ! -e $tmp/auto-pin-lag.stamp ]] || fail '--check-only must not write'
auto_pin_scan; ((${#events[@]} == 0)) || fail 'first sight raised'
[[ "$(cat "$PIN_HOME_CAPTURE")" == "$tmp/default-home/.zenoforge" ]] || fail 'default agent home'
now=2000 auto_pin_scan; [[ ${events[*]} == 'high auto-pin-stalled' && "$msg" == *"selected=stable active=${pin_active:0:12} desired=${pin_desired:0:12}"* ]] \
  || fail "events: ${events[*]:-none} | ${msg:-none}"
events=(); PIN_ACTIVE="$pin_desired"; export PIN_ACTIVE; echo "10:00:00 PINNED ${main:0:12} committed=x" > "$tmp/home/auto-pin.log"; now=3000 auto_pin_scan
((${#events[@]} == 0)) && [[ ! -e $tmp/auto-pin-lag.stamp ]] || fail 'caught up must clear'
zf_home="$tmp/explicit-zf-home"
mkdir -p "$zf_home/engine-live"
cp "$pin_engine_dir/engine-pin.sh" "$zf_home/engine-live/engine-pin.sh"
ZF_HOME="$zf_home" ZF_ENGINE_PIN_LEGACY_NAMESPACE=explicit auto_pin_scan
[[ "$(cat "$PIN_HOME_CAPTURE")" == "$zf_home" ]] || fail 'ZF_HOME precedence'
namespace_home="$HOME/.explicit-agent"
mkdir -p "$namespace_home/engine-live"
cp "$pin_engine_dir/engine-pin.sh" "$namespace_home/engine-live/engine-pin.sh"
ZF_ENGINE_PIN_LEGACY_NAMESPACE=explicit auto_pin_scan
[[ "$(cat "$PIN_HOME_CAPTURE")" == "$namespace_home" ]] || fail 'legacy namespace override'
AGENT_HOME="$tmp/agent" ZF_HOME="$zf_home" ZF_ENGINE_PIN_LEGACY_NAMESPACE=explicit auto_pin_scan
[[ "$(cat "$PIN_HOME_CAPTURE")" == "$tmp/agent" ]] || fail 'AGENT_HOME precedence'

# failed pins: PINNED then 3 PIN-FAILED alerts on the first scan, naming the count and first failed SHA; 1 does not
mkdir -p "$tmp/fail/home"; A=$tmp/fail; ZF_AUTO_PIN_HOME=$tmp/fail/home; events=(); now=100
add_event() { events+=("$1 $2"); msg=$3; }
PIN_ACTIVE="$pin_desired"; export PIN_ACTIVE
printf '%s\n' '10:00:00 PINNED aaaaaaaaaaaa committed=x' '10:05:00 PIN-FAILED bbbbbbbbbbbb log=/h/bbbb.log' \
  '10:10:00 PIN-FAILED cccccccccccc log=/h/cccc.log' '10:15:00 PIN-FAILED dddddddddddd log=/h/dddd.log' > "$tmp/fail/home/auto-pin.log"
auto_pin_scan; [[ ${events[*]} == 'high auto-pin-failing' && $msg == *'auto-pin-failing: 3 PIN-FAILED since the last pin aaaaaaaaaaaa; first failed bbbbbbbbbbbb; log /h/bbbb.log'* \
  && $msg == *"selected=stable active=${pin_desired:0:12}"* ]] \
  || fail "failing alert: ${events[*]:-none} | $msg"
events=(); printf '%s\n' '10:00:00 PINNED aaaaaaaaaaaa committed=x' '10:05:00 PIN-FAILED bbbbbbbbbbbb log=/h/bbbb.log' > "$tmp/fail/home/auto-pin.log"
auto_pin_scan; [[ ${events[*]} != *auto-pin-failing* ]] || fail 'one PIN-FAILED must not alert'
echo "pin-lag.test.sh: ok"
