#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
FEEDER_SRC="$SCRIPT_DIR/feeder.sh"
WORKER_SCRATCH_ROOT="$ZF_AGENT_TEST_ROOT/scratch"
export WORKER_SCRATCH_ROOT
S="$WORKER_SCRATCH_ROOT"
F="$S/factory"
L="$S/luna"
mkdir -p "$F" "$L"
FAKE_BIN="$ZF_AGENT_TEST_ROOT/bin"
FAKE_GH_LOG="$ZF_AGENT_TEST_ROOT/gh.log"
mkdir -p "$FAKE_BIN"
export FAKE_GH_LOG
ZF_ENGINE_DIR="$ZF_AGENT_TEST_ROOT/engine"
mkdir -p "$ZF_ENGINE_DIR/bin"
export ZF_ENGINE_DIR
cat > "$ZF_ENGINE_DIR/bin/zf-issue-transition" <<'EOF'
#!/usr/bin/env bash
printf 'transition %s\n' "$*" >> "$FAKE_GH_LOG"
[[ ${FAKE_GH_FAIL_READY:-0} != 1 ]]
EOF
chmod +x "$ZF_ENGINE_DIR/bin/zf-issue-transition"
cat > "$FAKE_BIN/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
case "$1 ${2:-}" in
  'issue list')
    if [[ ${FAKE_GH_FAIL_READY:-0} == 1 ]]; then
      printf '991023\tpipeline-system\tReady label failure fixture\n'
    else
      printf '991021\tpipeline-system\tOpen PR fixture\n991022\tpipeline-system\tNo PR fixture\n'
    fi
    ;;
  'api search/issues')
    if [[ "$*" == *'Refs #991021'* ]]; then echo 1; else echo 0; fi
    ;;
  'issue edit') ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$FAKE_BIN/gh"
export PATH="$FAKE_BIN:$PATH"
gh() { "$FAKE_BIN/gh" "$@"; }
source <(sed '/^tick=0/,$d' "$FEEDER_SRC")
intake
grep -Fq 'issue list -R ZenoWangzy/zenoforge' "$FAKE_GH_LOG"
grep -Fq 'repo:ZenoWangzy/zenoforge' "$FAKE_GH_LOG"
grep -qx '991021 open PR' "$F/.intake-excluded"
grep -qx 'opt-i991022 991022 -' "$F/queue.txt"
grep -Fq 'api search/issues -X GET -f q=' "$FAKE_GH_LOG"
grep -Fq 'Refs #991021' "$FAKE_GH_LOG"
[[ "$(grep -c '^api search/issues ' "$FAKE_GH_LOG")" == 2 ]]
ready_line=$(grep -nF 'transition 991022 ready-for-agent factory-refill' "$FAKE_GH_LOG" | cut -d: -f1)
opt_line=$(grep -nF 'issue edit 991022 ' "$FAKE_GH_LOG" | grep -F -- '--add-label opt-lane' | cut -d: -f1)
[[ -n "$ready_line" && -n "$opt_line" && "$ready_line" -lt "$opt_line" ]]
grep -Fq 'issue edit 991022 ' "$FAKE_GH_LOG"
! grep -Fq 'issue edit 991021 ' "$FAKE_GH_LOG"
! grep -Fq 'pr list --search' "$FAKE_GH_LOG"
export FAKE_GH_FAIL_READY=1
intake
grep -Fq 'exclude #991023: ready-for-agent transition failed' "$F/intake.log"
! grep -q '^opt-i991023 ' "$F/queue.txt"
! grep -F 'issue edit 991023 ' "$FAKE_GH_LOG" | grep -Fq -- '--add-label opt-lane'

identity_home="$ZF_AGENT_TEST_ROOT/identity-home"
identity_state="$ZF_AGENT_TEST_ROOT/identity-state"
identity_config="$identity_home/factories.json"
identity_gh_log="$ZF_AGENT_TEST_ROOT/identity-gh.log"
mkdir -p "$identity_home" "$identity_state/scratch/factory" "$identity_state/scratch/luna"
jq -n --arg state "$identity_state" \
  '{schema_version:1,factories:[{name:"alpha",target_repository:"owner/alpha-target",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"candidate",state_root:$state,control_record:($state+"/PAUSE")}]}' \
  > "$identity_config"
(
  unset WORKER_SCRATCH_ROOT FAKE_GH_FAIL_READY
  export AGENT_HOME="$identity_home" ZF_FACTORY_CONFIG_FILE="$identity_config" ZF_FACTORY_NAME=alpha FAKE_GH_LOG="$identity_gh_log"
  source <(sed '/^tick=0/,$d' "$FEEDER_SRC")
  intake
)
grep -Fq 'issue list -R ZenoWangzy/zenoforge' "$identity_gh_log"
grep -Fq 'repo:ZenoWangzy/zenoforge' "$identity_gh_log"
grep -Fq 'factory=alpha' "$identity_state/scratch/factory/intake.log"
echo 'feeder.test.sh: ok'
