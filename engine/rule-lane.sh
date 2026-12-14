#!/usr/bin/env bash
# M3 传感器/执行器分离（#4499，spec #4495）：规则文件清单（state/rule-files.json）
# 内的文件是 pipeline 的控制信号。unit 的 diff 碰到清单内文件，落地被拒；supervisor
# （ZF_AGENT_NAME=supervisor）走规则通道：按 2026-10-31 裁决，对触碰文件做语法检查。
# 每次调用都输出一条 rule-lane 判定行（M5 生产事件：落地日志里核对这条线）。
set -euo pipefail

(( $# == 2 )) || { echo "rule-lane: usage: rule-lane.sh <base-sha> <head-sha>" >&2; exit 2; }
base="$1"
head="$2"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_dir="$(git rev-parse --show-toplevel)"
export ZF_REPO_DIR="${ZF_REPO_DIR:-$repo_dir}"
target_remote="$(git -C "$repo_dir" remote get-url pin-source 2>/dev/null || git -C "$repo_dir" remote get-url origin 2>/dev/null || true)"
remote_target_repo="$(sed -E 's#^(git@[^:]+:|[a-z+]+://([^/@]+@)?[^/]+/)##; s#\.git$##' <<<"$target_remote")"
source "$script_dir/config.sh"
factory_config_file="${ZF_FACTORY_CONFIG_FILE:-$AGENT_HOME/factories.json}"
if [[ -n "${ZF_FACTORY_NAME:-}" || ( "${ZF_FACTORY_CONFIGURED:-0}" != 1 && ! -f "$factory_config_file" ) ]]; then
  zf_factory_resolve || exit $?
fi
target_repo="${ZF_FACTORY_TARGET_REPOSITORY:-${ZF_FACTORY_REPO:-$remote_target_repo}}"
target_schema="${target_repo##*/}-rule-files/v1"
source "$script_dir/rule-file-paths.sh"
manifest_file="$(zf_config_file state/rule-files.json)" || {
  echo 'rule-lane: rule manifest is unavailable' >&2
  exit 2
}
if [[ "$manifest_file" == "$repo_dir/"* ]]; then
  manifest_path="${manifest_file#"$repo_dir"/}"
else
  manifest_path="${ZF_PACK_REL:-engine}/state/rule-files.json"
fi
rule_fix_hint='规则改动由 supervisor 落地并通过语法检查；unit PR 即使带回放报告也会拒绝。健康告警请修行为，并挂到根因票下。'

declare -A rule_path_seen=()
rule_paths=()
rule_protect() {
  [[ -z "${rule_path_seen[$1]:-}" ]] || return 0
  rule_path_seen["$1"]=1
  rule_paths+=("$1")
}
rule_protect_manifest_path() {
  local rule_file="$1" path
  rule_manifest_path_aliases "$rule_file" "$repo_dir"
  for path in "${rule_manifest_aliases[@]}"; do
    rule_protect "$path"
  done
}
for manifest_ref in "$base" "$head"; do
  if git cat-file -e "$manifest_ref:$manifest_path" 2>/dev/null; then
    manifest_list="$(git show "$manifest_ref:$manifest_path" | jq -er --arg target_schema "$target_schema" '
      if (.schema == "zf-rule-files/v1" or .schema == $target_schema) and (.files | type == "object")
      then .files | keys[] | strings
      else error("manifest must use the engine or target rule-files schema with a files object") end')" || {
      echo "rule-lane: rule manifest $manifest_path at $manifest_ref is invalid" >&2
      exit 2
    }
    while IFS= read -r rule_file; do
      [[ -n "$rule_file" ]] || continue
      rule_protect_manifest_path "$rule_file"
    done <<< "$manifest_list"
  fi
done

mandatory_list="$(rule_manifest_mandatory_paths "$script_dir/state/rule-files.json")" || {
  echo 'rule-lane: mandatory rule manifest is invalid' >&2
  exit 2
}
while IFS= read -r rule_file; do
  [[ -n "$rule_file" ]] || continue
  rule_protect_manifest_path "$rule_file"
done <<< "$mandatory_list"

mapfile -t changed < <(git diff --name-only --no-renames "$base...$head")
touched=()
for path in "${changed[@]}"; do
  for rule_file in "${rule_paths[@]}"; do
    rule_manifest_path_matches "$path" "$rule_file" && { touched+=("$path"); break; }
  done
done

actor=unit
[[ "${ZF_AGENT_NAME:-}" == supervisor ]] && actor=supervisor

if (( ${#touched[@]} == 0 )); then
  printf 'rule-lane: decision=pass actor=%s touched=0\n' "$actor" >&2
  exit 0
fi

if [[ "$actor" == unit ]]; then
  printf 'rule-lane: decision=unit-reject refused=rule-files actor=%s touched=%s files=%s\n' \
    "${ZF_AGENT_NAME:-unknown}" "${#touched[@]}" "${touched[*]}" >&2
  printf 'rule-lane: %s\n' "$rule_fix_hint" >&2
  exit 1
fi

for path in "${touched[@]}"; do
  # 删除路径在 head 没有内容可检查。
  git cat-file -e "$head:$path" 2>/dev/null || continue
  syntax_status=0
  case "$path" in
    *.json)
      if ! git show "$head:$path" | jq empty >/dev/null 2>&1; then syntax_status=1; fi
      ;;
    *.sh|*.py|*.mjs|*.js)
      if ! syntax_dir="$(mktemp -d)"; then
        syntax_status=1
      else
        syntax_file="$syntax_dir/rule.${path##*.}"
        if ! git show "$head:$path" > "$syntax_file"; then
          syntax_status=1
        else
          case "$path" in
            *.sh) bash -n "$syntax_file" || syntax_status=1 ;;
            *.py) python3 -m py_compile "$syntax_file" || syntax_status=1 ;;
            *.mjs|*.js) node --check "$syntax_file" || syntax_status=1 ;;
          esac
        fi
        rm -rf -- "$syntax_dir"
      fi
      ;;
  esac
  if (( syntax_status != 0 )); then
    printf 'rule-lane: decision=rule-reject refused=syntax path=%s\n' "$path" >&2
    exit 1
  fi
done

printf 'rule-lane: decision=rule-lane actor=supervisor touched=%s check=syntax\n' "${#touched[@]}" >&2
exit 0
