#!/usr/bin/env bash
# The one place that resolves where the engine lives and which repository it works on (Line B seam A1; same design as
# Zenoforge S0, engine/config.sh). Source this, do not execute it. Every default reproduces the derivation it replaced, so
# nothing changes until a variable is set. Sourcing runs no git, gh or network call; its only write is the host-id file (below).
#   ZF_HOST_ID     logical host name in published records: default = $AGENT_HOME/host-id when valid, else the sanitized short
#                     hostname, written to that file once when AGENT_HOME exists. A caller-set value wins.
#   ZF_COORD       this host's coordination switch: default = off; on uses shared Git claim refs.
#   ZF_ENGINE_DIR  the engine's own files (lib.sh, run-*.sh, night/, ...): default = the directory this file lives in.
#   ZF_REPO_DIR    the target repository the engine works on: default = two levels above the engine (the engine
#                     lives inside it today).
#   ZF_CONFIG_ROOT target-repository config overrides: default = $ZF_REPO_DIR/.zenoforge; a caller-set value wins.
#   ZF_PACK_DIR    the deployment's optional modules and data (lib-migration-gate.sh, supervise-browser-check.sh,
#                     state/risk-paths.json, ...), looked up by relative path. Default = ZF_ENGINE_DIR, where the
#                     the product pack lives today. Empty = no pack: every seam falls back to its generic default.
#   ZF_HOST_OPS_DIR root of host-owned files. Default = $AGENT_HOME/host-ops; use zf_host_ops_file to resolve a file.
#   ZF_ZCODE_BIN   the GLM (ZCode) CLI executable for review calls and hand dispatch. Not set here: zf_zcode_bin_argv()
#                     resolves it per call (env override -> config.json engine.zcode_bin -> the worker bundle bin/zc
#                     runs -> a zcode found on PATH), so every consumer shares one resolution.
#   ZF_CDP_BROWSER_LEASE_SCRIPT  the host-provided CDP lease executable; default = cdp-browser-lease.sh beside this engine.
#   ZF_WEB_ADVISOR_PROVIDER_SCRIPT  the advisor request executable in the bundled skill.
#   ZF_WEB_ADVISOR_PROVIDER_CDP_PORT  local CDP endpoint port; default = 9224.
#   ZF_WEB_ADVISOR_PROVIDER_JOB_DIR  advisor job state directory under AGENT_HOME.
#   ZF_WEB_ADVISOR_PROVIDER_UNIT_PREFIX  prefix for detached advisor job units; default = ZF_UNIT_PREFIX or zf.
#   ZF_WEB_ADVISOR_PROVIDER_TOPIC  shared topic used for advisor requests; default = pipeline-advisor.
#   ZF_WEB_ADVISOR_PROVIDER_CALL_TIMEOUT_SECONDS  bound for one synchronous request; default = 900.
#   ZF_WEB_ADVISOR_PROVIDER_JOB_TIMEOUT_SECONDS  deadline for a detached request; default = 2400.
#   ZF_WEB_ADVISOR_PROVIDER_POLL_INTERVAL_SECONDS  detached request poll interval; default = 30.
#   ZF_GH_RETRY_MAX_ATTEMPTS  maximum attempts for retryable gh reads; default = 3 (maximum = 5).
#   ZF_GH_RETRY_BACKOFF_SECONDS  base delay between retryable gh read attempts; default = 2, doubles per retry.
#   ZF_PACK_REL    where the pack's files sit inside the target repository (git show / git diff / ls-tree pathspecs, repo-relative
#                     reads such as state/incident-guards.json): default = engine. The export rewrites that default to the
#                     public engine location; a deployment whose repo keeps the pack elsewhere sets it. Node and python readers
#                     repeat the default (process.env.ZF_PACK_REL || 'engine') because they cannot see this file.
#   ZF_ENGINE_LIVE the engine the running pipeline executes: the landing queue defaults to its own directory; the
#                     lander and delivery-request default to the live checkout. Not set here.
# In a checkout these are plain shell variables; deployment settings and ZF_PACK_REL are exported, and caller overrides win.
# ZF_CONFIG_ROOT is exported so Node readers use the same config root. `env_prefix` in config.json selects the deployment
# spelling for settings that otherwise use the public ZF_ name.
#   deploy.env        beside this file, written into an immutable engine version directory when it is built (Line B): the
#                     deployment's layout and host settings, so a process with a clean environment (systemd-run) still
#                     sees them. Sourced first, before anything below reads a setting. Its lines export a variable only when
#                     the caller has not set it. A checkout has no such file, so nothing changes there.

[[ -f "$(dirname -- "${BASH_SOURCE[0]}")/deploy.env" ]] && source "$(dirname -- "${BASH_SOURCE[0]}")/deploy.env"
AGENT_HOME="${AGENT_HOME:-${ZF_HOME:-$HOME/.zenoforge}}"
[[ -n "${ZF_ENGINE_CHANNEL+x}" ]] || ZF_ENGINE_CHANNEL=
export ZF_ENGINE_CHANNEL
[[ -z "${ZF_ENGINE_CHANNEL_REMOTE+x}" ]] || export ZF_ENGINE_CHANNEL_REMOTE
if [[ -f "$AGENT_HOME/env" ]] && LC_ALL=C grep -Eq \
  "^(([^#\"']|\"[^\"]*\"|'[^']*')*(;|&&|\\|\\|))?[[:space:]]*((then|do|else)[[:space:]]+)?((export|declare|typeset|readonly)([[:space:]]+-[[:alnum:]]+)*[[:space:]]+)?([[:alpha:]_][[:alnum:]_]*=([^[:space:]\"']|\"[^\"]*\"|'[^']*')*[[:space:]]+)*[\"']?AGENT_MODEL(_[[:alnum:]_]*)?=" \
  "$AGENT_HOME/env"; then
  printf 'config.sh: credentials env (%s/env) must not set AGENT_MODEL or AGENT_MODEL_*; use model-policy.json\n' "$AGENT_HOME" >&2
  return 1 2>/dev/null || exit 1
fi
if [[ -r "$AGENT_HOME/host.env" ]]; then
  while IFS='=' read -r _zf_host_key _zf_host_value; do
    case "$_zf_host_key" in
      ZF_COORD) [[ -n "${ZF_COORD+x}" ]] || ZF_COORD="$_zf_host_value" ;;
      ZF_HOST_ID) [[ -n "${ZF_HOST_ID+x}" ]] || ZF_HOST_ID="$_zf_host_value" ;;
    esac
  done <"$AGENT_HOME/host.env"
fi

# A directory this file derived on an earlier source is not an override: a script that then loads another
# checkout's lib.sh must get that checkout's directories.
[[ "${ZF_ENGINE_DIR-}" == "${_AGENT_ENGINE_DIR_DERIVED-}" ]] && ZF_ENGINE_DIR=
[[ "${ZF_REPO_DIR-}" == "${_AGENT_REPO_DIR_DERIVED-}" ]] && ZF_REPO_DIR=
if [[ -z "${ZF_ENGINE_DIR-}" ]]; then
  # Preserve the logical path so engine-live remains visible to code opening files through ZF_ENGINE_DIR.
  ZF_ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -L)"
  _AGENT_ENGINE_DIR_DERIVED="$ZF_ENGINE_DIR"
fi
# Keep ZF_ENGINE_DIR logical so long-running loops can follow engine-live after a swap. Anything derived from the
# engine's parent belongs beside the immutable version, so resolve the engine itself physically before deriving its parent.
if _zf_engine_dir_physical="$(cd -- "$ZF_ENGINE_DIR" 2>/dev/null && pwd -P)"; then
  _zf_engine_parent_dir="$(cd -- "$_zf_engine_dir_physical/.." && pwd -P)"
else
  # Preserve the existing caller-set path behavior when an explicit engine directory cannot be resolved.
  _zf_engine_parent_dir="$(dirname -- "$ZF_ENGINE_DIR")"
fi
_zf_repo_dir_default="${ZF_REPO_DIR:-$(cd -- "$_zf_engine_parent_dir" && pwd -P)}"
if [[ -z "${ZF_CONFIG_ROOT+x}" || ( -n "${_AGENT_CONFIG_ROOT_DERIVED+x}" && "$ZF_CONFIG_ROOT" == "$_AGENT_CONFIG_ROOT_DERIVED" ) ]]; then
  ZF_CONFIG_ROOT="${ZF_REPO_DIR:-$_zf_repo_dir_default}/.zenoforge"
  _AGENT_CONFIG_ROOT_DERIVED="$ZF_CONFIG_ROOT"
  export _AGENT_CONFIG_ROOT_DERIVED
else
  unset _AGENT_CONFIG_ROOT_DERIVED
fi

# zf_env_get <name> [default] -> the prefixed value, the public ZF_ value, or the supplied default.
# A set empty value is returned unchanged, so callers keep their existing empty-value fallback rules.
zf_env_get() {
  [[ $# -ge 1 && $# -le 2 && "$1" =~ ^[A-Z][A-Z0-9_]*$ ]] || return 2
  local name="$1" prefix="" key config_file
  config_file="${ZF_CONFIG_ROOT:+$ZF_CONFIG_ROOT/config.json}"
  if [[ -n "$config_file" && -f "$config_file" ]]; then
    prefix="$(jq -r 'if type == "object" and (.env_prefix | type) == "string" then .env_prefix else "" end' \
      "$config_file" 2>/dev/null)" || prefix=""
  fi
  if [[ -n "$prefix" ]]; then
    key="${prefix}${name}"
    if [[ -n "${!key+x}" ]]; then
      printf '%s' "${!key}"
      return 0
    fi
  fi
  key="ZF_${name}"
  if [[ -n "${!key+x}" ]]; then
    printf '%s' "${!key}"
    return 0
  fi
  if [[ $# -eq 2 ]]; then
    printf '%s' "$2"
    return 0
  fi
  return 1
}

if _zf_repo_dir_resolved="$(zf_env_get REPO_DIR 2>/dev/null)"; then
  ZF_REPO_DIR="$_zf_repo_dir_resolved"
fi
if [[ -z "${ZF_REPO_DIR-}" ]]; then
  ZF_REPO_DIR="$(cd -- "$_zf_engine_parent_dir" && pwd -P)"
  _AGENT_REPO_DIR_DERIVED="$ZF_REPO_DIR"
else
  unset _AGENT_REPO_DIR_DERIVED
fi
if [[ -z "${ZF_CONFIG_ROOT+x}" || ( -n "${_AGENT_CONFIG_ROOT_DERIVED+x}" && "$ZF_CONFIG_ROOT" == "$_AGENT_CONFIG_ROOT_DERIVED" ) ]]; then
  ZF_CONFIG_ROOT="$ZF_REPO_DIR/.zenoforge"
  _AGENT_CONFIG_ROOT_DERIVED="$ZF_CONFIG_ROOT"
  export _AGENT_CONFIG_ROOT_DERIVED
else
  unset _AGENT_CONFIG_ROOT_DERIVED
fi
export ZF_CONFIG_ROOT

SUPERVISOR_HEAL_ADVISOR_RULED_AT_LEGACY_MARKER_DEFAULT='vecta-supervisor-heal-advisor-ruled-at'
NEEDS_INFO_LEGACY_MARKER_DEFAULT='vecta-needs-info-default'
DEMO_LEDGER_PAUSE_MARKER_DIR_DEFAULT='vecta-agent'

# Normalize deployment spellings for shell consumers that use the public variable names.
for _zf_env_name in AGENT_GIT_USER_NAME AGENT_GIT_USER_EMAIL; do
  if _zf_env_value="$(zf_env_get "$_zf_env_name" 2>/dev/null)"; then
    printf -v "ZF_${_zf_env_name}" '%s' "$_zf_env_value"
    export "ZF_${_zf_env_name}"
  fi
done
unset _zf_env_name _zf_env_value _zf_repo_dir_default _zf_repo_dir_resolved

if [[ -z "${ZF_CDP_BROWSER_LEASE_SCRIPT+x}" ]]; then
  ZF_CDP_BROWSER_LEASE_SCRIPT="$ZF_ENGINE_DIR/cdp-browser-lease.sh"
fi
export ZF_CDP_BROWSER_LEASE_SCRIPT
if [[ -z "${ZF_WEB_ADVISOR_PROVIDER_SCRIPT+x}" ]]; then
  ZF_WEB_ADVISOR_PROVIDER_SCRIPT="$_zf_engine_parent_dir/.agents/skills/web-advisor-provider/ask.cjs"
fi
if [[ -z "${ZF_WEB_ADVISOR_PROVIDER_CDP_PORT+x}" ]]; then
  ZF_WEB_ADVISOR_PROVIDER_CDP_PORT=9224
fi
if [[ -z "${ZF_WEB_ADVISOR_PROVIDER_JOB_DIR+x}" ]]; then
  ZF_WEB_ADVISOR_PROVIDER_JOB_DIR="$AGENT_HOME/web-advisor-provider-jobs"
fi
if [[ -z "${ZF_WEB_ADVISOR_PROVIDER_UNIT_PREFIX+x}" ]]; then
  ZF_WEB_ADVISOR_PROVIDER_UNIT_PREFIX="${ZF_UNIT_PREFIX:-zf}"
fi
# The tick's dispatch and the finished job's wake start one unit, so they pass it one environment.
ZF_ADVISOR_BATCH_UNIT_ENV=(-E PATH -E https_proxy -E HTTPS_PROXY -E http_proxy -E HTTP_PROXY -E no_proxy -E NO_PROXY
  -E NODE_USE_ENV_PROXY -E ZF_ROADMAP_TREE_CACHE_FILE -E ZF_WEB_ADVISOR_PROVIDER_JOB_DIR)
if [[ -z "${ZF_WEB_ADVISOR_PROVIDER_TOPIC+x}" ]]; then
  ZF_WEB_ADVISOR_PROVIDER_TOPIC=pipeline-advisor
fi
if [[ -z "${ZF_WEB_ADVISOR_PROVIDER_CALL_TIMEOUT_SECONDS+x}" ]]; then
  ZF_WEB_ADVISOR_PROVIDER_CALL_TIMEOUT_SECONDS=900
fi
if [[ -z "${ZF_WEB_ADVISOR_PROVIDER_JOB_TIMEOUT_SECONDS+x}" ]]; then
  ZF_WEB_ADVISOR_PROVIDER_JOB_TIMEOUT_SECONDS=2400
fi
if [[ -z "${ZF_WEB_ADVISOR_PROVIDER_POLL_INTERVAL_SECONDS+x}" ]]; then
  ZF_WEB_ADVISOR_PROVIDER_POLL_INTERVAL_SECONDS=30
fi
export ZF_WEB_ADVISOR_PROVIDER_SCRIPT ZF_WEB_ADVISOR_PROVIDER_CDP_PORT ZF_WEB_ADVISOR_PROVIDER_JOB_DIR \
  ZF_WEB_ADVISOR_PROVIDER_UNIT_PREFIX ZF_WEB_ADVISOR_PROVIDER_TOPIC \
  ZF_WEB_ADVISOR_PROVIDER_CALL_TIMEOUT_SECONDS ZF_WEB_ADVISOR_PROVIDER_JOB_TIMEOUT_SECONDS \
  ZF_WEB_ADVISOR_PROVIDER_POLL_INTERVAL_SECONDS
ZF_GH_RETRY_MAX_ATTEMPTS="$(zf_env_get GH_RETRY_MAX_ATTEMPTS 3)"
ZF_GH_RETRY_BACKOFF_SECONDS="$(zf_env_get GH_RETRY_BACKOFF_SECONDS 2)"
export ZF_GH_RETRY_MAX_ATTEMPTS ZF_GH_RETRY_BACKOFF_SECONDS
unset _zf_engine_dir_physical _zf_engine_parent_dir
# Set (even empty) by the caller = explicit; unset, or still the value this file derived earlier = derive again.
if [[ -z "${ZF_PACK_DIR+x}" || ( -n "${_AGENT_PACK_DIR_DERIVED+x}" && "$ZF_PACK_DIR" == "$_AGENT_PACK_DIR_DERIVED" ) ]]; then
  ZF_PACK_DIR="" # PACK_DIR_DEFAULT: the public export rewrites this default to empty
  _AGENT_PACK_DIR_DERIVED="$ZF_PACK_DIR"
fi

export ZF_PACK_REL="${ZF_PACK_REL:-engine}" # a caller-set value wins; empty is no location, so it falls back

# Host identity (S0). Plain shell variables like the rest of this file: not exported, so child processes keep their own defaults.
if [[ -z "${ZF_HOST_ID-}" ]]; then
  _zf_host_file="$AGENT_HOME/host-id"
  ZF_HOST_ID=
  if [[ -r "$_zf_host_file" ]]; then IFS= read -r ZF_HOST_ID <"$_zf_host_file" || true; fi
  if [[ ! "$ZF_HOST_ID" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; then
    ZF_HOST_ID="$(hostname -s 2>/dev/null | tr -d '\n' | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | sed 's/^-*//' | cut -c1-32)" || ZF_HOST_ID=
    [[ -n "$ZF_HOST_ID" ]] || ZF_HOST_ID=host
    if [[ -d "$AGENT_HOME" ]]; then
      { printf '%s\n' "$ZF_HOST_ID" >"$_zf_host_file.$$" && mv -f -- "$_zf_host_file.$$" "$_zf_host_file"; } 2>/dev/null || true
    fi
  fi
  unset _zf_host_file
fi
[[ -n "${ZF_COORD+x}" ]] || ZF_COORD=off
coord_source_if_enabled() {
  [[ "$ZF_COORD" == on ]] || return 0
  source "$ZF_ENGINE_DIR/coord.sh"
  source "$ZF_ENGINE_DIR/coord-remote.sh"
  source "$ZF_ENGINE_DIR/coord/effects.sh"
}
if [[ "$ZF_COORD" != on ]]; then
  if [[ -r "$ZF_ENGINE_DIR/coord-off.sh" ]]; then
    source "$ZF_ENGINE_DIR/coord-off.sh"
  else
    coord_off_file="$(dirname -- "${BASH_SOURCE[0]}")/coord-off.sh"
    if [[ -r "$coord_off_file" ]]; then
      source "$coord_off_file"
    fi
    unset coord_off_file
  fi
fi

# Deployment identity (Line B seam G9): names of hosts, runners, repositories, CI checks and people that engine code used to
# spell as literals. Each default is the literal it replaced, so nothing changes until a variable is set. A caller that sets a
# variable, even to the empty string, wins (an empty list means none). Plain shell variables like the ones above; node and
# python consumers read the same variable from their environment and repeat the default, because they cannot see these.
#   ZF_CIHOST_HOST            ssh alias of the CI/build host (landing host sync, disk probe, toolchain gate, dashboard).
#   ZF_CIHOST_FILE_STEM       stem of the host's unit and installer files: <stem>-*.service|timer are not installed locally,
#                                sync-<stem>-*.sh are run on the host after a landing.
#   ZF_CIHOST_SYNC_PATHS      whitespace-separated glob patterns (case syntax, * also matches /) of landed paths that
#                                trigger the host sync.
#   ZF_CIHOST_SYNC_ROOTS      whitespace-separated repository paths archived and shipped to the host for a sync.
#   ZF_CI_RUNNER_PREFIX       GitHub runner label stem of the CI host: <stem>, <stem>-light, <stem>-priority, <stem>-main,
#                                <stem>-postsubmit, <stem>-testcontainers.
#   ZF_ACCEPTANCE_USER        the person whose real-user acceptance a hotfix PR record must name in accepted_by.
#   ZF_INFRA_REPO             owner/name of the production build repository.
#   ZF_INFRA_BUILD_WORKFLOW   file name of its image build workflow.
#   ZF_INFRA_PROXY_STEPS      |-separated names of its workflow steps, besides the generic ones, whose proxy timeouts count as
#                                an environment fault.
#   ZF_DEPLOY_HOST            ssh alias of the production host.
#   ZF_DEPLOY_DIR             deployment directory on that host.
#   ZF_PACK_PR_GATE           name of the product's own PR check in the carried-capacity exception and the mail labels.
#   ZF_PACK_HOOK_STEP         name of the CI step that exception requires to be skipped.
#   ZF_REVIEW_SKILL           directory name of the review skill under .agents/skills (scheduler.d/evals-arbiter.sh and eval/run-eval.mjs read it
#                             with the same default, because neither sources this file).
#   ZF_SECRET_CONFIG_NAMES    regex alternation of extra service config file names (before .json/.yml) the secret-dump gate refuses.
[[ -n "${ZF_CIHOST_HOST+x}" ]] || ZF_CIHOST_HOST=cihost
[[ -n "${ZF_CIHOST_FILE_STEM+x}" ]] || ZF_CIHOST_FILE_STEM=cihost
if [[ -z "${ZF_CIHOST_SYNC_PATHS+x}" ]]; then
  ZF_CIHOST_SYNC_PATHS="engine/systemd/cihost-* engine/systemd/sync-cihost-* engine/systemd/build-capacity-gate.sh ops/host/*"
fi
if [[ -z "${ZF_CIHOST_SYNC_ROOTS+x}" ]]; then
  ZF_CIHOST_SYNC_ROOTS="engine/lib.sh engine/closing-keywords.sh engine/systemd ops/host"
fi
[[ -n "${ZF_CI_RUNNER_PREFIX+x}" ]] || ZF_CI_RUNNER_PREFIX=cihost-ci
[[ -n "${ZF_ACCEPTANCE_USER+x}" ]] || ZF_ACCEPTANCE_USER=验收用户
[[ -n "${ZF_INFRA_REPO+x}" ]] || ZF_INFRA_REPO=example-org/example-infra
[[ -n "${ZF_INFRA_BUILD_WORKFLOW+x}" ]] || ZF_INFRA_BUILD_WORKFLOW=build-cihost-images.yml
[[ -n "${ZF_INFRA_PROXY_STEPS+x}" ]] || ZF_INFRA_PROXY_STEPS="Download selected the product source|Seed verified Agent base image"
[[ -n "${ZF_DEPLOY_HOST+x}" ]] || ZF_DEPLOY_HOST=cihost
[[ -n "${ZF_DEPLOY_DIR+x}" ]] || ZF_DEPLOY_DIR=/srv/app
[[ -n "${ZF_PACK_PR_GATE+x}" ]] || ZF_PACK_PR_GATE="Example pack PR gate"
[[ -n "${ZF_PACK_HOOK_STEP+x}" ]] || ZF_PACK_HOOK_STEP="Test Example Agent hook consumer"
[[ -n "${ZF_SECRET_CONFIG_NAMES+x}" ]] || ZF_SECRET_CONFIG_NAMES=agent-runtime
[[ -n "${ZF_REVIEW_SKILL+x}" ]] || ZF_REVIEW_SKILL=code-review

# zf_engine_version_id [engine_dir] -- the immutable version-directory name the
# engine at engine_dir (default: this engine, ZF_ENGINE_DIR) runs from:
# engine-versions/<id>/engine -> <id>; any other layout -> the engine directory's
# parent name, the same id engine-sync.sh and mac-autopilot/engine-canary.sh
# derive from their own resolved paths. Empty (rc 1) when the directory cannot
# be resolved, so callers can record that instead of guessing.
zf_engine_version_id() {
  local resolved
  resolved="$(cd -- "${1:-${ZF_ENGINE_DIR:-}}" 2>/dev/null && pwd -P)" || return 1
  [ -n "$resolved" ] || return 1
  printf '%s' "$(basename -- "$(dirname -- "$resolved")")"
}

# zf_host_ops_dir -- print the root of host-only files; ZF_HOST_OPS_DIR overrides AGENT_HOME/host-ops.
zf_host_ops_dir() {
  [[ $# -eq 0 ]] || return 2
  printf '%s\n' "${ZF_HOST_OPS_DIR:-$AGENT_HOME/host-ops}"
}

# pack_file <relative path> -- print the pack's copy of that file and succeed, or fail when there is no pack or no such file.
pack_file() {
  [[ -n "${ZF_PACK_DIR-}" && -f "$ZF_PACK_DIR/$1" ]] || return 1
  printf '%s\n' "$ZF_PACK_DIR/$1"
}

# Target overrides win, then pack values retained during migration, then the engine's shipped defaults.
zf_config_file() {
  [[ $# -eq 1 ]] || return 2
  local relative_path="$1" candidate target_path
  [[ "$relative_path" != /* ]] || return 2
  case "/$relative_path/" in
    */../*) return 2 ;;
  esac

  if [[ "$relative_path" == prompts/* ]] && ! declare -F matt_target_file_revision_is_pinned >/dev/null 2>&1; then
    source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/matt-skills.sh"
  fi
  candidate="$ZF_CONFIG_ROOT/$relative_path"
  if [[ "$relative_path" == prompts/* && -n "${ZF_CONFIG_ROOT-}" && "$candidate" == "$ZF_REPO_DIR/"* ]]; then
    target_path="${candidate#"$ZF_REPO_DIR"/}"
    if matt_target_file_revision_is_pinned "$ZF_REPO_DIR" "$target_path"; then
      if [[ -f "$candidate" ]]; then
        printf '%s\n' "$candidate"
        return 0
      fi
    elif candidate="$(matt_target_product_file "$ZF_REPO_DIR" "$target_path")"; then
      printf '%s\n' "$candidate"
      return 0
    fi
  elif [[ -n "${ZF_CONFIG_ROOT-}" && -f "$candidate" ]]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  if candidate="$(pack_file "$relative_path")"; then
    printf '%s\n' "$candidate"
    return 0
  fi
  candidate="$ZF_ENGINE_DIR/$relative_path"
  if [[ -f "$candidate" ]]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  return 1
}

hand_priority_state_file() {
  [[ -z "${HAND_PRIORITY_STATE:-}" ]] || { printf '%s\n' "$HAND_PRIORITY_STATE"; return 0; }
  if zf_config_file state/hand-priority.json; then return 0; fi
  printf '%s\n' "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/state/hand-priority.json"
}

zf_config_choices() {
  [[ $# -ge 3 ]] || return 2
  local relative_path="$1" source_file="$2" host_file
  shift 2
  [[ "$relative_path" != /* ]] || return 2
  case "/$relative_path/" in */../*) return 2 ;; esac
  host_file="$AGENT_HOME/$relative_path"
  if [[ -z "$source_file" ]]; then
    source_file="$(zf_config_file "$relative_path" 2>/dev/null)" || source_file=""
    if [[ -z "$source_file" ]]; then [[ -f "$host_file" ]] || return 1; source_file=/dev/stdin; fi
  fi
  [[ -e "$host_file" ]] || { cat -- "$source_file"; return; }
  jq -s --arg choices "$*" '
    def present($path):
      reduce $path[] as $part ({ok:true,value:.};
        if .ok and (.value | type) == "object" then
          if (.value | has($part)) then .value = .value[$part] else .ok = false end
        else .ok = false end) | .ok;
    if length != 2 then error("config must contain one object per file") else . end
    | .[0] as $target | .[1] as $host
    | if ($target | type) != "object" or ($host | type) != "object" then error("config must be an object") else . end
    | reduce ($choices | split(" ")[]) as $choice ($target;
        ($choice | split(".")) as $path
        | if ($host | present($path)) and ($host | getpath($path)) != null then
            ($host | getpath($path) | walk(if type == "object" then with_entries(select(.value != null)) else . end)) as $override | getpath($path) as $original
            | setpath($path; if ($original | type) == "object" and ($override | type) == "object" then $original * $override else $override end)
          else . end)
  ' "$source_file" "$host_file" <<< '{}'
}

zf_factory_config_file() {
  [[ $# -eq 1 ]] || return 2
  local relative_path="$1" candidate host_home="${AGENT_HOME:-${ZF_HOME:-$HOME/.zenoforge}}"
  [[ "$relative_path" != /* ]] || return 2
  case "/$relative_path/" in
    */../*) return 2 ;;
  esac

  candidate="$host_home/$relative_path"
  if [[ -f "$candidate" ]]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  candidate="$ZF_ENGINE_DIR/$relative_path"
  if [[ -f "$candidate" ]]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  return 1
}

zf_factory_config_error() {
  local name="${1:-<unset>}"
  [[ "$name" == '<unset>' ]] || printf -v name '%q' "$name"
  printf 'factory %s: %s\n' "$name" "$2" >&2
}

zf_factory_host_state_root() {
  [[ $# -eq 0 && "${ZF_FACTORY_CONFIGURED:-0}" == 1 ]] || return 2
  [[ "${ZF_HOST_ID:-}" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || {
    zf_factory_config_error "${ZF_FACTORY_NAME:-}" 'invalid host identity'
    return 1
  }
  printf '%s/hosts/%s\n' "$ZF_FACTORY_STATE_ROOT" "$ZF_HOST_ID"
}

zf_factory_resolve() {
  [[ $# -eq 0 ]] || return 2
  local name="${ZF_FACTORY_NAME:-}" config_file="${ZF_FACTORY_CONFIG_FILE:-${AGENT_HOME:-${ZF_HOME:-$HOME/.zenoforge}}/factories.json}"
  local configured_path="${ZF_FACTORY_CONFIG_FILE:-}" matches resolved target_repository issue_provider issue_repository engine_selector state_root control_record
  local test_mode="${ZF_AGENT_TEST_MODE:-0}" test_repository="${ZF_REPO:-}"
  if [[ -n "$name" && ! "$name" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; then
    zf_factory_config_error "$name" 'invalid stable name'
    return 1
  fi
  if [[ -e "$config_file" && ! -f "$config_file" ]]; then
    zf_factory_config_error "$name" 'configuration path is not a file'
    return 1
  fi
  if [[ -f "$config_file" ]]; then
    [[ -n "$name" ]] || { zf_factory_config_error '' 'identity is required'; return 1; }
    resolved="$(jq -er --arg name "$name" --arg test_mode "$test_mode" --arg test_repository "$test_repository" '
      def valid_name: type == "string" and test("^[a-z0-9][a-z0-9-]{0,31}$");
      def valid_repo: type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$");
      def valid_path: type == "string" and test("^/[^[:cntrl:]]+$") and (endswith("/") | not)
        and (contains("\\") | not) and (split("/") | .[0] == "" and all(.[1:][]; length > 0 and . != "." and . != ".."));
      def valid_record($factory; $registry; $name):
        ($factory | type) == "object"
        and ($factory | keys) == ["control_record", "engine_selector", "issue_tracker", "name", "state_root", "target_repository"]
        and ($factory.name | valid_name)
        and ($factory.target_repository | valid_repo)
        and ($factory.issue_tracker | type == "object" and keys == ["provider", "repository"])
        and $factory.issue_tracker.provider == "github"
        and ($factory.issue_tracker.repository | valid_repo)
        and (($factory.issue_tracker.repository | ascii_downcase) == "zenowangzy/zenoforge"
          or ($test_mode == "1" and ($test_repository | valid_repo)
            and ($factory.issue_tracker.repository | ascii_downcase) == ($test_repository | ascii_downcase)))
        and ($factory.engine_selector | type == "string" and (. == "stable" or . == "candidate" or test("^[0-9a-f]{40}$")))
        and ($factory.state_root | valid_path and . != "/")
        and ($factory.control_record | valid_path and startswith($factory.state_root + "/"))
        and all($registry.factories[]; .name == $name or
          (.target_repository != $factory.target_repository and .state_root != $factory.state_root and .control_record != $factory.control_record));
      if type != "object" or .schema_version != 1 or (.factories | type) != "array" then ["invalid-registry"]
      else . as $registry
        | [$registry.factories[] | select(type == "object" and .name == $name)] as $matches
        | if ($matches | length) == 0 then ["missing"]
          elif ($matches | length) > 1 then ["duplicate"]
          else $matches[0] as $factory
            | if valid_record($factory; $registry; $name)
              then ["ok", $factory.target_repository, $factory.issue_tracker.provider, $factory.issue_tracker.repository,
                $factory.engine_selector, $factory.state_root, $factory.control_record]
              else ["invalid-record"] end
          end
      end | @tsv
    ' "$config_file" 2>/dev/null)" || {
      zf_factory_config_error "$name" 'invalid factory registry'
      return 1
    }
    IFS=$'\t' read -r matches target_repository issue_provider issue_repository engine_selector state_root control_record <<<"$resolved"
    case "$matches" in
      missing) zf_factory_config_error "$name" 'configuration record is missing'; return 1 ;;
      duplicate) zf_factory_config_error "$name" 'identity is duplicated'; return 1 ;;
      invalid-registry) zf_factory_config_error "$name" 'invalid factory registry'; return 1 ;;
      invalid-record) zf_factory_config_error "$name" 'invalid configuration record'; return 1 ;;
      ok) ;;
      *) zf_factory_config_error "$name" 'invalid factory registry'; return 1 ;;
    esac
    [[ -n "$target_repository" && -n "$issue_provider" && -n "$issue_repository" && -n "$engine_selector" && -n "$state_root" && -n "$control_record" ]] || {
      zf_factory_config_error "$name" 'invalid configuration record'
      return 1
    }
    if [[ -n "${ZF_REPO:-}" && "${ZF_REPO,,}" != "${issue_repository,,}" ]]; then
      zf_factory_config_error "$name" "issue repository mismatch: ZF_REPO=$ZF_REPO, registry issue repository=$issue_repository"
      return 1
    fi
    if [[ -n "${ZF_GH_REPO:-}" && "${ZF_GH_REPO,,}" != "${issue_repository,,}" ]]; then
      zf_factory_config_error "$name" "issue repository mismatch: ZF_GH_REPO=$ZF_GH_REPO, registry issue repository=$issue_repository"
      return 1
    fi
    ZF_FACTORY_NAME="$name"
    ZF_FACTORY_TARGET_REPOSITORY="$target_repository"
    ZF_FACTORY_ISSUE_TRACKER="$issue_provider"
    ZF_FACTORY_ISSUE_REPOSITORY="$issue_repository"
    ZF_FACTORY_STATE_ROOT="$state_root"
    ZF_FACTORY_CONTROL_RECORD="$control_record"
    ZF_FACTORY_CONFIG_FILE="$config_file"
    ZF_FACTORY_CONFIGURED=1
    ZF_FACTORY_HOST_STATE_ROOT="$(zf_factory_host_state_root)" || return $?
    ZF_FACTORY_REPO="$target_repository"
    ZF_FACTORY_HOME="$state_root"
    ZF_ENGINE_CHANNEL="$engine_selector"
    ZF_STATE_HOME="$state_root"
    AUTOPILOT_PAUSE_FILE="$control_record"
    ZF_REPO="$issue_repository"
    ZF_GH_REPO="$issue_repository"
    export ZF_FACTORY_NAME ZF_FACTORY_TARGET_REPOSITORY ZF_FACTORY_ISSUE_TRACKER ZF_FACTORY_ISSUE_REPOSITORY \
      ZF_FACTORY_STATE_ROOT ZF_FACTORY_HOST_STATE_ROOT ZF_FACTORY_CONTROL_RECORD ZF_FACTORY_CONFIG_FILE ZF_FACTORY_CONFIGURED ZF_FACTORY_REPO \
      ZF_FACTORY_HOME ZF_ENGINE_CHANNEL ZF_STATE_HOME AUTOPILOT_PAUSE_FILE ZF_REPO ZF_GH_REPO
    return 0
  fi
  if [[ -n "$configured_path" ]]; then
    zf_factory_config_error "$name" 'configuration file is missing'
    return 1
  fi
  if [[ -n "$name" && "$name" != default ]]; then
    zf_factory_config_error "$name" 'configuration file is missing'
    return 1
  fi
  ZF_FACTORY_NAME=default
  ZF_FACTORY_TARGET_REPOSITORY="${ZF_FACTORY_REPO:-${ZF_REPO:-}}"
  ZF_FACTORY_ISSUE_TRACKER=github
  if [[ -n "${ZF_REPO:-}" && -n "${ZF_GH_REPO:-}" && "${ZF_REPO,,}" != "${ZF_GH_REPO,,}" ]]; then
    zf_factory_config_error "${name:-default}" "issue repository mismatch: ZF_REPO=$ZF_REPO, ZF_GH_REPO=$ZF_GH_REPO"
    return 1
  fi
  ZF_FACTORY_ISSUE_REPOSITORY="${ZF_REPO:-${ZF_GH_REPO:-ZenoWangzy/zenoforge}}"
  ZF_FACTORY_STATE_ROOT="${ZF_FACTORY_HOME:-$AGENT_HOME}"
  ZF_FACTORY_CONTROL_RECORD="${AUTOPILOT_PAUSE_FILE:-${ZF_FACTORY_CONTROL_RECORD:-$AGENT_HOME/PAUSE}}"
  ZF_FACTORY_CONFIGURED=0
  unset ZF_FACTORY_HOST_STATE_ROOT
  ZF_FACTORY_REPO="${ZF_FACTORY_REPO:-$ZF_FACTORY_TARGET_REPOSITORY}"
  ZF_FACTORY_HOME="${ZF_FACTORY_HOME:-$AGENT_HOME}"
  AUTOPILOT_PAUSE_FILE="${AUTOPILOT_PAUSE_FILE:-$ZF_FACTORY_CONTROL_RECORD}"
  [[ -n "${ZF_REPO+x}" ]] || ZF_REPO="$ZF_FACTORY_ISSUE_REPOSITORY"
  [[ -n "${ZF_GH_REPO+x}" ]] || ZF_GH_REPO="$ZF_FACTORY_ISSUE_REPOSITORY"
  unset ZF_FACTORY_CONFIG_FILE
  export ZF_FACTORY_NAME ZF_FACTORY_TARGET_REPOSITORY ZF_FACTORY_ISSUE_TRACKER ZF_FACTORY_ISSUE_REPOSITORY \
    ZF_FACTORY_STATE_ROOT ZF_FACTORY_CONTROL_RECORD ZF_FACTORY_CONFIGURED ZF_FACTORY_REPO \
    ZF_FACTORY_HOME AUTOPILOT_PAUSE_FILE ZF_REPO ZF_GH_REPO
}

zf_factory_checkout() {
  [[ $# -eq 0 && "${ZF_FACTORY_CONFIGURED:-0}" == 1 ]] || return 2
  printf '%s/checkout\n' "$ZF_FACTORY_STATE_ROOT"
}

zf_factory_validate_target_repository() {
  [[ $# -eq 1 && "${ZF_FACTORY_CONFIGURED:-0}" == 1 ]] || return 2
  local checkout="$1" origin repository
  origin="$(git -C "$checkout" remote get-url origin 2>/dev/null)" || {
    zf_factory_config_error "$ZF_FACTORY_NAME" "target checkout is unavailable for configured repository $ZF_FACTORY_TARGET_REPOSITORY"
    return 1
  }
  case "$origin" in
    https://github.com/*) repository="${origin#https://github.com/}" ;;
    https://*@github.com/*) repository="${origin##*@github.com/}" ;;
    ssh://git@github.com/*) repository="${origin#ssh://git@github.com/}" ;;
    git@github.com:*) repository="${origin#git@github.com:}" ;;
    *) repository= ;;
  esac
  repository="${repository%.git}"
  [[ "${repository,,}" == "${ZF_FACTORY_TARGET_REPOSITORY,,}" ]] || {
    zf_factory_config_error "$ZF_FACTORY_NAME" "target checkout does not match configured repository $ZF_FACTORY_TARGET_REPOSITORY"
    return 1
  }
}

zf_factory_apply_runtime_scope() {
  local registry="${ZF_FACTORY_CONFIG_FILE:-${AGENT_HOME:-${ZF_HOME:-$HOME/.zenoforge}}/factories.json}"
  if [[ -f "$registry" || -n "${ZF_FACTORY_CONFIG_FILE:-}" || ( -n "${ZF_FACTORY_NAME:-}" && "$ZF_FACTORY_NAME" != default ) ]]; then
    zf_factory_resolve || return $?
  else
    ZF_FACTORY_NAME=default
    ZF_FACTORY_CONFIGURED=0
    export ZF_FACTORY_NAME ZF_FACTORY_CONFIGURED
  fi
  if [[ "$ZF_FACTORY_CONFIGURED" == 1 ]]; then
    ZF_REPO_DIR="$(zf_factory_checkout)" || return $?
    zf_factory_validate_target_repository "$ZF_REPO_DIR" || return $?
    ZF_CONFIG_ROOT="$ZF_REPO_DIR/.zenoforge"
    export ZF_REPO_DIR ZF_CONFIG_ROOT
    STATE_DIR="$ZF_FACTORY_HOST_STATE_ROOT/state"
    LOG_DIR="$ZF_FACTORY_HOST_STATE_ROOT/logs"
    LOCK_FILE="$ZF_FACTORY_STATE_ROOT/lock"
    MERGE_LOCK_FILE="$ZF_FACTORY_STATE_ROOT/merge-lock"
    PAUSE_FILE="$ZF_FACTORY_CONTROL_RECORD"
  else
    STATE_DIR="$AGENT_HOME/state"
    LOG_DIR="$AGENT_HOME/logs"
    LOCK_FILE="$AGENT_HOME/lock"
    MERGE_LOCK_FILE="$AGENT_HOME/merge-lock"
    PAUSE_FILE="$AGENT_HOME/PAUSE"
  fi
}

zf_worker_mem_cap() {
  [[ $# -eq 1 && "$1" =~ ^mem_(high|max)$ ]] || return 2
  local config source_file=/dev/stdin
  [[ -z "${ZF_CONFIG_ROOT:-}" || ! -f "$ZF_CONFIG_ROOT/config.json" ]] || source_file="$ZF_CONFIG_ROOT/config.json"
  [[ "$source_file" != /dev/stdin || -f "$AGENT_HOME/config.json" ]] || return 0
  config="$(zf_config_choices config.json "$source_file" "worker.$1" 2>/dev/null)" || return 0
  jq -r --arg key "$1" '(.worker // {})[$key]? // empty | select(type == "string" and test("^[1-9][0-9]*[KMGT]$"))' <<<"$config" 2>/dev/null || true
}

# zf_incident_guards_read <registry file> -- print the registry merged with the fragments beside it (engine/incident-guards.mjs).
zf_incident_guards_read() {
  [[ $# -eq 1 ]] || return 2
  node "$ZF_ENGINE_DIR/incident-guards.mjs" read "$1"
}

# Resolve the GLM (ZCode) CLI command. Prints one argv word per line, nothing at all when
# no usable CLI exists (empty output == unavailable, so `zf_zcode_bin_argv >/dev/null` is
# the availability check). The bundle default is the same two-word command bin/zc runs:
# the bundled Node binary plus the CLI entry script. An explicitly configured path that is
# not an executable absolute file resolves to nothing instead of silently falling through
# to another candidate -- a typo must surface as 'glm cli missing', not run something else.
# Order: env override ZF_ZCODE_BIN (deployment prefix applies), then config.json
# engine.zcode_bin, then the worker bundle, then a zcode found on PATH.
# 11-20 head: no ZCode CLI on the factory hosts (the zc-src bundle came out of the Z.ai desktop app and was lost); zc exits 75
# and the rc-75 requeue is the failover. Setting engine.zcode_bin declares one; node_health alerts when it does not resolve.
zf_zcode_bin_path_argv() {
  local path="$1"
  [[ "$path" == /* && "$path" != *\\* ]] || return 1
  case "/$path/" in */../*) return 1 ;; esac
  [[ -f "$path" && -x "$path" ]] || return 1
  printf '%s\n' "$path"
}

zf_zcode_bin_argv() {
  local candidate root entry
  if candidate="$(zf_env_get ZCODE_BIN 2>/dev/null)" && [[ -n "$candidate" ]]; then
    zf_zcode_bin_path_argv "$candidate" && return 0
    return 1
  fi
  if [[ -n "${ZF_CONFIG_ROOT:-}" && -f "$ZF_CONFIG_ROOT/config.json" ]] \
    && candidate="$(jq -r '.engine.zcode_bin // empty | select(type == "string" and length > 0)' "$ZF_CONFIG_ROOT/config.json" 2>/dev/null)" \
    && [[ -n "$candidate" ]]; then
    zf_zcode_bin_path_argv "$candidate" && return 0
    return 1
  fi
  root="${WORKER_SCRATCH_ROOT:-${HOME:-/tmp}/.zenoforge/scratch}/zc-src"
  entry="$root/repo/apps/zcode-cli/packages/cli/dist/zcode.cjs"
  if [[ -x "$root/bin/zcode" && -r "$entry" ]]; then
    printf '%s\n%s\n' "$root/bin/zcode" "$entry"
    return 0
  fi
  command -v zcode 2>/dev/null || return 1
}

# Resolve the target's release runner, retaining the engine runner as fallback.
zf_release_runner() {
  local config runner
  if config="$(zf_config_file release.json)" &&
     runner="$(jq -r '.release.runner // empty | select(type == "string")' "$config" 2>/dev/null)" &&
     [[ -n "$runner" && -f "$ZF_REPO_DIR/$runner" ]]; then
    printf '%s\n' "$ZF_REPO_DIR/$runner"
  else
    printf '%s\n' "$ZF_ENGINE_DIR/run-release.sh"
  fi
}

# Resolve the optional advisor batch runner from advisor.json. A configured path is
# target-repository code; an absent setting keeps the generic engine runner.
zf_advisor_batch_runner() {
  local config runner candidate
  if ! config="$(zf_config_file advisor.json)"; then
    printf '%s\n' "$ZF_ENGINE_DIR/run-advisor-batch.sh"
    return 0
  fi
  jq -e . "$config" >/dev/null 2>&1 || return 2
  if ! jq -e 'type == "object" and has("batchRunner")' "$config" >/dev/null 2>&1; then
    printf '%s\n' "$ZF_ENGINE_DIR/run-advisor-batch.sh"
    return 0
  fi
  runner="$(jq -er '.batchRunner | select(type == "string" and length > 0)' "$config" 2>/dev/null)" || return 2
  [[ "$runner" != /* && "$runner" != *\\* ]] || return 2
  case "/$runner/" in */../*) return 2 ;; esac
  candidate="$ZF_REPO_DIR/$runner"
  [[ -x "$candidate" ]] || return 2
  printf '%s\n' "$candidate"
}

# Resolve the target's optional comment prefix while keeping a neutral default.
# Advisor pruning and comment-origin checks use this exact prefix.
zf_normalize_bot_comment_markers() {
  sed 's/<!-- v''ecta-agent-comment -->/<!-- zf-agent-comment -->/g'
}

zf_advisor_comment_disclaimer() {
  [[ $# -eq 1 ]] || return 2
  local default="$1" config value
  if ! config="$(zf_config_file advisor.json)"; then
    printf '%s\n' "$default"
    return 0
  fi
  jq -e . "$config" >/dev/null 2>&1 || return 2
  if ! jq -e 'type == "object" and has("commentDisclaimer")' "$config" >/dev/null 2>&1; then
    printf '%s\n' "$default"
    return 0
  fi
  value="$(jq -er '.commentDisclaimer | select(type == "string" and length > 0)' "$config" 2>/dev/null)" || return 2
  printf '%s\n' "$value"
}

# Resolve the migration gate module. Products can keep their gate implementation
# beside their release code; otherwise a configured migration uses the generic
# engine gate and a legacy pack gate remains available during migration.
zf_migration_gate_file() {
  local config gate candidate
  # Only the target's own release.json selects a gate, as before: an engine default config must not activate one.
  config="${ZF_CONFIG_ROOT:-}/release.json"
  if [[ -n "${ZF_CONFIG_ROOT:-}" && -f "$config" ]]; then
    jq -e . "$config" >/dev/null 2>&1 || return 2
    if jq -e 'type == "object" and has("migration")' "$config" >/dev/null 2>&1; then
      if jq -e '.migration | type == "object" and has("gate")' "$config" >/dev/null 2>&1; then
        gate="$(jq -er '.migration.gate | select(type == "string" and length > 0)' "$config" 2>/dev/null)" || return 2
        [[ "$gate" != /* && "$gate" != *\\* ]] || return 2
        case "/$gate/" in */../*) return 2 ;; esac
        candidate="$ZF_REPO_DIR/$gate"
      else
        candidate="$ZF_ENGINE_DIR/lib-migration-gate.sh"
      fi
      [[ -r "$candidate" ]] || return 2
      printf '%s\n' "$candidate"
      return 0
    fi
  fi
  if [[ -n "${ZF_PACK_DIR-}" && -r "$ZF_PACK_DIR/lib-migration-gate.sh" ]]; then
    printf '%s\n' "$ZF_PACK_DIR/lib-migration-gate.sh"
    return 0
  fi
  return 1
}

# Resolve host-owned files, preserving the caller's existing fallback path.
zf_host_ops_file() {
  local relative_path="$1" fallback="${2:-}" kind="${3:-}" host_ops_dir host_ops_path="$1" compare_built=0
  if [[ -z "$fallback" ]]; then
    case "$relative_path" in
      engine/*) fallback="$ZF_ENGINE_DIR/${relative_path#engine/}" ;;
      scripts/agent/*) fallback="$ZF_ENGINE_DIR/${relative_path#scripts/agent/}" ;;
      *) fallback="$ZF_ENGINE_DIR/$relative_path" ;;
    esac
  fi
  if [[ "$relative_path" == engine/* ]]; then
    host_ops_path="scripts/agent/${relative_path#engine/}"
    compare_built=1
  elif [[ "$relative_path" == scripts/agent/* ]]; then
    compare_built=1
  fi
  host_ops_dir="$(zf_host_ops_dir)" || return
  local candidate="$host_ops_dir/$host_ops_path"
  if [[ "$kind" == config ]]; then
    case "$host_ops_path" in
      scripts/agent/systemd/*.service|scripts/agent/systemd/*.timer|scripts/agent/systemd/pipeline-timers.list)
        if [[ -f "$host_ops_dir/config-files.list" ]] && grep -Fxq -- "$host_ops_path" "$host_ops_dir/config-files.list"; then
          compare_built=0
        elif [[ -f "$fallback" ]]; then
          printf '%s\n' "$fallback"
          return
        fi
        ;;
    esac
  fi
  if [[ -f "$candidate" ]]; then
    # A copy that differs from the built file is stale: returning it would hide a landed fix.
    if (( ! compare_built )) || [[ ! -f "$fallback" ]] || cmp -s -- "$candidate" "$fallback"; then
      printf '%s\n' "$candidate"
      return
    fi
  fi
  printf '%s\n' "$fallback"
}

# systemd-run -E passes an unset name as empty, and an empty lower-case proxy beats the upper-case one.
export http_proxy="${http_proxy:-${HTTP_PROXY:-}}" https_proxy="${https_proxy:-${HTTPS_PROXY:-}}" no_proxy="${no_proxy:-${NO_PROXY:-}}"
