#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="${FORMAL_REPO_DIR:-$(cd -- "$HERE/../../.." && pwd -P)}"
CHANNEL="$ROOT/engine/release/channel.sh"
PIN_VECTA="$ROOT/tools/pin-vecta.sh"
T="$test_env_root/replay"
mkdir -p "$T/shim" "$T/bin"
REAL_GIT="$(command -v git)"
export REAL_GIT
STORE="$T/store.git"
git init --bare -q "$STORE"
export ZF_ENGINE_CHANNEL_REMOTE="$STORE"
sha() { printf "$1%.0s" {1..40}; }
A="$(sha a)"; B="$(sha b)"; C="$(sha c)"; D="$(sha d)"
result() { echo "RESULT $1: $2"; }

cat > "$T/shim/git" <<'SHIM'
#!/usr/bin/env bash
mode="$(cat "$SHIM_MODE" 2>/dev/null || echo none)"
case " $* " in
  *" push "*)
    if [[ "$mode" == interleave && ! -e "$SHIM_DONE" ]]; then
      : > "$SHIM_DONE"
      bash "$SHIM_RIVAL" >/dev/null 2>&1 || true
    fi
    if [[ "$mode" == ack-lost || "$mode" == unknown ]]; then
      : > "$SHIM_PUSHED"
      "$REAL_GIT" "$@"
      exit 1
    fi
    ;;
  *" ls-remote "*)
    if [[ "$mode" == unknown && -e "$SHIM_PUSHED" ]]; then exit 1; fi
    ;;
esac
exec "$REAL_GIT" "$@"
SHIM
chmod +x "$T/shim/git"
export SHIM_MODE="$T/shim.mode" SHIM_DONE="$T/shim.done" SHIM_PUSHED="$T/shim.pushed"
shim() { printf '%s\n' "$1" > "$SHIM_MODE"; rm -f "$SHIM_DONE" "$SHIM_PUSHED"; }
ch() { local host=$1; shift; ZF_STATE_HOME="$T/state-$host" bash "$CHANNEL" "$@"; }
chs() { local host=$1; shift; PATH="$T/shim:$PATH" ZF_STATE_HOME="$T/state-$host" bash "$CHANNEL" "$@"; }
events() { ch main show | jq '.history | length'; }
live() { ch main resolve "$1"; }
promo_id() { ch main show | jq --arg to "$1" '[.history[] | select(.operation == "promote" and .to_sha == $to)][-1].id'; }

shim none
ch main init "$A" "$B" 'replay init' >/dev/null
ch main promote candidate "$C" 'replay promote c' >/dev/null
id_c="$(promo_id "$C")"
ch main rollback candidate "$id_c" 'replay rollback c' >/dev/null
[[ "$(live candidate)" == "$B" ]] && result rollback-restores-prior RESTORED || result rollback-restores-prior "WRONG live=$(live candidate)"
ch main promote candidate "$C" 'replay promote c again' >/dev/null
id_c="$(promo_id "$C")"

shim interleave
cat > "$T/rival.sh" <<RIVAL
#!/usr/bin/env bash
ZF_STATE_HOME="$T/state-rival" bash "$CHANNEL" rollback candidate "$id_c" 'rival rollback'
RIVAL
export SHIM_RIVAL="$T/rival.sh"
before="$(events)"
rc=0
chs main promote candidate "$D" 'replay promote d' >/dev/null 2>"$T/interleave.err" || rc=$?
after="$(events)"
last_op="$(ch main show | jq -r '.history[-1].reason')"
if (( rc == 1 )) && grep -q 'lost a concurrent write' "$T/interleave.err" && (( after == before + 1 )) && [[ "$last_op" == 'rival rollback' ]]; then
  result concurrent-promote-rollback "LOST rc=1 events=+1"
else
  result concurrent-promote-rollback "CHANGED rc=$rc events=$before->$after last=$last_op"
fi

shim ack-lost
before="$(events)"
rc=0
chs main promote candidate "$C" 'replay ack lost' >/dev/null 2>&1 || rc=$?
after="$(events)"
(( rc == 0 && after == before + 1 )) && result ack-lost SETTLED || result ack-lost "CHANGED rc=$rc events=$before->$after"

shim unknown
before="$(events)"
rc=0
chs main promote candidate "$D" 'replay unknown outcome' >/dev/null 2>&1 || rc=$?
shim none
after="$(events)"
if (( rc == 3 && after == before + 1 )); then result outcome-unknown "EXIT3-LANDED"
elif (( rc == 3 )); then result outcome-unknown "EXIT3-NOT-LANDED"
else result outcome-unknown "CHANGED rc=$rc"; fi

shim none
rm -rf "$STORE" "$T"/state-*
git init --bare -q "$STORE"
ch main init "$A" "$B" 'replay init stale' >/dev/null
ch main promote candidate "$C" 'promote c' >/dev/null
id_c="$(promo_id "$C")"
ch main promote candidate "$D" 'promote d' >/dev/null
rc=0
ch main rollback candidate "$id_c" 'stale rollback of c' >/dev/null 2>&1 || rc=$?
now="$(live candidate)"
if (( rc == 0 )) && [[ "$now" == "$B" ]]; then result stale-rollback "ACCEPTED live=initial newer-promotion-dropped"
elif (( rc != 0 )) && [[ "$now" == "$D" ]]; then result stale-rollback "REFUSED rc=$rc live=newer-promotion-kept"
else result stale-rollback "CHANGED rc=$rc live=$now"; fi

ENGINE_REPO="$T/engine"
ORIGIN="$T/engine-origin.git"
git init -q -b main "$ENGINE_REPO"
git -C "$ENGINE_REPO" config user.name replay
git -C "$ENGINE_REPO" config user.email replay@example.invalid
mkdir -p "$ENGINE_REPO/engine" "$ENGINE_REPO/.zenoforge/build"
printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"fixture"}\n' > "$ENGINE_REPO/.zenoforge/build.json"
printf '#!/usr/bin/env bash\nexit 0\n' > "$ENGINE_REPO/.zenoforge/build/engine-sync.sh"
printf 'old\n' > "$ENGINE_REPO/engine/marker"
git -C "$ENGINE_REPO" add -A && git -C "$ENGINE_REPO" commit -qm old
OLD="$(git -C "$ENGINE_REPO" rev-parse HEAD)"
printf 'new\n' > "$ENGINE_REPO/engine/marker"
git -C "$ENGINE_REPO" add -A && git -C "$ENGINE_REPO" commit -qm new
NEW="$(git -C "$ENGINE_REPO" rev-parse HEAD)"
git init -q --bare "$ORIGIN"
git -C "$ENGINE_REPO" remote add origin "$ORIGIN"
git -C "$ENGINE_REPO" push -q origin main
printf 'local\n' > "$ENGINE_REPO/engine/marker"
git -C "$ENGINE_REPO" add -A && git -C "$ENGINE_REPO" commit -qm local-only
LOCAL="$(git -C "$ENGINE_REPO" rev-parse HEAD)"

cat > "$T/bin/systemd-run" <<'STUB'
#!/usr/bin/env bash
while (($#)) && [[ "$1" != -- ]]; do shift; done
shift
exec "$@"
STUB
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' '[{"workflow_runs":[]}]'
STUB
cat > "$T/bin/engine-sync" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  --build)
    version="$5/${2:0:12}-fixture"
    mkdir -p "$version/engine" "$5/zf-pin-hash.fixture"
    : > "$version/PACK-FILES"
    printf 'zenoforge_sha=%s\n' "$2" > "$version/BUILD-INFO"
    printf '#!/usr/bin/env bash\n[[ "${PIN_PREFLIGHT_FAIL:-0}" != 1 ]]\n' > "$version/engine/engine-sync.sh"
    ;;
  --check)
    [[ "${PIN_CHECK_FAIL:-0}" != 1 ]]
    ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$T/bin/systemd-run" "$T/bin/gh" "$T/bin/engine-sync"

pin_run() {
  local name=$1 sha=$2; shift 2
  local agent="$T/agent-$name" state="$T/pin-state-$name"
  mkdir -p "$agent/engine-versions/$OLD/engine" "$state" "$T/target"
  printf 'zenoforge_sha=%s\n' "$OLD" > "$agent/engine-versions/$OLD/BUILD-INFO"
  ln -sfn "engine-versions/$OLD/engine" "$agent/engine-live"
  printf '%s\n' "$OLD" > "$state/engine-pin"
  PIN_RC=0
  env "$@" PATH="$T/bin:$PATH" GH="$T/bin/gh" AGENT_HOME="$agent" ZF_STATE_HOME="$state" ZF_LOCAL_CLONE="$ENGINE_REPO" \
    ZF_ENGINE_SYNC="$T/bin/engine-sync" ZF_ENGINE_CHANNEL_REMOTE="$STORE" \
    bash "$PIN_VECTA" "$sha" "$T/target" --engine-pin >"$T/pin-$name.out" 2>&1 || PIN_RC=$?
  PIN_FILE="$(cat "$state/engine-pin")"
}

pin_run preflight "$NEW" PIN_PREFLIGHT_FAIL=1
(( PIN_RC == 1 )) && [[ "$PIN_FILE" == "$OLD" ]] && grep -q 'build_status=0 check_status=0 preflight_status=1' "$T/pin-preflight.out" && result pin-preflight-fail "REFUSED pin=unchanged" || result pin-preflight-fail "CHANGED rc=$PIN_RC pin=${PIN_FILE:0:12}"
pin_run check "$NEW" PIN_CHECK_FAIL=1
(( PIN_RC == 1 )) && [[ "$PIN_FILE" == "$OLD" ]] && grep -q 'build_status=0 check_status=1' "$T/pin-check.out" && result pin-check-fail "REFUSED pin=unchanged" || result pin-check-fail "CHANGED rc=$PIN_RC pin=${PIN_FILE:0:12}"
pin_run unpublished "$LOCAL" PIN_NONE=1
(( PIN_RC == 2 )) && [[ "$PIN_FILE" == "$OLD" ]] && grep -q 'not published by origin' "$T/pin-unpublished.out" && result pin-unpublished "REFUSED pin=unchanged" || result pin-unpublished "CHANGED rc=$PIN_RC pin=${PIN_FILE:0:12}"
pin_run pass "$NEW" PIN_NONE=1
(( PIN_RC == 0 )) && [[ "$PIN_FILE" == "$NEW" ]] && grep -q 'result=pin-state-updated' "$T/pin-pass.out" && result pin-pass PINNED || result pin-pass "CHANGED rc=$PIN_RC pin=${PIN_FILE:0:12}"
