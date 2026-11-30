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

[[ -f "$LIVE_FILE" ]] || { echo "apply-model-policy-default: live policy missing; cannot back it up" >&2; exit 1; }
validation_home="$tmp_dir/validation-home"
mkdir -p -- "$validation_home"
cp -- "$LIVE_FILE" "$validation_home/model-policy.json"
(
  export AGENT_HOME="$validation_home" ZF_REPO_DIR="$REPO_DIR"
  while IFS= read -r variable; do
    [[ "$variable" == AGENT_MODEL* ]] && unset "$variable"
  done < <(compgen -e)
  MODEL_POLICY_STRICT_DEFAULT=1 MODEL_POLICY_SOURCE_CHECK_ONLY=1
  source "$SCRIPT_DIR/lib.sh"
  MODEL_POLICY_FILE="$AGENT_HOME/model-policy.json"
  model_policy source-check
)
