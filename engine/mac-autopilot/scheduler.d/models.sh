source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d" && pwd -P)/model-not-found-cache.bash"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d" && pwd -P)/quota-scope.sh"

unit_is_critical() {
  jqf -r 'if .critical == true then "true" else "false" end' <<<"$1"
}

has_critical_label() {
  jqf -e 'map(ascii_downcase) | index("critical") != null' <<<"${1:-[]}" >/dev/null
}

flush_focus_alert() {
  ((${#FOCUS_SKIPPED[@]} > 0)) || return 0
  local ids="" id candidate seen state="$A/focus-alert-state.json" last_ids last_epoch now
  local -a unique=()
  for id in "${FOCUS_SKIPPED[@]}"; do
    seen=false
    for candidate in ${unique[@]+"${unique[@]}"}; do [[ "$candidate" == "$id" ]] && seen=true; done
    [[ "$seen" == true ]] || unique+=("$id")
  done
  ids="$(printf '%s\n' "${unique[@]}" | LC_ALL=C sort | awk 'BEGIN{ORS=","}{print}')"
  ids="${ids%,}"
  now="${NOW_EPOCH:-$(date +%s)}"
  last_ids=""
  last_epoch=0
  last_ids="$(jqf_optional_file "$state" -r '.ids // empty' 2>/dev/null || true)"
  last_epoch="$(jqf_optional_file "$state" -r '.epoch // 0' 2>/dev/null || true)"
  [[ "$last_epoch" =~ ^[0-9]+$ ]] || last_epoch=0
  if [[ "$ids" == "$last_ids" ]] && (( now - last_epoch < 1800 )); then return 0; fi
  echo "[$STAMP] focus: ${#unique[@]} units queued ($ids)" >> "$A/alerts/focus.md"
  jqf -cn --arg ids "$ids" --argjson epoch "$now" '{ids:$ids,epoch:$epoch}' > "$state.tmp" \
    && mv "$state.tmp" "$state"
}

# 会话按角色分开复用（L18 + 评审独立性）：rereview 只续评审会话，repair 只续修复会话。
session_role() { case "$1" in review|rereview) echo review ;; *) echo repair ;; esac; }
PICK_PROVIDER="${PICK_PROVIDER:-}"
PICK_ROUTE_PROVIDER="${PICK_ROUTE_PROVIDER:-}"
PICK_HARD="${PICK_HARD:-false}"
PICK_REASON="${PICK_REASON:-configured}"
PICK_SERVICE_TIER="${PICK_SERVICE_TIER:-}"
provider_of() {
  case "$(review_identity_family "$1" 2>/dev/null || true)" in
    codex) echo codex ;;
    glm) echo zcode ;;
    claude) echo claude ;;
    *) echo unknown ;;
  esac
}
unit_same_family_review_enabled() { [[ "${CFG:-null}" != null ]] && jqf -e '.models.require_cross_family_review == false' <<<"$CFG" >/dev/null 2>&1; }
effective_dispatch_model() {
  DISPATCH_MODEL="$1"; DISPATCH_MODEL_SOURCE=configured; DISPATCH_MODEL_TIER=""
  if [[ "$3" == codex && -n "${CODEX_MODEL:-}" ]]; then
    if [[ "$2" == implement || "$2" == repair ]] \
      && { [[ "$4" == true ]] || jqf -e 'any(.labels[]?; . == "hotfix")' <<<"$5" >/dev/null; } \
      && model_not_found_cache_has "$CODEX_MODEL"; then
      DISPATCH_MODEL_SOURCE=model-not-found-cache
    else
      DISPATCH_MODEL="$CODEX_MODEL"; DISPATCH_MODEL_SOURCE=CODEX_MODEL
      DISPATCH_MODEL_TIER="$(jqf -r --arg m "$1" '[.models[] | select(type=="array") | select(.[0]==$m) | .[2] // empty][0] // empty' <<<"$CFG")"
      DISPATCH_MODEL_TIER="${DISPATCH_MODEL_TIER:-${PICK_SERVICE_TIER:-default}}"
    fi
  fi
  dispatch_model_allowed "$DISPATCH_MODEL" "$2" "$3" "$4" "${5:-}" "${6:-}"
}
dispatch_model_allowed() {
  local role="$2" unit_json="${5:-}" effort="${6:-}" author author_family reviewer_family
  case "$2:$3:$4" in
    review:*:*|rereview:*:*)
      role=review
      if [[ "$3" == claude ]]; then
        role=review_fallback
        [[ "$3:$1:$effort" == "$(model_policy identity review 2>/dev/null || true)" ]] && role=review
      fi
      if [[ -n "$unit_json" ]] && author="$(unit_review_author_identity "$unit_json" 2>/dev/null)"; then
        author_family="$(review_identity_family "$author" 2>/dev/null || true)"
        reviewer_family="$(review_identity_family "$3:$1:$effort" 2>/dev/null || true)"
        if [[ -n "$author_family" && "$reviewer_family" == "$author_family" ]]; then
          unit_same_family_review_enabled && review_same_family_model_allowed "$author" "$3:$1:$effort" || return 1
          role=unit-review-same-family
        fi
      fi
      ;;
    implement:claude:*|repair:claude:*) role=hand-claude ;;
    implement:zcode:*|repair:zcode:*) role=hand-zcode ;;
    implement:*:true|repair:*:true) role=production ;;
    implement:*:*|repair:*:*) role=work ;;
  esac
  model_policy_model_allowed_for_role "$1" "$role"
}
cooling() { # provider → 成功(0) 表示仍在冷却
  local until read_status peer_status
  if until="$(jqf_optional_file "$COOLDOWN" -r --arg p "$1" '.[$p] // 0' 2>/dev/null)"; then :
  else
    read_status=$?
    (( read_status == 64 )) || return "$read_status"
    until=0
  fi
  if [[ "$until" =~ ^[0-9]+$ ]] && (( until > NOW_EPOCH )); then return 0; fi
  if declare -F coord_provider_peer_cooling >/dev/null 2>&1; then
    if coord_provider_peer_cooling "$1"; then return 0; else peer_status=$?; fi
    (( peer_status == 1 )) || return 0
  fi
  return 1
}
start_cooldown() { # provider reason
  # 账号会话/用量上限按小时重置，冷却 30 分钟；模型满载/过载/429 是几分钟的瞬时状态，冷却 5 分钟
  # （10-22 一次 luna "at capacity" 让全部 codex worker 停了 30 分钟）。
  local min=30
  [[ "$2" =~ (hit\ your|usage\ limit|quota) ]] || min=5
  [[ -f "$COOLDOWN" ]] || echo '{}' > "$COOLDOWN"
  jqf --arg p "$1" --argjson u "$((NOW_EPOCH + min * 60))" '.[$p]=$u' "$COOLDOWN" | write_state "$COOLDOWN"
  echo "[$STAMP] PROVIDER-COOLDOWN provider=$1 ${min}min: $2" >> "$A/alerts/waste.md"
  say "provider $1 cooling down ${min}min: $2"
}
# 模型族禁用名单与 lib.d/model-policy.sh 同源（目标配置 → pack → 引擎默认的 model-policy.default.json）。
# 调度器的 models.* 是运维配的，可能点名 policy 禁用的族（11-03：models.review=claude-haiku-5-5 对
# claude 禁用族）：这里按整个词元匹配（claude-haiku-5-5 含 claude、gpt-6.1-terra 含 terra），与
# model_policy live 扫描的 prohibited() 同一语义。
declare -a MODEL_POLICY_FORBIDDEN_WORDS=()
model_policy_forbidden_words() { # → 0；首次调用把禁用词读进 MODEL_POLICY_FORBIDDEN_WORDS
  local f
  (( ${#MODEL_POLICY_FORBIDDEN_WORDS[@]} )) && return 0
  f="${MODEL_POLICY_FORBIDDEN_FILE:-$(sched_config_file model-policy.default.json 2>/dev/null || true)}"
  [[ -n "$f" && -r "$f" ]] || return 0
  mapfile -t MODEL_POLICY_FORBIDDEN_WORDS < <(jq -r '.forbidden[]?' "$f" 2>/dev/null || true)
  return 0
}
model_forbidden_by_policy() { # model [role] → 0 = 禁用族；1 = 允许
  local word role="${2:-}"
  if [[ -n "$role" ]]; then
    model_policy_model_allowed_for_role "$1" "$role" && return 1
    return 0
  fi
  model_policy_forbidden_words
  for word in ${MODEL_POLICY_FORBIDDEN_WORDS[@]+"${MODEL_POLICY_FORBIDDEN_WORDS[@]}"}; do
    [[ "$word" =~ ^[A-Za-z0-9.-]+$ ]] || continue
    grep -Eiq "(^|[^a-z0-9])${word//./\\.}([^a-z0-9]|$)" <<<"$1" && return 0
  done
  return 1
}
# 配置加载时的坏组合检查：models.* 点名禁用族只说一次（按 models 配置状态去重）——派发点 pick() 会
# 跳过禁用键，这里让运维在配置一落地就看见，而不是从「评审换了模型」倒查。
warn_forbidden_model_config() { # → say 一行点名全部违规键；无违规或已告警过同状态则静默
  local sig key m bad="" skipped=0
  sig="$(jqf -cS '.models // {}' <<<"$CFG" | cksum | cut -d' ' -f1)"
  [[ "$(cat "$A/.models-policy-warned" 2>/dev/null || true)" == "$sig" ]] && return 0
  printf '%s' "$sig" > "$A/.models-policy-warned"
  while IFS=$'\t' read -r key m; do
    [[ -n "$m" ]] || continue
    if model_forbidden_by_policy "$m" "$key"; then bad+="models.$key=$m "; skipped=1; fi
  done < <(jqf -r '.models // {} | to_entries[] | select(.value | type == "array") | "\(.key)\t\(.value[0] // "")"' <<<"$CFG")
  (( skipped )) || return 0
  say "config models name forbidden model families (pick() skips these keys per model policy): ${bad%, }"
}
model_tuple_field() { # models key + tuple index → field; non-array model settings are skipped
  jqf -r --arg k "$1" --argjson index "$2" '(.models[$k] | select(type == "array"))[$index] // empty' <<<"$CFG"
}
pick_configured_model() { # role [unit-json] → PICK_MODEL/PICK_EFFORT；主模型不可用（禁用族或提供方冷却）时按序用下一个键；都不可用返回 1
  # 带 hotfix 标签的单元先用 models.<role>_hotfix（维护者 2026-10-29：生产热修单都给 terra high 做）。
  # 键序固定（hotfix → role → role_fallback），禁用族键永远跳过并记日志：同一配置每次解析到同一个模型。
  local key m effort service_tier fallback_tuple fallback_model fallback_effort keys=("$1" "$1_fallback") forbidden_hit="" codex_week_hit=""
  jqf -e 'any(.labels[]?; . == "hotfix")' <<<"${2:-"{}"}" >/dev/null 2>&1 && keys=("$1_hotfix" "${keys[@]}")
  for key in "${keys[@]}"; do
    m="$(model_tuple_field "$key" 0)"
    [[ -n "$m" ]] || continue
    local policy_role="$1"
    [[ "$key" != "${1}_fallback" ]] || policy_role="$key"
    if model_forbidden_by_policy "$m" "$policy_role"; then
      say "models.$key=$m is a forbidden family per model policy; skipping to the next key"
      forbidden_hit="$key=$m"
      continue
    fi
    cooling "$(provider_of "$m")" && continue
    [[ "$(provider_of "$m")" != codex ]] || ! codex_week_stopped || { codex_week_hit=1; continue; }
    effort="$(model_tuple_field "$key" 1)"; service_tier="$(model_tuple_field "$key" 2)"
    if [[ "$key" == implement_hotfix ]] && model_not_found_cache_has "$m"; then
      fallback_tuple="$(model_not_found_fallback_tuple)" || continue
      IFS=$'\t' read -r fallback_model fallback_effort <<<"$fallback_tuple"
      say "model-not-found cache swap key=$key from=$m to=$fallback_model effort=$fallback_effort"
      m="$fallback_model"; effort="$fallback_effort"; service_tier=""
    fi
    PICK_MODEL="$m"; PICK_EFFORT="$effort"
    PICK_PROVIDER="$(provider_of "$m")"; PICK_HARD=false; PICK_REASON="configured-$key"
    PICK_SERVICE_TIER="$service_tier"
    return 0
  done
  if [[ -n "$forbidden_hit" ]]; then
    say "no $1 model available ($forbidden_hit is forbidden and no allowed key is configured)"
  elif [[ -n "$codex_week_hit" ]]; then
    say "no $1 model available (codex week stopped)"
  else
    say "no $1 model available (provider cooldown)"
  fi
  return 1
}

model_policy_role_fields() { # role -> provider, model, effort, service tier for an enabled policy role
  command jq -er --arg role "$1" '
    .roles[$role] as $r
    | select(($r | type) == "object" and $r.disabled != true
        and ($r.provider | type) == "string" and ($r.model | type) == "string"
        and ($r.effort | type) == "string")
    | [$r.provider, $r.model, $r.effort, ($r.service_tier // "")] | @tsv
  ' <<<"${SCHED_MODEL_POLICY_JSON-}"
}

# A tick outlives a quota read, and a read newer than a tick-start NOW_EPOCH reads as unknown: callers pass the current time.
zcode_paced() { # command... -> run it with the current time, not the tick's start
  NOW_EPOCH="$(date +%s)" "$@"
}

pick_zcode_implementer() { # [unit JSON], configured hand-zcode identity -> PICK_* only with a fresh, available quota
  local fields provider model effort tier status
  fields="$(model_policy_role_fields hand-zcode 2>/dev/null || true)"
  [[ -n "$fields" ]] || return 1
  IFS=$'\t' read -r provider model effort tier <<<"$fields"
  [[ "$provider" == zcode ]] || return 1
  model_policy_model_allowed_for_role "$model" hand-zcode || return 1
  zf_zcode_bin_argv >/dev/null 2>&1 || return 1
  zcode_provider_config_model_matches "zcode:$model:$effort" || return 1
  status="$(zcode_paced zcode_quota_status)"
  [[ "$status" == available ]] || return 1
  cooling zcode && return 1
  PICK_PROVIDER=zcode; PICK_MODEL="$model"; PICK_EFFORT="$effort"; PICK_HARD=false; PICK_SERVICE_TIER="$tier"
  return 0
}

pick_claude_implementer() { # hand-claude policy identity -> PICK_* unless the CLI is missing, the policy refuses it, or Claude is held
  local fields provider model effort tier
  fields="$(model_policy_role_fields hand-claude 2>/dev/null || true)"
  [[ -n "$fields" ]] || return 1
  IFS=$'\t' read -r provider model effort tier <<<"$fields"
  [[ "$provider" == claude ]] || return 1
  model_policy_model_allowed_for_role "$model" hand-claude || return 1
  command -v claude >/dev/null 2>&1 || return 1
  quota_marker_blocks claude implement >/dev/null && return 1
  cooling claude && return 1
  PICK_PROVIDER=claude  # own line: the source scan flags a forbidden family name beside a model assignment
  PICK_MODEL="$model"; PICK_EFFORT="$effort"; PICK_HARD=false; PICK_SERVICE_TIER=""
  return 0
}

# codex_week_stopped lives in lib.d/codex-budget.sh (shared with run-triage*.sh); scheduler.sh and the tests source it first.
pick_codex_work_identity() { # work policy role, with legacy models.implement as an install-compatible fallback
  local fields provider model effort tier host_effort host_provider hotfix=false
  jqf -e 'any(.labels[]?; . == "hotfix")' <<<"$1" >/dev/null 2>&1 && hotfix=true
  if [[ "$hotfix" == true ]] \
    && ! jq -e '.roles.work.model | strings | length > 0' "${MODEL_POLICY_FILE:-/dev/null}" >/dev/null 2>&1; then
    if pick_configured_model implement "$1" && [[ "$PICK_PROVIDER" == codex ]]; then
      effective_dispatch_model "$PICK_MODEL" implement codex false "$1" || return 1
      PICK_MODEL="$DISPATCH_MODEL"
      host_effort="$(jq -r '.roles.work.effort // empty' "${MODEL_POLICY_FILE:-/dev/null}" 2>/dev/null || true)"
      host_provider="$(jq -r '.roles.work.provider // empty' "${MODEL_POLICY_FILE:-/dev/null}" 2>/dev/null || true)"
      [[ -z "$host_provider" || "$host_provider" == codex ]] || return 1
      PICK_EFFORT="${host_effort:-$PICK_EFFORT}"
      command -v codex >/dev/null 2>&1 || return 1
      quota_marker_blocks codex implement >/dev/null && return 1
      cooling codex && return 1
      return 0
    fi
  fi
  fields="$(model_policy_role_fields work 2>/dev/null || true)"
  if [[ -n "$fields" ]]; then
    IFS=$'\t' read -r provider model effort tier <<<"$fields"
    [[ "$provider" == codex ]] || return 1
    effective_dispatch_model "$model" implement codex false "$1" || return 1
    model="$DISPATCH_MODEL"
    PICK_PROVIDER=codex; PICK_MODEL="$model"; PICK_EFFORT="$effort"; PICK_HARD=false; PICK_SERVICE_TIER="$tier"
  else
    pick_configured_model implement "$1" || return 1
    [[ "$PICK_PROVIDER" == codex ]] || return 1
  fi
  command -v codex >/dev/null 2>&1 || return 1
  if [[ "$hotfix" == true ]]; then
    quota_marker_blocks codex implement >/dev/null && return 1
  else
  { quota_marker_blocks codex implement >/dev/null || snapshot_week_at "${CODEX_IMPLEMENT_STOP_PCT:-101}" "${CODEX_QUOTA_SNAPSHOT_FILE:-${AGENT_HOME:-$HOME/.zenoforge}/codex-quota.json}" || codex_week_paced; } && ! codex_credits_open implement && return 1 # row 980 pace line; the hotfix branch above is exempt
  fi
  cooling codex && return 1
  return 0
}

hard_implementer_fields() { # optional models.hard; otherwise use the production policy role
  local hard model effort provider tier fields fallback_tuple fallback_model fallback_effort host_effort host_provider
  hard="$(jqf -c '.models.hard // empty' <<<"$CFG")"
  if jq -e '.roles.production.model | strings | length > 0' "${MODEL_POLICY_FILE:-/dev/null}" >/dev/null 2>&1; then hard=""; fi
  if [[ -n "$hard" ]]; then
    case "$(command jq -r 'type' <<<"$hard")" in
      array)
        model="$(command jq -r '.[0] // empty' <<<"$hard")"
        effort="$(command jq -r '.[1] // empty' <<<"$hard")"
        tier="$(command jq -r '.[2] // empty' <<<"$hard")"
        ;;
      object)
        model="$(command jq -r '.model // empty' <<<"$hard")"
        effort="$(command jq -r '.effort // empty' <<<"$hard")"
        tier="$(command jq -r '.service_tier // empty' <<<"$hard")"
        provider="$(command jq -r '.provider // empty' <<<"$hard")"
        ;;
      *) return 1 ;;
    esac
    if [[ "$model" == codex:* || "$model" == zcode:* ]]; then
      provider="${model%%:*}"; model="${model#*:}"
    fi
    [[ -n "${provider:-}" ]] || provider="$(provider_of "$model")"
    [[ -n "$model" && -n "$effort" ]] || return 1
  else
    fields="$(model_policy_role_fields production 2>/dev/null || true)"
    [[ -n "$fields" ]] || return 1
    IFS=$'\t' read -r provider model effort tier <<<"$fields"
  fi
  host_effort="$(jq -r '.roles.production.effort // empty' "${MODEL_POLICY_FILE:-/dev/null}" 2>/dev/null || true)"
  host_provider="$(jq -r '.roles.production.provider // empty' "${MODEL_POLICY_FILE:-/dev/null}" 2>/dev/null || true)"
  effort="${host_effort:-$effort}"; provider="${host_provider:-$provider}"
  if [[ "$provider" == codex && -n "${CODEX_MODEL:-}" ]] && ! model_not_found_cache_has "$CODEX_MODEL"; then model="$CODEX_MODEL"; fi
  if model_not_found_cache_has "$model"; then
    fallback_tuple="$(model_not_found_fallback_tuple)" || return 1
    IFS=$'\t' read -r fallback_model fallback_effort <<<"$fallback_tuple"
    say "model-not-found cache swap hard-tier from=$model to=$fallback_model effort=$fallback_effort"
    model="$fallback_model"; effort="$fallback_effort"; provider=codex; tier=""
  fi
  [[ "$provider" == codex || "$provider" == zcode || "$provider" == claude ]] || return 1
  PICK_PROVIDER="$provider"; PICK_MODEL="$model"; PICK_EFFORT="$effort"; PICK_SERVICE_TIER="${tier:-}"
}

provider_runtime_ready() { # provider model [role] [unit JSON] -> runnable, policy-authorized and not held
  local provider="$1" model="$2" role="${3:-work}"
  # production is the explicitly configured hard tier; its family can differ
  # from work's allowed families (for example Terra), by design.
  model_policy_model_allowed_for_role "$model" "$role" || return 1
  cooling "$provider" && return 1
  case "$provider" in
    codex) { codex_week_stopped && { [[ "$role" != production ]] || ! codex_credits_open implement; }; } && return 1; command -v codex >/dev/null 2>&1 ;;
    zcode)
      [[ "$(zcode_paced zcode_quota_status)" == available ]] || return 1
      zf_zcode_bin_argv >/dev/null 2>&1 && zcode_provider_config_model_matches "zcode:$model:${PICK_EFFORT:-max}"
      ;;
    claude) ! quota_marker_blocks claude implement >/dev/null && command -v claude >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

unit_hard_escalated() { # unit JSON -> true after the two-repair cap
  command jq -e 'any((.history // [])[]?; .stage == "hard-escalation")' \
    <<<"$1" >/dev/null 2>&1
}

# scheduler.sh runs once per tick; this process-local cache avoids repeating provider probes across units.
declare -A IMPLEMENT_ROUTE_REVIEWABILITY_CACHE=()
IMPLEMENT_DEFER_UNTIL=0; IMPLEMENT_DEFER_FAMILY="" # claude route: earliest end epoch of a timed hold on an other-family reviewer

implement_route_review_identity_available() { # identity role author-family -> check route reviewability without starting a recovery probe
  local identity="$1" role="$2" author_family="$3" provider="${1%%:*}" model="${1#*:}"; model="${model%:*}"
  if [[ "$provider" == codex ]]; then
    model_policy_model_allowed_for_role "$model" "$role" || { IMPLEMENT_REVIEWER_REASON=policy-refused; return 1; }
    cooling codex && { IMPLEMENT_REVIEWER_REASON=codex-hold; return 1; }
    [[ -e "${CODEX_PROVIDER_PROBE_REQUIRED_FILE:-}" ]] && { IMPLEMENT_REVIEWER_REASON=codex-probe-required; return 1; }
    if quota_marker_blocks codex review >/dev/null && ! codex_credits_review_open "$author_family"; then
      IMPLEMENT_REVIEWER_REASON=codex-hold
      return 1
    fi
    codex_probe_ok || { IMPLEMENT_REVIEWER_REASON=codex-probe-missing; return 1; }
    command -v codex >/dev/null 2>&1 || { IMPLEMENT_REVIEWER_REASON=codex-cli-missing; return 1; }
    IMPLEMENT_REVIEWER_REASON=""
    return 0
  fi
  if review_identity_available "$identity" "$role" "$author_family"; then
    IMPLEMENT_REVIEWER_REASON=""
    return 0
  fi
  IMPLEMENT_REVIEWER_REASON="$(review_identity_unavailable_reason "$identity" "$role")"
  return 1
}

implement_review_hold_until() { # identity -> the end epoch of its provider's quota marker or cooldown while in force, else returns 1
  local provider="${1%%:*}" now until="" cool e best=0
  now="$(date +%s)"
  case "$provider" in
    codex) until="$(codex_unavailable_until 2>/dev/null || cat "$(_quota_marker_file codex)" 2>/dev/null || true)" ;;
    zcode) until="$(cat "$(_quota_marker_file zcode)" 2>/dev/null || true)" ;;
    *) return 1 ;;
  esac
  cool="$(jqf -r --arg p "$provider" '.[$p] // 0' "$COOLDOWN" 2>/dev/null || true)"
  for e in "$until" "$cool"; do
    [[ "$e" =~ ^[0-9]+$ ]] && (( e > now && e > best )) && best="$e"
  done
  (( best > 0 )) && printf '%s\n' "$best"
}

implement_claude_review_backlog() { # -> unfinished units whose current head is Claude-authored and waits on a review (the deferred route's cap)
  local u author n=0
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    if author="$(unit_review_author_identity "$u" 2>/dev/null)" && [[ "$(review_identity_family "$author" 2>/dev/null)" == claude ]]; then n=$((n + 1)); fi
  done < <(jqf -c '.units[] | select(.stage | IN("review-pending","rereview-pending","review","rereview","implement","repair"))' "$UNITS" 2>/dev/null)
  printf '%s\n' "$n"
}

implement_claude_deferred_route() { # Claude may stay routed while a timed hold keeps its other-family reviewer out; the caller caches the answer per tick
  local waiting cap
  (( IMPLEMENT_DEFER_UNTIL > 0 )) || return 1
  [[ "${MAX:-}" =~ ^[0-9]+$ ]] || return 1
  cap=$(( MAX * 2 )); waiting="$(implement_claude_review_backlog)"
  if (( waiting >= cap )); then IMPLEMENT_REVIEWER_REASON=deferred-review-cap; return 1; fi
  say "implement-route deferred-review family=claude reviewer=$IMPLEMENT_DEFER_FAMILY until=$IMPLEMENT_DEFER_UNTIL waiting=$waiting/$cap"
}

implement_family_has_other_reviewer() { # family -> 0 when review dispatch can select another family now
  local family="$1" codex_identity glm_identity sonnet_identity cross other="" candidate candidate_family candidate_role reason first_reason="" hold claude_marker_held=false allow_same_family=false author_identity=""
  IMPLEMENT_DEFER_UNTIL=0; IMPLEMENT_DEFER_FAMILY=""
  unit_same_family_review_enabled && allow_same_family=true
  codex_identity="$(review_identity_for_model "$(model_tuple_field review 0)" "$(model_tuple_field review 1)" 2>/dev/null || true)"
  glm_identity="$(review_identity_for_model "$(model_tuple_field review_cross 0)" "$(model_tuple_field review_cross 1)" 2>/dev/null || true)"
  sonnet_identity="$(review_identity_for_model "$(model_tuple_field review_fallback 0)" "$(model_tuple_field review_fallback 1)" 2>/dev/null || true)"
  case "$family" in
    codex) cross="$glm_identity"; author_identity="$(model_policy identity work 2>/dev/null || true)" ;;
    glm) cross="$codex_identity" ;;
    claude)
      author_identity="$(model_policy identity hand-claude 2>/dev/null || true)"
      cross="${glm_identity:-$codex_identity}"
      case "$(review_identity_family "$cross" 2>/dev/null || true)" in
        glm) other="$codex_identity" ;;
        codex) other="$glm_identity" ;;
        claude) other="$codex_identity" ;;
      esac
      [[ "$other" == "$cross" ]] && other=""
      ;;
    *) IMPLEMENT_REVIEWER_REASON=review-config; return 1 ;;
  esac
  local -a pool=("$cross" "$other" "$sonnet_identity")
  local -A reviewer_families=()
  if routing_configured; then
    mapfile -t pool < <(routing_review_candidates "$family" "$codex_identity" "$glm_identity" "$sonnet_identity")
    if [[ "$allow_same_family" == true ]]; then pool+=("$codex_identity" "$glm_identity" "$sonnet_identity"); fi
  fi
  for candidate in "${pool[@]}"; do
    candidate_family="$(review_identity_family "$candidate" 2>/dev/null || true)"
    [[ -n "$candidate_family" ]] || continue
    if [[ "$candidate_family" == "$family" ]]; then
      [[ "$allow_same_family" == true ]] && review_same_family_model_allowed "$author_identity" "$candidate" || continue
      candidate_role=unit-review-same-family
    else
      candidate_role=review
    fi
    if [[ "$candidate_family" == claude && "$candidate_family" != "$family" ]]; then candidate_role=review_fallback; [[ "$candidate" =~ ^claude:claude-(haiku|sonnet)- ]] || continue; fi
    reviewer_families[$candidate_family]=1
    if implement_route_review_identity_available "$candidate" "$candidate_role" "$family"; then return 0; fi
    reason="$IMPLEMENT_REVIEWER_REASON"
    if [[ "$candidate_family" == claude && ( "$reason" == 'claude hold' || "$reason" == 'claude week-stop' ) ]]; then reason=reviewer-held:claude; fi
    [[ -z "$first_reason" && -n "$reason" ]] && first_reason="${reason// /-}"
    if [[ "$candidate_family" == claude ]] && quota_marker_blocks claude review >/dev/null; then claude_marker_held=true; fi
    if [[ "$family" == claude && "$reason" == *hold ]] && hold="$(implement_review_hold_until "$candidate")"; then
      if (( IMPLEMENT_DEFER_UNTIL == 0 || hold < IMPLEMENT_DEFER_UNTIL )); then IMPLEMENT_DEFER_UNTIL="$hold"; IMPLEMENT_DEFER_FAMILY="$candidate_family"; fi
    fi
  done
  if [[ "$claude_marker_held" == true && "${#reviewer_families[@]}" == 1 ]]; then IMPLEMENT_REVIEWER_REASON=reviewer-held:claude
  else IMPLEMENT_REVIEWER_REASON="${first_reason:-review-config}"; fi
  return 1
}

implement_route_family_reviewable() { # family -> log the skip and alert head-watch once per family/hour
  local family="${1/zcode/glm}" reason
  if [[ -n "${IMPLEMENT_ROUTE_REVIEWABILITY_CACHE[$family]+x}" ]]; then
    IMPLEMENT_REVIEWER_REASON="${IMPLEMENT_ROUTE_REVIEWABILITY_CACHE[$family]}"
  elif zcode_paced implement_family_has_other_reviewer "$family"; then
    IMPLEMENT_ROUTE_REVIEWABILITY_CACHE[$family]=available
    IMPLEMENT_REVIEWER_REASON=available
  else
    [[ "$family" == claude ]] && implement_claude_deferred_route && IMPLEMENT_REVIEWER_REASON=available
    IMPLEMENT_ROUTE_REVIEWABILITY_CACHE[$family]="${IMPLEMENT_REVIEWER_REASON:-review-config}"
  fi
  [[ "$IMPLEMENT_REVIEWER_REASON" == available ]] && return 0
  if [[ " ${IMPLEMENT_ROUTE_SKIPS:-} " != *" $family "* ]]; then
    IMPLEMENT_ROUTE_SKIPS="${IMPLEMENT_ROUTE_SKIPS:-} $family"
    reason="${IMPLEMENT_REVIEWER_REASON:-review-config}"; reason="${reason// /-}"
    if [[ "$IMPLEMENT_REVIEWER_REASON" == reviewer-held:claude ]]; then
      say "implement-route deferred-review family=$family reviewer=claude reason=$reason"
    else
      say "implement-route unreviewable family=$family reason=$reason"
    fi
    mkdir -p "$AGENT_HOME/logs"
    grep -F "${STAMP:0:13}" "$AGENT_HOME/logs/head-watch.alerts" 2>/dev/null | grep -Fq "IMPLEMENT-ROUTE-UNREVIEWABLE family=$family " \
      || printf '%s IMPLEMENT-ROUTE-UNREVIEWABLE family=%s reason=%s\n' "$STAMP" "$family" "$reason" >> "$AGENT_HOME/logs/head-watch.alerts"
  fi
  return 1
}

claude_share_allowed() { # routed Claude is allowed by its quota order unless implement=false; otherwise models.implement_share.claude must be set
  if routing_configured; then ( source "$SCHEDULER_AGENT_LIB" && ! routing_implement_off claude ); else [[ "$(jqf -r '.models.implement_share.claude // 0' <<<"$CFG")" != 0 ]]; fi
}

pick_routed_implementer() { # unit sticky-provider -> PICK_* from the first routed family (most quota first) that runs and has a reviewer
  local u="$1" sticky="$2" fam
  local -a order=() ranked=()
  mapfile -t order < <(routing_implement_family_order | sed 's/^glm$/zcode/')
  if [[ -n "$sticky" && " ${order[*]} " == *" $sticky "* ]]; then # a repair stays on its provider while that provider is still routed
    ranked=("$sticky"); for fam in "${order[@]}"; do [[ "$fam" == "$sticky" ]] || ranked+=("$fam"); done; order=("${ranked[@]}")
  fi
  for fam in "${order[@]}"; do
    implement_route_family_reviewable "$fam" || continue
    case "$fam" in
      claude) pick_claude_implementer ;;
      codex) pick_codex_work_identity "$u" ;;
      zcode) pick_zcode_implementer "$u" ;;
    esac || continue
    PICK_ROUTE_PROVIDER="$fam"; PICK_HARD=false; PICK_REASON=routed-primary
    [[ "$fam" == "${order[0]}" ]] || PICK_REASON="routed-fallback-$fam"
    return 0
  done
  say "no implementation provider available (routing: no routed family runnable with an other-family reviewer)"
  return 1
}

# 11-21 (row 905): the dispatch hold runs before pick_implementer, so its zc backend ask (the zc measured memory peak)
# rests on what is cheap and known pre-pick: the unit's sticky implement provider, or a Codex quota hold, which
# pick_implementer below fails codex-assigned work over to zcode. Sticky Claude stays backend-less: it never leaves.
codex_quota_held() { quota_marker_blocks codex implement >/dev/null; }
dispatch_known_zcode_start() { # unit-json -> 0 while the coming implement/repair start is known to run on zcode
  local sticky=""
  [[ -n "${1:-}" ]] && sticky="$(jqf -r '.implement_provider // empty' <<<"$1" 2>/dev/null || true)"
  [[ "$sticky" == zcode ]] && return 0
  [[ "$sticky" == claude ]] && return 1
  codex_quota_held
}

pick_implementer() { # unit JSON -> deterministic sticky assignment plus quota failover
  local u="$1" assigned actual preferred reason issue hash bucket zcode_share claude_share codex_share sum=0 status
  local route_start route_candidate route_share selected="" IMPLEMENT_ROUTE_SKIPS=""
  local -a route_order=(zcode claude codex)
  if unit_hard_escalated "$u"; then
    hard_implementer_fields || { say "no hard implementation identity available"; return 1; }
    actual="$PICK_PROVIDER"
    implement_route_family_reviewable "$actual" && provider_runtime_ready "$actual" "$PICK_MODEL" production "$u" || {
      if claude_share_allowed \
          && implement_route_family_reviewable claude && pick_claude_implementer; then
        PICK_ROUTE_PROVIDER=claude; PICK_HARD=true; PICK_REASON=hard-fallback-claude
        return 0
      fi
      if ( source "$SCHEDULER_AGENT_LIB" && ! routing_implement_off glm ) && implement_route_family_reviewable glm && pick_zcode_implementer "$u"; then
        PICK_ROUTE_PROVIDER=zcode; PICK_HARD=true; PICK_REASON=hard-fallback-zcode
        return 0
      fi
      say "hard implementation provider unavailable provider=$actual unit=$(jqf -r '.id // empty' <<<"$u")"
      return 1
    }
    PICK_ROUTE_PROVIDER="$actual"; PICK_HARD=true
    PICK_REASON=hard-production
    return 0
  fi

  assigned="$(jqf -r '.implement_route_provider // empty' <<<"$u")"
  actual="$(jqf -r '.implement_provider // empty' <<<"$u")"
  if routing_configured; then pick_routed_implementer "$u" "$actual"; return $?; fi
  claude_share="$(jqf -r '.models.implement_share.claude // 0' <<<"$CFG")"  # absent = off: an engine upgrade alone never routes to Claude
  zcode_share="$(jqf -r '.models.implement_share.zcode // 0' <<<"$CFG")"
  codex_share="$(jqf -r '.models.implement_share.codex // 100' <<<"$CFG")"
  if [[ "$zcode_share" =~ ^[0-9]+$ && "$claude_share" =~ ^[0-9]+$ && "$codex_share" =~ ^[0-9]+$ ]] \
      && (( zcode_share <= 100 && claude_share <= 100 && codex_share <= 100 )); then
    sum=$((zcode_share + claude_share + codex_share))
  fi
  if [[ "$assigned" != codex && "$assigned" != zcode && "$assigned" != claude ]]; then
    if [[ "$actual" == codex || "$actual" == zcode || "$actual" == claude ]]; then
      assigned="$actual"
      reason="sticky-$actual"
    else
      if (( sum == 100 )); then
        issue="$(jqf -r '.issue // .id // empty' <<<"$u")"
        hash="$(printf '%s' "$issue" | cksum | awk '{print $1 % 100}')"
        # Buckets are laid out zcode, claude, codex: claude=0 leaves every unit where the two-way split put it.
        if (( hash < zcode_share )); then assigned=zcode
        elif (( hash < zcode_share + claude_share )); then assigned=claude
        else assigned=codex; fi
      else
        assigned=codex
      fi
      reason="share-$assigned"
    fi
  else
    reason="sticky-$assigned"
  fi
  preferred="$assigned"
  if [[ "$actual" == codex || "$actual" == zcode || "$actual" == claude ]]; then
    preferred="$actual"
    reason="sticky-$actual"
  fi
  case "$preferred" in
    zcode) route_start=0 ;; claude) route_start=1 ;; codex) route_start=2 ;;
    *) say "no implementation family with an eligible other-family reviewer"; return 1 ;;
  esac
  local -A route_shares=([zcode]="$zcode_share" [claude]="$claude_share" [codex]="$codex_share")
  if [[ "$preferred" == claude && "$claude_share" == 0 ]]; then
    selected="$preferred" # the share-off branch below checks only its Codex/GLM fallbacks
  else
    for route_candidate in "${route_order[@]:route_start}" "${route_order[@]:0:route_start}"; do
      [[ "$route_candidate" == "$preferred" || "$sum" == 100 ]] || continue
      route_share="${route_shares[$route_candidate]}"
      if [[ "$route_candidate" != "$preferred" ]]; then
        [[ "$route_share" =~ ^[0-9]+$ ]] && (( route_share > 0 )) || continue
      fi
      if implement_route_family_reviewable "$route_candidate"; then selected="$route_candidate"; break; fi
    done
  fi
  if [[ -z "$selected" ]]; then
    reason="${IMPLEMENT_REVIEWER_REASON:-review-config}"; reason="${reason// /-}"
    say "no implementation family has an eligible other-family reviewer reason=$reason"
    return 1
  fi
  if [[ "$selected" != "$preferred" ]]; then
    assigned="$selected"; preferred="$selected"; reason="reviewer-fallback-$selected"
  fi
  PICK_ROUTE_PROVIDER="$assigned"; PICK_HARD=false

  if [[ "$preferred" == claude && "$claude_share" != 0 ]]; then
    if pick_claude_implementer; then PICK_REASON="$reason"; return 0; fi
    if provider_quota_exhausted claude || cooling claude; then reason=quota-fallback-claude-to-codex
    else reason=claude-unavailable-fallback-to-codex; fi
    if implement_route_family_reviewable codex && pick_codex_work_identity "$u"; then PICK_REASON="$reason"; return 0; fi
  elif [[ "$preferred" == claude ]]; then
    # Share 0 is the kill switch: sticky Claude units go to Codex, or ZCode over its stop (a fresh session; repair never resumes across providers).
    reason=claude-share-off-codex
    implement_route_family_reviewable codex && pick_codex_work_identity "$u" && { PICK_REASON="$reason"; return 0; }
    implement_route_family_reviewable glm && pick_zcode_implementer "$u" && { PICK_REASON=claude-share-off-zcode; return 0; }
  elif [[ "$preferred" == zcode ]]; then
    status="$(zcode_quota_status)"
    if pick_zcode_implementer "$u"; then PICK_REASON="$reason"; return 0; fi
    if [[ "$status" == exhausted ]]; then reason=quota-fallback-zcode-to-codex
    elif [[ "$status" == unknown ]]; then reason=quota-unknown-zcode-to-codex
    else reason=zcode-unavailable-fallback-to-codex; fi
    if implement_route_family_reviewable codex && pick_codex_work_identity "$u"; then PICK_REASON="$reason"; return 0; fi
  else
    if pick_codex_work_identity "$u"; then PICK_REASON="$reason"; return 0; fi
    status="$(zcode_quota_status)"
    if implement_route_family_reviewable glm && pick_zcode_implementer "$u"; then
      if codex_quota_held; then reason=quota-fallback-codex-to-zcode
      else reason=codex-unavailable-fallback-to-zcode; fi
      PICK_REASON="$reason"; return 0
    fi
    [[ "$status" == exhausted ]] || say "zcode implement route unavailable status=$status"
  fi
  if [[ "$claude_share" != 0 ]] && implement_route_family_reviewable claude && pick_claude_implementer; then PICK_REASON=quota-fallback-to-claude; return 0; fi
  say "no implementation provider available (quota, snapshot freshness, or runtime/config unavailable)"
  return 1
}

pick() { # role [unit-json] -> implementation role, otherwise preserve configured model selection
  if [[ "$1" == implement ]]; then
    local unit_json="${2:-}"
    [[ -n "$unit_json" ]] || unit_json='{}'
    pick_implementer "$unit_json"
    return $?
  fi
  # Keep the configured hotfix model path while normal implementation follows the work policy role.
  if [[ "$1" == implement_hotfix ]]; then
    pick_configured_model "$@"
    return $?
  fi
  pick_configured_model "$@"
}

review_identity_for_model() { # model effort → backend:model:effort, or empty for an unclassified model
  local model="$1" effort="$2" family provider
  family="$(review_identity_family "$model" 2>/dev/null || true)"
  case "$family" in
    codex) provider=codex ;;
    glm) provider=zcode ;;
    claude) provider=claude ;;
    *) return 1 ;;
  esac
  [[ -n "$model" && -n "$effort" ]] || return 1
  printf '%s:%s:%s\n' "$provider" "$model" "$effort"
}

unit_review_author_identity() { # unit JSON → the model/backend that last wrote its current head
  local unit_json="$1" identity backend model effort unit_id worker trailer name provider
  identity="$(jqf -r '.implement_identity // empty' <<<"$unit_json")"
  [[ -n "$identity" ]] && { review_identity_family "$identity" >/dev/null 2>&1 && { printf '%s\n' "$identity"; return 0; }; }
  backend="$(jqf -r '.implement_backend // empty' <<<"$unit_json")"
  model="$(jqf -r '.implement_model // empty' <<<"$unit_json")"
  effort="$(jqf -r '.implement_effort // empty' <<<"$unit_json")"
  if [[ -n "$model" && -n "$effort" ]]; then
    if [[ "$backend" == codex || "$backend" == zcode || "$backend" == claude ]]; then
      printf '%s:%s:%s\n' "$backend" "$model" "$effort"
      return 0
    fi
    review_identity_for_model "$model" "$effort" && return 0
  fi
  unit_id="$(jqf -r '.id // empty' <<<"$unit_json")"
  [[ -n "$unit_id" && -r "${WORKERS:-}" ]] || return 1
  worker="$(jqf -c --arg id "$unit_id" '[.workers[]? | select(.unit==$id and (.type=="implement" or .type=="repair"))] | sort_by(.started // .finished_at // "") | last // {}' "$WORKERS")"
  model="$(jqf -r '.model // empty' <<<"$worker")"
  effort="$(jqf -r '.effort // empty' <<<"$worker")"
  backend="$(jqf -r '.provider // empty' <<<"$worker")"
  [[ -n "$effort" ]] || effort="$(jqf -r '.implement_effort // "max"' <<<"$unit_json")"
  if [[ -n "$backend" && -n "$model" ]]; then
    printf '%s:%s:%s\n' "$backend" "$model" "$effort"
  elif [[ -z "$model" && "$unit_id" == pr-* ]]; then
    # No worker wrote this PR: its commits name the author when all carry Claude's email; else the head's Co-Authored-By names it (a hand-made hotfix PR).
    if [[ "$(gh pr view "${unit_id#pr-}" --json commits -q '[.commits[] | any(.authors[]; .email=="noreply@anthropic.com")] | all' 2>/dev/null)" == true ]]; then
      printf 'claude:unknown:max\n'
      return 0
    fi
    while IFS= read -r trailer; do
      name="$(sed -E 's/^[Cc]o-[Aa]uthored-[Bb]y: *//; s/ *<.*$//' <<<"$trailer" | tr '[:upper:] ' '[:lower:]-')"
      case "$(review_identity_family "$name" 2>/dev/null || true)" in
        codex) provider=codex ;; glm) provider=zcode ;; claude) provider=claude ;; *) continue ;;
      esac
      printf '%s:%s:max\n' "$provider" "$name"
      return 0
    done < <(gh pr view "${unit_id#pr-}" --json commits -q '.commits[-1].messageBody // ""' 2>/dev/null | grep -i '^co-authored-by:')
    return 1
  else
    review_identity_for_model "$model" "$effort"
  fi
}

review_wait_reason() { # author codex-identity glm-identity fallback-identity -> why all cross-family reviewers are unavailable
  local cross cross_reason fallback_reason author_family fallback_family wait_reason=no-cross-reviewer
  cross="$(review_cross_identity_for "$1" "$2" "$3" 2>/dev/null || true)"
  if [[ -n "$cross" ]]; then
    cross_reason="$(zcode_paced review_identity_unavailable_reason "$cross" review)"
    [[ "$cross_reason" != 'glm hold' ]] || cross_reason+=":$(zcode_paced zcode_quota_status)"
    wait_reason+=":${cross_reason// /-}"
  fi
  author_family="$(review_identity_family "$1" 2>/dev/null || true)"
  fallback_family="$(review_identity_family "${4:-}" 2>/dev/null || true)"
  if [[ "$author_family" != claude && "$fallback_family" == claude ]]; then
    fallback_reason="$(zcode_paced review_identity_unavailable_reason "$4" review_fallback)"
    if [[ "$wait_reason" == no-cross-reviewer ]]; then wait_reason+=":"; else wait_reason+=","; fi
    wait_reason+="${fallback_reason// /-}"
  fi
  echo "$wait_reason"
}

# The scheduler keeps issue-state lazy; fallback selection still needs #116's atomic record.
scheduler_record_review_provider_fallback() (
  STATE_DIR="${STATE_DIR:-${ZF_STATE_DIR:-$AGENT_HOME/state}}"
  DRY_RUN="${DRY_RUN:-0}"
  source "${SCHEDULER_AGENT_LIB%/lib.sh}/lib.d/issue-state.sh" || return 1
  record_review_provider_fallback "$@"
)

review_wait_summary() { # the waits of this pass, by reason
  local reasons
  reasons="$(tr ' ' '\n' <<<"${TICK_REVIEW_WAITS:-}" | grep . | sort | uniq -c | awk '{printf "%s%s=%s", sep, $2, $1; sep=","}')"
  printf 'review_waits=%s review_wait_reasons=%s' "$(wc -w <<<"${TICK_REVIEW_WAITS:-}")" "${reasons:-none}"
}

pick_review_for_unit() { # unit JSON → sets PICK_MODEL/PICK_EFFORT, or leaves the review pending and alerts once
  local unit_json="$1" id issue author author_family codex_identity glm_identity fallback_identity fallback_model selected status allow_same_family=false wait_reason=author-unknown
  id="$(jqf -r '.id // "unknown"' <<<"$unit_json")"
  issue="$(jqf -r '.issue // empty' <<<"$unit_json")"
  if ! author="$(unit_review_author_identity "$unit_json")"; then
    author_family=unknown
    status=75
    # An unknown author cannot be proven other-family, but a review that never runs costs more: take the fallback reviewer.
    fallback_identity="$(review_identity_for_model "$(model_tuple_field review_fallback 0)" "$(model_tuple_field review_fallback 1)" 2>/dev/null || true)"
    if [[ -n "$fallback_identity" ]] && zcode_paced review_identity_available "$fallback_identity" review_fallback unknown; then
      fallback_model="${fallback_identity#*:}"; fallback_model="${fallback_model%:*}"
      review_family_candidate_selected review_fallback "$issue" "$id" unknown "$fallback_model" author-unknown "$fallback_identity"
      selected="$fallback_identity"; status=0
    fi
  else
    author_family="$(review_identity_family "$author" 2>/dev/null || echo unknown)"
    codex_identity="$(review_identity_for_model "$(model_tuple_field review 0)" "$(model_tuple_field review 1)" 2>/dev/null || true)"
    glm_identity="$(review_identity_for_model "$(model_tuple_field review_cross 0)" "$(model_tuple_field review_cross 1)" 2>/dev/null || true)"
    fallback_identity="$(review_identity_for_model "$(model_tuple_field review_fallback 0)" "$(model_tuple_field review_fallback 1)" 2>/dev/null || true)"
    status=0
    unit_same_family_review_enabled && allow_same_family=true
    selected="$(zcode_paced review_model_for_implementer "$issue" "$author" "$codex_identity" "$glm_identity" "$fallback_identity" "$id" "$allow_same_family")" || status=$?
  fi
  if (( status == 0 )) && [[ -n "$selected" ]]; then
    PICK_MODEL="${selected#*:}"; PICK_EFFORT="${PICK_MODEL##*:}"; PICK_MODEL="${PICK_MODEL%:*}"
    PICK_PROVIDER="${selected%%:*}"
    [[ "$PICK_PROVIDER" != codex ]] || codex_credits_log review "$id"
    PICK_SERVICE_TIER="$(jqf -r --arg m "$PICK_MODEL" '[.models[] | select(type=="array") | select(.[0]==$m) | .[2] // empty][0] // empty' <<<"$CFG")"
    if [[ "$(jqf -r '.review_family_wait_alerted // false' <<<"$unit_json")" == true ]]; then
      set_unit "$id" 'del(.review_family_wait_alerted)'
    fi
    return 0
  fi
  if (( status != 75 )); then
    say "review-family refused unit=$id author=$author_family reviewer=unknown reason=identity-resolution-failed"
    return 1
  fi
  [[ "$author_family" == unknown ]] || wait_reason="$(review_wait_reason "$author" "$codex_identity" "$glm_identity" "$fallback_identity")"
  TICK_REVIEW_WAITS+=" $wait_reason" # the alert below fires once per wait; this counts every pass
  if [[ "$(jqf -r '.review_family_wait_alerted // false' <<<"$unit_json")" != true ]]; then
    say "review-family wait unit=$id author=$author_family reason=no available different-family reviewer detail=$wait_reason"
    set_unit "$id" '.review_family_wait_alerted=true'
  fi
  return 1
}
worker_docs_text() { # 清单项（用途|路径）… → 用途（路径）、用途（路径）
  local entry out="" sep=""
  for entry in "$@"; do out+="${sep}${entry%%|*}（${entry#*|}）"; sep="、"; done
  printf '%s' "$out"
}
