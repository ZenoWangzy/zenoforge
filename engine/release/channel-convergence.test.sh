#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

engine_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
repo_root=$(cd -- "$engine_dir/.." && pwd -P)
channel_script="$engine_dir/release/channel.sh"
engine_sync_script="$engine_dir/engine-sync.sh"
pin_build_script="$engine_dir/pin-build.sh"
pin_script="$engine_dir/engine-pin.sh"
store="$test_env_root/channel-store.git"
release_source="$test_env_root/release-source"
artifact_root="$test_env_root/published-engine-artifacts"

cleanup_channel_convergence_test() {
  chmod -R u+w -- "$test_env_root" 2>/dev/null || :
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_channel_convergence_test EXIT

resolve_for() {
  AGENT_HOME="$test_env_root/$1" ZF_STATE_HOME="$test_env_root/$1/state" \
    ZF_BUILD_ENGINE="$2" bash "$pin_script" desired <<<'{"engine":"ignored"}'
}

selection_for() {
  AGENT_HOME="$test_env_root/$1" ZF_STATE_HOME="$test_env_root/$1/state" \
    ZF_BUILD_ENGINE="$2" bash "$pin_script" selection
}

resolve_config_for() {
  AGENT_HOME="$test_env_root/$1" ZF_STATE_HOME="$test_env_root/$1/state" \
    bash "$pin_script" desired <<<"{\"engine\":\"$2\"}"
}

selection_config_for() {
  AGENT_HOME="$test_env_root/$1" ZF_STATE_HOME="$test_env_root/$1/state" \
    bash "$pin_script" selection <<<"{\"engine\":\"$2\"}"
}

assert_channel_rejected() {
  local selector=$1 operation=$2 reason
  shift 2
  if reason=$("$@" 2>&1 >/dev/null); then
    printf 'channel-convergence.test.sh: %s accepted selector %s\n' "$operation" "$selector" >&2
    exit 1
  fi
  [[ "$reason" == *"unknown channel '$selector'"* ]] || {
    printf 'channel-convergence.test.sh: %s rejection did not name selector %s: %s\n' "$operation" "$selector" "$reason" >&2
    exit 1
  }
}

mkdir -p "$release_source/.agents/skills"
git -C "$repo_root" archive HEAD engine | tar -x -C "$release_source"
while IFS= read -r -d '' skill_dir; do
  [[ -f "$skill_dir/SKILL.md" ]] || continue
  cp -a -- "$skill_dir" "$release_source/.agents/skills/"
done < <(find "$repo_root/.agents/skills" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)
git -C "$release_source" init -q --initial-branch=main
git -C "$release_source" config user.name 'release fixture'
git -C "$release_source" config user.email 'release-fixture@example.invalid'
git -C "$release_source" add -A
git -C "$release_source" commit -qm 'stable engine fixture'
stable=$(git -C "$release_source" rev-parse HEAD)
printf 'promoted engine fixture\n' > "$release_source/engine/release-convergence-fixture"
git -C "$release_source" add engine/release-convergence-fixture
git -C "$release_source" commit -qm 'promoted engine fixture'
promoted=$(git -C "$release_source" rev-parse HEAD)

for sha in "$stable" "$promoted"; do
  bash "$pin_build_script" --artifact-build "$release_source" "$sha" --out "$artifact_root" >/dev/null
done

git init --bare -q "$store"
export ZF_ENGINE_CHANNEL_REMOTE="$store"
ZF_STATE_HOME="$test_env_root/channel-admin-state" bash "$channel_script" init "$stable" "$promoted" 'initialize convergence fixture'

hosts=(host-a host-b)
factories=(channel-factory exact-factory)
declare -A target_heads

configure_factory() {
  local host="$1" factory="$2" state="$3" repository="$4" selector="$5"
  local target="$state/checkout"
  mkdir -p "$target/.zenoforge/build" "$state/engine-versions"
  git -C "$target" init -q --initial-branch=main
  git -C "$target" remote add origin "git@github.com:$repository.git"
  jq -n --arg engine "$selector" --arg hook '.zenoforge/build/install.sh' '{engine:$engine,hook:$hook}' \
    > "$target/.zenoforge/build.json"
  cat > "$target/.zenoforge/build/install.sh" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s %s\n' "$ZF_ENGINE_SELECTION" "$ZF_BUILD_ENGINE" >> "$AGENT_HOME/installer.calls"
exec bash "$ZF_ENGINE_SYNC_SCRIPT" --rollback "$ZF_BUILD_ENGINE"
HOOK
  chmod +x "$target/.zenoforge/build/install.sh"
  git -C "$target" add .zenoforge
  git -C "$target" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm 'factory target fixture'
  target_heads["$host/$factory"]=$(git -C "$target" rev-parse HEAD)
  printf 'control:%s:%s\n' "$host" "$factory" > "$state/PAUSE"
  cp -a "$artifact_root/$stable" "$artifact_root/$promoted" "$state/engine-versions/"
  ln -s "engine-versions/$stable/engine" "$state/engine-live"
}

for host in "${hosts[@]}"; do
  host_root="$test_env_root/$host"
  channel_state="$host_root/channel-state"
  exact_state="$host_root/exact-state"
  configure_factory "$host" channel-factory "$channel_state" example-maintainer/channel-target stable
  configure_factory "$host" exact-factory "$exact_state" example-maintainer/exact-target "$stable"
  mkdir -p "$host_root"
  jq -n --arg channel_state "$channel_state" --arg exact_state "$exact_state" --arg stable "$stable" \
    '{schema_version:1,factories:[
      {name:"channel-factory",target_repository:"example-maintainer/channel-target",issue_tracker:{provider:"github",repository:"example-owner/engine-fixture"},engine_selector:"stable",state_root:$channel_state,control_record:($channel_state+"/PAUSE")},
      {name:"exact-factory",target_repository:"example-maintainer/exact-target",issue_tracker:{provider:"github",repository:"example-owner/engine-fixture"},engine_selector:$stable,state_root:$exact_state,control_record:($exact_state+"/PAUSE")}]}' \
    > "$host_root/factories.json"
done

sync_factory() {
  local host="$1" factory="$2" host_root="$test_env_root/$1"
  env HOME="$test_env_root/home" AGENT_HOME="$host_root" ZF_REPO=example-owner/engine-fixture \
    ZF_FACTORY_CONFIG_FILE="$host_root/factories.json" \
    ZF_FACTORY_NAME="$factory" ZF_HOST_ID="$host" ZF_ENGINE_SYNC_SCRIPT="$engine_sync_script" \
    ZF_ENGINE_CHANNEL_REMOTE="$store" bash "$engine_sync_script" --converge >/dev/null
}

active_sha() {
  local state="$1"
  AGENT_HOME="$state" ZF_STATE_HOME="$state" ZF_ENGINE_LIVE="$state/engine-live" \
    bash "$engine_dir/engine-pin.sh" current
}

assert_active() {
  local host="$1" factory="$2" expected="$3" state selection active
  case "$factory" in
    channel-factory) state="$test_env_root/$host/channel-state"; selection=stable ;;
    exact-factory) state="$test_env_root/$host/exact-state"; selection="$stable" ;;
  esac
  active=$(active_sha "$state")
  [[ "$active" == "$expected" ]] || {
    printf 'channel-convergence.test.sh: %s on %s active %s, expected %s\n' "$factory" "$host" "$active" "$expected" >&2
    exit 1
  }
  grep -Fqx "$selection $expected" "$state/installer.calls" || {
    printf 'channel-convergence.test.sh: %s on %s did not pass selector %s and SHA %s to its installer\n' \
      "$factory" "$host" "$selection" "$expected" >&2
    exit 1
  }
  grep -Fqx "engine_sha=$stable" "$state/engine-versions/$stable/BUILD-INFO" || {
    printf 'channel-convergence.test.sh: %s on %s lost the prior active artifact\n' "$factory" "$host" >&2
    exit 1
  }
}

converge_all() {
  local channel_sha="$1" host factory state target
  for host in "${hosts[@]}"; do
    for factory in "${factories[@]}"; do
      sync_factory "$host" "$factory"
      if [[ "$factory" == channel-factory ]]; then
        assert_active "$host" "$factory" "$channel_sha"
      else
        assert_active "$host" "$factory" "$stable"
      fi
      case "$factory" in
        channel-factory) state="$test_env_root/$host/channel-state" ;;
        exact-factory) state="$test_env_root/$host/exact-state" ;;
      esac
      target="$state/checkout"
      [[ -z "$(git -C "$target" status --porcelain)" && "$(git -C "$target" rev-parse HEAD)" == "${target_heads[$host/$factory]}" \
        && "$(git -C "$target" remote get-url origin)" != "$store" ]] || {
        printf 'channel-convergence.test.sh: %s on %s changed its target repository\n' "$factory" "$host" >&2
        exit 1
      }
      [[ "$(cat "$state/PAUSE")" == "control:$host:$factory" ]] || {
        printf 'channel-convergence.test.sh: %s on %s changed its control state\n' "$factory" "$host" >&2
        exit 1
      }
    done
  done
}

converge_all "$stable"
ZF_STATE_HOME="$test_env_root/channel-admin-state" bash "$channel_script" promote stable "$promoted" 'promote convergence fixture'
promotion_id=$(ZF_STATE_HOME="$test_env_root/channel-admin-state" bash "$channel_script" show \
  | jq -r '[.history[] | select(.operation == "promote" and .channel == "stable")][-1].id')
converge_all "$promoted"
ZF_STATE_HOME="$test_env_root/channel-admin-state" bash "$channel_script" rollback stable "$promotion_id" 'roll back convergence fixture'
converge_all "$stable"

record=$(ZF_STATE_HOME="$test_env_root/channel-admin-state" bash "$channel_script" show)
jq -e --argjson id "$promotion_id" --arg from "$promoted" --arg to "$stable" \
  '.channels.stable == $to
   and any(.history[]; .operation == "promote" and .to_sha == $from)
   and any(.history[]; .operation == "rollback" and .rollback_of == $id and .from_sha == $from and .to_sha == $to)' \
  <<<"$record" >/dev/null

remote_hash=$(printf '%s' "$store" | cksum)
remote_key=${remote_hash%% *}
[[ "$(git --git-dir="$store" rev-parse --is-bare-repository)" == true ]]
for host in "${hosts[@]}"; do
  channel_state="$test_env_root/$host/channel-state"
  exact_state="$test_env_root/$host/exact-state"
  channel_cache="$channel_state/release-channel/$remote_key/repo.git"
  [[ "$(git -C "$channel_cache" remote get-url origin)" == "$store" && "$store" != "$channel_state/"* ]] || {
    printf 'channel-convergence.test.sh: %s did not use the shared channel remote independently of factory state\n' "$host" >&2
    exit 1
  }
  [[ ! -e "$channel_state/hosts/$host/release-channel" ]] || {
    printf 'channel-convergence.test.sh: %s stored shared channel data in host-local state\n' "$host" >&2
    exit 1
  }
  [[ ! -e "$exact_state/release-channel" ]] || {
    printf 'channel-convergence.test.sh: exact-SHA factory on %s consulted channel state\n' "$host" >&2
    exit 1
  }
done

bad_home="$test_env_root/bad-channel-home"
channel_target="$test_env_root/host-a/channel-state/checkout"
for bad_selector in preview ../stable; do
  assert_channel_rejected "$bad_selector" 'desired pin resolution' resolve_for host-a "$bad_selector"
  assert_channel_rejected "$bad_selector" 'desired config resolution' resolve_config_for host-a "$bad_selector"
  assert_channel_rejected "$bad_selector" 'environment selector validation' selection_for host-a "$bad_selector"
  assert_channel_rejected "$bad_selector" 'config selector validation' selection_config_for host-a "$bad_selector"
  if output=$(env HOME="$test_env_root/home" AGENT_HOME="$bad_home" ZF_STATE_HOME="$bad_home/state" \
    ZF_REPO_DIR="$channel_target" ZF_CONFIG_ROOT="$channel_target/.zenoforge" ZF_ENGINE_LIVE="$bad_home/engine-live" \
    ZF_BUILD_ENGINE= ZF_ENGINE_CHANNEL="$bad_selector" ZF_ENGINE_CHANNEL_REMOTE="$store" \
    bash "$engine_sync_script" --converge 2>&1); then
    printf 'channel-convergence.test.sh: invalid selector %s reached activation\n' "$bad_selector" >&2
    exit 1
  fi
  [[ "$output" == *"engine-sync: unknown engine channel '$bad_selector'"* ]] || {
    printf 'channel-convergence.test.sh: invalid selector %s had no named refusal: %s\n' "$bad_selector" "$output" >&2
    exit 1
  }
done
assert_channel_rejected preview promotion bash "$channel_script" promote preview "$promoted" 'unknown channel'
[[ ! -e "$bad_home/engine-live" && ! -e "$bad_home/installer.calls" ]]

printf 'channel-convergence.test.sh: PASS\n'
