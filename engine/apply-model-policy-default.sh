#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$SCRIPT_DIR/config.sh"
REPO_DIR="$(git -C "$ZF_REPO_DIR" rev-parse --show-toplevel)"
policy_file="$(zf_config_file model-policy.default.json)" \
  || { echo 'apply-model-policy-default: model policy default is unavailable' >&2; exit 1; }
if [[ "$policy_file" == "$REPO_DIR/"* ]]; then
  POLICY_PATH="${policy_file#"$REPO_DIR"/}"
else
  POLICY_PATH="${ZF_PACK_REL:-engine}/model-policy.default.json"
fi
LIVE_FILE="$AGENT_HOME/model-policy.json"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/apply-model-policy.XXXXXX")"
trap 'rm -rf -- "$tmp_dir"' EXIT

git -C "$REPO_DIR" fetch origin main
git -C "$REPO_DIR" show "origin/main:$POLICY_PATH" > "$tmp_dir/landed-policy.json"
if ! cmp -s "$policy_file" "$tmp_dir/landed-policy.json"; then
  echo "apply-model-policy-default: checkout default is not the landed origin/main default" >&2
  exit 1
fi

validation_home="$tmp_dir/validation-home"
mkdir -p -- "$validation_home"
(
  export AGENT_HOME="$validation_home" ZF_REPO_DIR="$REPO_DIR"
  while IFS= read -r variable; do
    [[ "$variable" == AGENT_MODEL* ]] && unset "$variable"
  done < <(compgen -e)
  MODEL_POLICY_STRICT_DEFAULT=1 MODEL_POLICY_SOURCE_CHECK_ONLY=1
  source "$SCRIPT_DIR/lib.sh"
  MODEL_POLICY_FILE="$LIVE_FILE"
  model_policy source-check
  model_policy_default_json | jq -S . > "$tmp_dir/deployed-policy.json"
)

mkdir -p -- "$AGENT_HOME"
(
  flock -x 9
  if [[ -f "$LIVE_FILE" ]] && cmp -s "$tmp_dir/deployed-policy.json" "$LIVE_FILE" \
    && [[ "$(stat -c '%a' -- "$LIVE_FILE")" == 600 ]]; then
    echo 'apply-model-policy-default: live policy already matches landed default'
    exit 0
  fi
  if [[ -f "$LIVE_FILE" ]]; then
    backup_file="$(mktemp "$LIVE_FILE.bak.XXXXXX")"
    if ! cp -p -- "$LIVE_FILE" "$backup_file"; then
      rm -f -- "$backup_file"
      exit 1
    fi
    chmod 600 -- "$backup_file"
  fi
  install_file="$(mktemp "$AGENT_HOME/.model-policy.json.XXXXXX")"
  trap 'rm -f -- "$install_file"' EXIT
  cat -- "$tmp_dir/deployed-policy.json" > "$install_file"
  chmod 600 -- "$install_file"
  mv -f -- "$install_file" "$LIVE_FILE"
  echo 'apply-model-policy-default: installed landed default'
) 9>"$LIVE_FILE.lock"
