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

resolve_feeder_fixture_identity() {
  local configured
  configured="$(
    jq -er --arg name "$ZF_FACTORY_NAME" \
      '.factories[] | select(.name == $name) | [.issue_tracker.repository, .state_root] | @tsv' \
      "$ZF_FACTORY_CONFIG_FILE"
  )"
  IFS=$'\t' read -r ZF_FACTORY_ISSUE_REPOSITORY ZF_FACTORY_STATE_ROOT <<< "$configured"
  ZF_FACTORY_CONFIGURED=1
  ZF_FACTORY_HOST_STATE_ROOT="$ZF_FACTORY_STATE_ROOT/hosts/$ZF_HOST_ID"
}
source_feeder_fixture() {
  source <(sed -e 's/^zf_factory_resolve /resolve_feeder_fixture_identity /' -e '/^tick=0/,$d' "$FEEDER_SRC")
}

single_state="$ZF_AGENT_TEST_ROOT/single-state"
single_home="$ZF_AGENT_TEST_ROOT/single-home"
single_config="$single_home/factories.json"
mkdir -p "$single_home" "$single_state/scratch/factory"
jq -n --arg state "$single_state" \
  '{schema_version:1,factories:[{name:"single",target_repository:"owner/single-target",issue_tracker:{provider:"github",repository:"example-owner/engine-fixture"},engine_selector:"stable",state_root:$state,control_record:($state+"/PAUSE")}]}' \
  > "$single_config"
export AGENT_HOME="$single_home" ZF_HOST_ID=host-one ZF_FACTORY_CONFIG_FILE="$single_config" ZF_FACTORY_NAME=single
source_feeder_fixture
intake
grep -Fq 'issue list -R example-owner/engine-fixture' "$FAKE_GH_LOG"
grep -Fq 'repo:example-owner/engine-fixture' "$FAKE_GH_LOG"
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
identity_beta_state="$ZF_AGENT_TEST_ROOT/identity-beta-state"
identity_config="$identity_home/factories.json"
identity_alpha_gh_log="$ZF_AGENT_TEST_ROOT/identity-alpha-gh.log"
identity_beta_gh_log="$ZF_AGENT_TEST_ROOT/identity-beta-gh.log"
mkdir -p "$identity_home" "$identity_state/scratch/factory" "$identity_beta_state/scratch/factory"
jq -n --arg state "$identity_state" --arg beta "$identity_beta_state" \
  '{schema_version:1,factories:[
    {name:"alpha",target_repository:"owner/alpha-target",issue_tracker:{provider:"github",repository:"owner/alpha-issues"},engine_selector:"candidate",state_root:$state,control_record:($state+"/PAUSE")},
    {name:"beta",target_repository:"owner/beta-target",issue_tracker:{provider:"github",repository:"owner/beta-issues"},engine_selector:"stable",state_root:$beta,control_record:($beta+"/PAUSE")}
  ]}' \
  > "$identity_config"
(
  unset WORKER_SCRATCH_ROOT FAKE_GH_FAIL_READY
  export AGENT_HOME="$identity_home" ZF_HOST_ID=host-one ZF_FACTORY_CONFIG_FILE="$identity_config" ZF_FACTORY_NAME=alpha FAKE_GH_LOG="$identity_alpha_gh_log"
  source_feeder_fixture
  intake
)
grep -Fq 'issue list -R owner/alpha-issues --label ' "$identity_alpha_gh_log"
[[ "$(grep -Fc 'api search/issues -X GET -f q=repo:owner/alpha-issues is:pr is:open ' "$identity_alpha_gh_log")" == 2 ]]
[[ "$(grep -c '^api search/issues ' "$identity_alpha_gh_log")" == 2 ]]
! grep -Fq 'owner/beta-issues' "$identity_alpha_gh_log"
grep -Fq 'issue edit 991022 -R owner/alpha-issues --add-label opt-lane' "$identity_alpha_gh_log"
grep -Fq 'factory=alpha' "$identity_state/scratch/factory/intake.log"
grep -qx 'opt-i991022 991022 -' "$identity_state/scratch/factory/queue.txt"
(
  unset WORKER_SCRATCH_ROOT FAKE_GH_FAIL_READY
  export AGENT_HOME="$identity_home" ZF_HOST_ID=host-one ZF_FACTORY_CONFIG_FILE="$identity_config" ZF_FACTORY_NAME=beta FAKE_GH_LOG="$identity_beta_gh_log"
  source_feeder_fixture
  intake
)
grep -Fq 'issue list -R owner/beta-issues --label ' "$identity_beta_gh_log"
[[ "$(grep -Fc 'api search/issues -X GET -f q=repo:owner/beta-issues is:pr is:open ' "$identity_beta_gh_log")" == 2 ]]
[[ "$(grep -c '^api search/issues ' "$identity_beta_gh_log")" == 2 ]]
! grep -Fq 'owner/alpha-issues' "$identity_beta_gh_log"
grep -Fq 'issue edit 991022 -R owner/beta-issues --add-label opt-lane' "$identity_beta_gh_log"
grep -qx 'opt-i991022 991022 -' "$identity_beta_state/scratch/factory/queue.txt"
[[ -d "$identity_state/hosts/host-one/scratch/luna" ]]

recovery_root="$ZF_AGENT_TEST_ROOT/queue-recovery"
recovery_queue="$recovery_root/scratch/factory"
mkdir -p "$recovery_queue" "$recovery_root/hosts/one/scratch/factory" "$recovery_root/hosts/two/scratch/factory"
printf '%s\n' 'opt-i991024 991024 -' > "$recovery_queue/queue.txt"
: > "$recovery_queue/.opt-seen"
: > "$recovery_root/hosts/one/scratch/factory/.opt-seen"
: > "$recovery_root/hosts/two/scratch/factory/.opt-seen"
recovery_launch_log="$ZF_AGENT_TEST_ROOT/recovery-launch.log"
cat > "$recovery_queue/launch.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s %s\n' "$FACTORY_HOST_ID" "$2" >> "$FAKE_LAUNCH_LOG"
[[ "$FAKE_LAUNCH_STATUS" == 0 ]]
EOF
chmod +x "$recovery_queue/launch.sh"
F="$recovery_queue" S="$recovery_root/hosts/one/scratch" ZF_FACTORY_NAME=alpha \
  FAKE_LAUNCH_LOG="$recovery_launch_log" FACTORY_HOST_ID=one FAKE_LAUNCH_STATUS=1 dispatch_queued || :
grep -qx 'opt-i991024 991024 -' "$recovery_queue/queue.txt"
grep -Fq 'factory=alpha launch refused for opt-i991024 #991024; queue row retained' "$recovery_queue/intake.log"
F="$recovery_queue" S="$recovery_root/hosts/two/scratch" ZF_FACTORY_NAME=alpha \
  FAKE_LAUNCH_LOG="$recovery_launch_log" FACTORY_HOST_ID=two FAKE_LAUNCH_STATUS=0 dispatch_queued
[[ ! -s "$recovery_queue/queue.txt" ]]
[[ "$(wc -l < "$recovery_launch_log")" == 2 ]]
F="$recovery_queue" S="$recovery_root/hosts/one/scratch" ZF_FACTORY_NAME=alpha \
  FAKE_LAUNCH_LOG="$recovery_launch_log" FACTORY_HOST_ID=one FAKE_LAUNCH_STATUS=0 dispatch_queued
[[ "$(wc -l < "$recovery_launch_log")" == 2 ]]
echo 'feeder.test.sh: ok'
