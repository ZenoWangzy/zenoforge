declare -F pid_start_id >/dev/null 2>&1 || source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/proc.sh"

scheduler_model_publish() {
  local dir="$1" model="$2" pid="$BASHPID" start boot tmp
  start="$(pid_start_id "$pid")" || return 1
  boot="$(host_boot_id)" || return 1
  tmp="$(mktemp "$dir/.scheduler-codex-model.XXXXXX")" || return 1
  jq -cn --arg model "$model" --argjson pid "$pid" --arg start "$start" --arg boot "$boot" \
    '{model:$model,pid:$pid,start:$start,boot:$boot}' > "$tmp" \
    && mv "$tmp" "$dir/scheduler-codex-model.json"
}

scheduler_model_read() {
  local file="$1/scheduler-codex-model.json" pid start boot model
  [[ -r "$file" ]] || return 1
  pid="$(jq -er '.pid | numbers | select(. > 0 and floor == .)' "$file")" || return 1
  start="$(jq -er '.start | strings | select(length > 0)' "$file")" || return 1
  boot="$(jq -er '.boot | strings | select(length > 0)' "$file")" || return 1
  model="$(jq -er '.model | strings' "$file")" || return 1
  pid_live "$pid" && [[ "$(pid_start_id "$pid")" == "$start" && "$(host_boot_id)" == "$boot" ]] || return 1
  printf '%s\n' "$model"
}
