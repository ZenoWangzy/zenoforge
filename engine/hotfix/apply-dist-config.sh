hf_apply_dist_config() {
  [[ $# == 1 ]] || return 2
  local reader="$1" config
  config=$(zf_config_file hotfix.json 2>/dev/null || true)
  [[ -n $config && $config == "$ZF_CONFIG_ROOT/hotfix.json" ]] || {
    printf '%s: missing target configuration: apply_dist\n' "$reader" >&2
    return 1
  }
  jq -e . "$config" >/dev/null 2>&1 || {
    printf '%s: invalid hotfix.json\n' "$reader" >&2
    return 1
  }
  jq -e 'type == "object" and (.apply_dist | type == "object")' "$config" >/dev/null || {
    printf '%s: missing target configuration: apply_dist\n' "$reader" >&2
    return 1
  }
  printf '%s\n' "$config"
}
