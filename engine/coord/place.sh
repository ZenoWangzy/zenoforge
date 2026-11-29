#!/usr/bin/env bash

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/caps.sh"

coord_place_rank() {
  local result
  result="$(printf '%s%s' "$1" "$2" | cksum)" || return 1
  printf '%s\n' "${result%% *}"
}

coord_place_staggered() {
  [[ "${1:-}" =~ ^[0-9]+$ && "${2:-}" =~ ^[0-9]+$ ]] || return 2
  (( $1 == 0 || $2 >= $1 ))
}

coord_place_provider_cli() {
  case "${1:-}" in
    codex|claude|zcode) printf '%s\n' "$1" ;;
    glm) printf '%s\n' zcode ;;
    *) return 1 ;;
  esac
}

coord_place_value_met() {
  local caps="$1" field="$2" value="$3"
  case "$field" in
    cli) jq -e --arg cli "$value" '.cli[$cli] == "ok"' <<<"$caps" >/dev/null 2>&1 ;;
    wsl) jq -e --argjson value "$value" '.wsl == $value' <<<"$caps" >/dev/null 2>&1 ;;
    os|arch|runner|timers) jq -e --arg field "$field" --arg value "$value" '.[$field] == $value' <<<"$caps" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

coord_place_number_met() {
  local caps="$1" field="$2" minimum="$3"
  jq -e --arg field "$field" --argjson minimum "$minimum" '.[$field] | type == "number" and . >= $minimum' <<<"$caps" >/dev/null 2>&1
}

coord_place_requirements_met() {
  local caps="$1" candidate="$2" provider="${3:-}" field value label minimum unit default_cli
  local -a values=()
  jq -e 'type == "object" and (.requires // {} | type == "object")
    and ((.requires // {} | keys - ["os","arch","runner","timers","cli","mem_mb","cpus","wsl"] | length) == 0)' \
    <<<"$candidate" >/dev/null 2>&1 || return 1
  jq -e 'type == "object" and (.os | type == "string") and (.cli | type == "object")' <<<"$caps" >/dev/null 2>&1 || return 1
  for field in os arch runner timers cli; do
    mapfile -t values < <(jq -r --arg field "$field" '.requires[$field] // empty | if type == "array" then .[] else . end' <<<"$candidate")
    for value in "${values[@]}"; do
      coord_place_value_met "$caps" "$field" "$value" || return 1
    done
  done
  for field in mem_mb cpus; do
    minimum="$(jq -r --arg field "$field" '.requires[$field] // empty' <<<"$candidate")"
    [[ -z "$minimum" ]] || { [[ "$minimum" =~ ^[0-9]+$ ]] && coord_place_number_met "$caps" "$field" "$minimum"; } || return 1
  done
  if jq -e '(.requires // {}) | has("wsl")' <<<"$candidate" >/dev/null 2>&1; then
    jq -e '.requires.wsl | type == "boolean"' <<<"$candidate" >/dev/null 2>&1 || return 1
    value="$(jq -r '.requires.wsl' <<<"$candidate")"
    [[ "$value" == true || "$value" == false ]] || return 1
    coord_place_value_met "$caps" wsl "$value" || return 1
  fi
  default_cli="$(coord_place_provider_cli "$provider" 2>/dev/null || true)"
  if [[ -n "$default_cli" ]]; then coord_place_value_met "$caps" cli "$default_cli" || return 1; fi
  while IFS= read -r label; do
    [[ "$label" == needs:* ]] || continue
    case "$label" in
      needs:os=*) coord_place_value_met "$caps" os "${label#needs:os=}" || return 1 ;;
      needs:arch=*) coord_place_value_met "$caps" arch "${label#needs:arch=}" || return 1 ;;
      needs:runner=*) coord_place_value_met "$caps" runner "${label#needs:runner=}" || return 1 ;;
      needs:timers=*) coord_place_value_met "$caps" timers "${label#needs:timers=}" || return 1 ;;
      needs:cli=*) coord_place_value_met "$caps" cli "${label#needs:cli=}" || return 1 ;;
      needs:wsl=*)
        value="${label#needs:wsl=}"
        [[ "$value" == true || "$value" == false ]] || return 1
        coord_place_value_met "$caps" wsl "$value" || return 1
        ;;
      needs:cpus\>=*)
        minimum="${label#needs:cpus>=}"
        [[ "$minimum" =~ ^[0-9]+$ ]] && coord_place_number_met "$caps" cpus "$minimum" || return 1
        ;;
      needs:mem\>=*)
        value="${label#needs:mem>=}"
        [[ "$value" =~ ^([0-9]+)([mMgG])$ ]] || return 1
        minimum="${BASH_REMATCH[1]}"
        unit="${BASH_REMATCH[2],,}"
        [[ "$unit" != g ]] || minimum=$((minimum * 1024))
        coord_place_number_met "$caps" mem_mb "$minimum" || return 1
        ;;
      *) return 1 ;;
    esac
  done < <(jq -r '.labels[]? | if type == "string" then . elif type == "object" and (.name | type == "string") then .name else empty end' <<<"$candidate")
  return 0
}

coord_place_epoch() {
  local epoch
  epoch="$(jq -nr --arg value "${1:-}" 'if ($value | test("^[0-9]+$")) then ($value | tonumber) else try ($value | fromdateiso8601) catch empty end' 2>/dev/null)" || return 1
  [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$epoch"
}

coord_place_status_valid() {
  jq -e --arg host "$2" '
    type == "object" and .proto == 1 and .host == $host
    and (.instance | type == "string" and length > 0)
    and (.heartbeat_at | (type == "string" or type == "number"))
    and (.draining | type == "boolean")
    and (.caps | type == "object" and (.os | type == "string") and (.cli | type == "object"))
    and ((has("quota") | not) or (.quota | type == "object" and (.providers | type == "object")
      and all(.providers[]?; type == "object"
        and (.state == "ok" or .state == "cooling" or .state == "unknown")
        and ((has("account") | not) or (.account | type == "string"))
        and ((has("until") | not) or ((.until | type) == "string" or (.until | type) == "number")))))
  ' <<<"$1" >/dev/null 2>&1
}

coord_place_apply_control() {
  jq -cn --argjson record "$1" --argjson control "$2" '
    $record as $r
    | $r + {draining:(($r.draining // false)
      or (($control.drain | index($r.host)) != null)
      or ($control.primary != null and $control.primary != $r.host))}
  '
}

coord_place_live_hosts() {
  local now="${1:-}" renew_s ttl caps hosts control refs ref host status heartbeat heartbeat_epoch age record output='[]' rc
  local -a hosts=()
  [[ -n "$now" ]] || now="$(coord_now_s)" || return 3
  renew_s="${ZF_COORD_RENEW_INTERVAL_S:-60}"
  [[ "$renew_s" =~ ^[1-9][0-9]*$ ]] || renew_s=60
  ttl=$((renew_s * 3))
  coord_remote_control_read || return 3
  control="$COORD_CONTROL"
  [[ "${ZF_HOST_ID:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]] || return 3
  caps="$(coord_caps_json)" || return 3
  record="$(jq -cn --arg host "$ZF_HOST_ID" --argjson caps "$caps" '{proto:1,host:$host,draining:false,caps:$caps,quota:{providers:{}}}')" || return 3
  record="$(coord_place_apply_control "$record" "$control")" || return 3
  output="$(jq -cn --slurpfile output <(printf '%s\n' "$output") --slurpfile record <(printf '%s\n' "$record") '$output[0] + [$record[0]]')" || return 3
  refs="$(git -C "$COORD_REMOTE_REPO" for-each-ref --format='%(refname)' refs/seen/status 2>/dev/null)" || return 3
  while IFS= read -r ref; do
    [[ "$ref" == refs/seen/status/* ]] || continue
    host="${ref#refs/seen/status/}"
    [[ "$host" != "$ZF_HOST_ID" ]] || continue
    status="$(git -C "$COORD_REMOTE_REPO" cat-file blob "$ref:worker.json" 2>/dev/null)" || return 3
    coord_place_status_valid "$status" "$host" || return 3
    heartbeat="$(jq -r '.heartbeat_at' <<<"$status")" || return 3
    heartbeat_epoch="$(coord_place_epoch "$heartbeat" 2>/dev/null || true)"
    [[ "$heartbeat_epoch" =~ ^[0-9]+$ ]] || return 3
    age=$((now - heartbeat_epoch))
    (( age <= ttl )) || continue
    record="$(jq -c '{proto,host,instance,heartbeat_at,draining,caps,quota:(.quota // {providers:{}})}' <<<"$status")" || return 3
    record="$(coord_place_apply_control "$record" "$control")" || return 3
    output="$(jq -cn --slurpfile output <(printf '%s\n' "$output") --slurpfile record <(printf '%s\n' "$record") '$output[0] + [$record[0]]')" || return 3
  done <<<"$refs"
  printf '%s\n' "$output"
}

coord_observer_snapshot_json() {
  local now renew_s ttl claim_refs status_refs ref key owner record issue stage owner_kind expires row claims='[]' peers='[]'
  local heartbeat heartbeat_epoch age state status_readable=true claims_readable=true peer_claims draining
  if ! coord_remote_enabled; then
    printf '%s\n' '{"enabled":false,"status_readable":true,"claims_readable":true,"claims":[],"peers":[]}'
    return 0
  fi
  if ! coord_remote_refresh force; then
    printf '%s\n' '{"enabled":true,"status_readable":false,"claims_readable":false,"claims":[],"peers":[{"host":"unknown","state":"unreadable","claims":[]}]}'
    return 0
  fi
  now="$(coord_now_s 2>/dev/null || true)"
  if [[ ! "$now" =~ ^[0-9]+$ ]]; then
    printf '%s\n' '{"enabled":true,"status_readable":false,"claims_readable":false,"claims":[],"peers":[{"host":"unknown","state":"unreadable","claims":[]}]}'
    return 0
  fi
  renew_s="${ZF_COORD_RENEW_INTERVAL_S:-60}"
  [[ "$renew_s" =~ ^[1-9][0-9]*$ ]] || renew_s=60
  ttl=$((renew_s * 3))
  if claim_refs="$(git -C "$COORD_REMOTE_REPO" for-each-ref --format='%(refname)' refs/seen/claims 2>/dev/null)"; then
    while IFS= read -r ref; do
      [[ "$ref" == refs/seen/claims/* ]] || continue
      key="${ref#refs/seen/claims/}"
      record="$(git -C "$COORD_REMOTE_REPO" cat-file blob "$ref:claim.json" 2>/dev/null || true)"
      if [[ -z "$record" ]] || ! _coord_remote_record_valid "$key" "$record"; then
        claims_readable=false
        continue
      fi
      owner="$(jq -r '.owner // empty' <<<"$record")" || { claims_readable=false; continue; }
      [[ "$key" =~ ^issue-([1-9][0-9]*)$ && -n "$owner" ]] || continue
      issue="${BASH_REMATCH[1]}"
      expires="$(jq -r '.expires_at' <<<"$record")" || { claims_readable=false; continue; }
      [[ "$expires" =~ ^[0-9]+$ ]] || { claims_readable=false; continue; }
      (( expires > now )) || continue
      stage="$(jq -r '.stage' <<<"$record")" || { claims_readable=false; continue; }
      owner_kind="$(jq -r '.owner_kind' <<<"$record")" || { claims_readable=false; continue; }
      row="$(jq -cn --arg key "$key" --argjson issue "$issue" --arg stage "$stage" \
        --arg owner_kind "$owner_kind" '{key:$key,issue:$issue,stage:$stage,owner_kind:$owner_kind}')" \
        || { claims_readable=false; continue; }
      claims="$(printf '%s\n%s\n' "$claims" "$row" | jq -cs '.[0] + [.[1]]')" \
        || { claims_readable=false; continue; }
    done <<<"$claim_refs"
  else
    claims_readable=false
  fi
  if status_refs="$(git -C "$COORD_REMOTE_REPO" for-each-ref --format='%(refname)' refs/seen/status 2>/dev/null)"; then
    while IFS= read -r ref; do
      [[ "$ref" == refs/seen/status/* ]] || continue
      key="${ref#refs/seen/status/}"
      [[ "$key" != "${ZF_HOST_ID:-}" ]] || continue
      if [[ ! "$key" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; then
        state=unreadable
        status_readable=false
        row="$(jq -cn --arg host "$key" '{host:$host,state:"unreadable",claims:[]}')" || continue
      else
        record="$(git -C "$COORD_REMOTE_REPO" cat-file blob "$ref:worker.json" 2>/dev/null || true)"
        if [[ -z "$record" ]] || ! coord_place_status_valid "$record" "$key" \
          || ! jq -e '(has("claims")|not) or (.claims|type=="array" and all(.[]; type=="object" and (.key|type=="string")))' \
            <<<"$record" >/dev/null 2>&1; then
          state=unreadable
          status_readable=false
          row="$(jq -cn --arg host "$key" '{host:$host,state:"unreadable",claims:[]}')" || continue
        else
          heartbeat="$(jq -c '.heartbeat_at' <<<"$record")" || { status_readable=false; continue; }
          heartbeat_epoch="$(coord_place_epoch "$(jq -r '.heartbeat_at' <<<"$record")" 2>/dev/null || true)"
          if [[ ! "$heartbeat_epoch" =~ ^[0-9]+$ ]]; then
            state=unreadable
            status_readable=false
            row="$(jq -cn --arg host "$key" '{host:$host,state:"unreadable",claims:[]}')" || continue
          else
            age=$((now - heartbeat_epoch))
            if (( age < 0 )); then
              state=unreadable
              status_readable=false
              row="$(jq -cn --arg host "$key" '{host:$host,state:"unreadable",claims:[]}')" || continue
            else
              state=live
              (( age <= ttl )) || state=stale
              draining="$(jq -r '.draining' <<<"$record")" || { status_readable=false; continue; }
              peer_claims="$(jq -c '[.claims[]? | {key,stage:(.stage // ""),since:(.since // "")}]' <<<"$record")" || {
                status_readable=false
                continue
              }
              row="$(jq -cn --arg host "$key" --arg state "$state" --argjson heartbeat "$heartbeat" \
                --argjson age "$age" --argjson draining "$draining" --argjson claims "$peer_claims" \
                '{host:$host,state:$state,heartbeat_at:$heartbeat,age_s:$age,draining:$draining,claims:$claims}')" \
                || { status_readable=false; continue; }
            fi
          fi
        fi
      fi
      peers="$(printf '%s\n%s\n' "$peers" "$row" | jq -cs '.[0] + [.[1]]')" || {
        status_readable=false
        continue
      }
    done <<<"$status_refs"
  else
    status_readable=false
    peers='[{"host":"unknown","state":"unreadable","claims":[]}]'
  fi
  printf '%s\n%s\n' "$claims" "$peers" | jq -cs \
    --argjson status_readable "$status_readable" --argjson claims_readable "$claims_readable" \
    '{enabled:true,status_readable:$status_readable,claims_readable:$claims_readable,
      claims:(.[0]|sort_by(.issue)),peers:(.[1]|sort_by(.host))}'
}

_coord_event_claim_record_matches() {
  jq -e --arg key "$1" --arg subject "$2" '
    type == "object" and has("owner") and .owner == null
    and .key == $key and .owner_kind == "event" and .subject == $subject
    and .unit == $key and .stage == "alert" and .expires_at == 0
    and .release_reason == "event"
  ' <<<"${COORD_RECORD:-}" >/dev/null 2>&1
}

coord_event_claim() {
  local kind="${1:-}" day="${2:-}" identity="${3:-}" slug digest key now record status
  coord_remote_enabled || return 0
  [[ "$kind" =~ ^[[:alnum:]][[:alnum:]._:-]*$ && "$day" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && -n "$identity" ]] || return 2
  coord_remote_init || return 3
  digest="$(printf '%s\0%s' "$kind" "$identity" | git -C "$COORD_REMOTE_REPO" hash-object --stdin 2>/dev/null)" || return 3
  [[ "$digest" =~ ^[0-9a-f]{40,64}$ ]] || return 3
  slug="$(printf '%s' "$kind" | LC_ALL=C tr -c 'A-Za-z0-9._-' '-')"
  slug="${slug:0:32}"
  key="event-$slug-$day-$digest"
  if _coord_remote_read "$key"; then
    _coord_event_claim_record_matches "$key" "$digest" && return 1
    return 3
  else
    status=$?
  fi
  (( status == 1 )) || return "$status"
  if [[ -n "${COORD_RECORD:-}" ]]; then
    _coord_event_claim_record_matches "$key" "$digest" && return 1
    return 3
  fi
  now="$(coord_now_s)" || return 3
  record="$(jq -cn --arg key "$key" --arg subject "$digest" --argjson now "$now" \
    '{proto:1,version:1,key:$key,owner:null,owner_kind:"event",subject:$subject,unit:$key,stage:"alert",
      generation:1,acquired_at:$now,renewed_at:$now,expires_at:0,released_at:$now,release_reason:"event"}')" || return 3
  if _coord_remote_store "$key" "" "$record"; then
    return 0
  else
    status=$?
  fi
  (( status == 1 )) || return "$status"
  if _coord_remote_read "$key"; then
    _coord_event_claim_record_matches "$key" "$digest" && return 1
    return 3
  else
    status=$?
  fi
  if (( status == 1 )) && _coord_event_claim_record_matches "$key" "$digest"; then
    return 1
  fi
  return 3
}

coord_place_claim_record() {
  local key="$1" ref="refs/seen/claims/$1" record rc
  if git -C "$COORD_REMOTE_REPO" show-ref --verify --quiet "$ref"; then :; else
    rc=$?
    (( rc == 1 )) && return 1
    return 3
  fi
  record="$(git -C "$COORD_REMOTE_REPO" cat-file blob "$ref:claim.json" 2>/dev/null)" || return 3
  if declare -F _coord_remote_record_valid >/dev/null 2>&1; then
    _coord_remote_record_valid "$key" "$record" || return 3
  else
    jq -e --arg key "$key" 'type == "object" and .key == $key and (.checkpoint | type == "object")' <<<"$record" >/dev/null 2>&1 || return 3
  fi
  printf '%s\n' "$record"
}

coord_place_visible_ticks() {
  local candidate="$1" claim="${2:-{}}" now="$3" tick_s="${ZF_COORD_TICK_SECONDS:-300}" visible raw released age
  [[ "$tick_s" =~ ^[1-9][0-9]*$ ]] || tick_s=300
  released="$(jq -r '.released_at // empty' <<<"$claim" 2>/dev/null || true)"
  if [[ "$released" =~ ^[1-9][0-9]*$ ]]; then
    visible="$released"
  else
    raw="$(jq -r '.visible_at // .updatedAt // .updated_at // .history[-1].at // .createdAt // .created_at // empty' <<<"$candidate")" || return 3
    visible="$(coord_place_epoch "$raw" 2>/dev/null || true)"
  fi
  [[ "$visible" =~ ^[0-9]+$ ]] || { printf '999999\n'; return 0; }
  age=$((now - visible))
  (( age >= 0 )) || age=0
  printf '%s\n' "$((age / tick_s))"
}

coord_place_affinity_wait() {
  local claim="$1" stage="$2" eligible_hosts="$3" now="$4" last_host last_at tick_s age
  case "$stage" in repair|repair-pending|rereview|rereview-pending) ;; *) return 1 ;; esac
  last_host="$(jq -r '.checkpoint.last_host // empty' <<<"$claim")" || return 1
  [[ -n "$last_host" && "$last_host" != "${ZF_HOST_ID:-}" ]] || return 1
  jq -e --arg host "$last_host" 'any(.[]; .host == $host and .draining != true)' <<<"$eligible_hosts" >/dev/null 2>&1 || return 1
  last_at="$(jq -r '.released_at // .checkpoint.last_host_at // .renewed_at // empty' <<<"$claim")" || return 1
  [[ "$last_at" =~ ^[0-9]+$ ]] || last_at="$(coord_place_epoch "$last_at" 2>/dev/null || true)"
  [[ "$last_at" =~ ^[0-9]+$ ]] || return 1
  tick_s="${ZF_COORD_TICK_SECONDS:-300}"
  [[ "$tick_s" =~ ^[1-9][0-9]*$ ]] || tick_s=300
  age=$((now - last_at))
  (( age >= 0 && age < tick_s ))
}

coord_place_provider_account() {
  case "${1:-}" in
    codex) printf '%s\n' "${ZF_PROVIDER_ACCOUNT_codex:-}" ;;
    claude) printf '%s\n' "${ZF_PROVIDER_ACCOUNT_claude:-}" ;;
    zcode) printf '%s\n' "${ZF_PROVIDER_ACCOUNT_zcode:-}" ;;
    web-advisor-provider) printf '%s\n' "${ZF_PROVIDER_ACCOUNT_web_advisor_provider:-}" ;;
    *) return 1 ;;
  esac
}

coord_provider_peer_cooling() {
  local provider="$1" account now hosts host state until peer_account
  [[ "${ZF_COORD:-off}" == on ]] || return 1
  account="$(coord_place_provider_account "$provider" 2>/dev/null || true)"
  [[ -n "$account" ]] || return 1
  now="$(coord_now_s)" || return 3
  hosts="$(coord_place_live_hosts "$now")" || return 3
  while IFS= read -r host; do
    [[ -n "$host" && "$host" != "${ZF_HOST_ID:-}" ]] || continue
    peer_account="$(jq -r --arg provider "$provider" '.quota.providers[$provider].account // empty' <<<"$host")" || return 3
    state="$(jq -r --arg provider "$provider" '.quota.providers[$provider].state // "ok"' <<<"$host")" || return 3
    if [[ "$peer_account" != "$account" ]]; then
      [[ -n "$peer_account" || "$state" == ok ]] || return 0
      continue
    fi
    [[ "$state" != unknown ]] || return 0
    [[ "$state" == cooling ]] || continue
    until="$(jq -r --arg provider "$provider" '.quota.providers[$provider].until // 0' <<<"$host")" || return 3
    [[ "$until" =~ ^[0-9]+$ ]] || until="$(coord_place_epoch "$until" 2>/dev/null || true)"
    [[ "$until" =~ ^[0-9]+$ ]] || return 0
    (( until > now )) && return 0
  done < <(jq -c '.[] | select(.draining != true)' <<<"$hosts")
  return 1
}

coord_place_event_claim() {
  local key="$1" event_key owner rc
  event_key="$(coord_unit_key "unplaceable-$key")" || return 3
  owner="$(coord_new_owner)" || return 3
  if coord_acquire "$event_key" "$owner" event "$key" "$event_key" unplaceable; then
    if declare -F supervisor_inbox_append_once >/dev/null 2>&1; then
      supervisor_inbox_append_once "placement-unplaceable:$key" "placement-unplaceable candidate=$key has no live capable host" || true
    else
      printf 'coord placement unplaceable key=%s\n' "$key" >&2
    fi
    return 0
  else
    rc=$?
    (( rc == 1 )) && return 0
    return 3
  fi
}

coord_place_qualified_hosts() {
  local hosts="$1" candidate="$2" provider="${3:-}" host caps qualified='[]'
  while IFS= read -r host; do
    [[ -n "$host" ]] || continue
    caps="$(jq -c '.caps' <<<"$host")" || return 3
    if coord_place_requirements_met "$caps" "$candidate" "$provider"; then
      qualified="$(jq -cn --slurpfile qualified <(printf '%s\n' "$qualified") --slurpfile host <(printf '%s\n' "$host") '$qualified[0] + [$host[0]]')" || return 3
    fi
  done < <(jq -c '.[] | select(.draining != true)' <<<"$hosts")
  printf '%s\n' "$qualified"
}

coord_place_candidate() {
  local candidate="$1" stage="${2:-}" provider="${3:-}" tick_id="${4:-}" number id key claim='{}' status now hosts host qualified count rank ranked visible_ticks
  [[ "${ZF_COORD:-off}" == on ]] || { printf 'eligible\n'; return 0; }
  [[ -n "$stage" ]] || return 2
  jq -e 'type == "object"' <<<"$candidate" >/dev/null 2>&1 || return 2
  number="$(jq -r '.number // .issue // empty' <<<"$candidate")" || return 3
  if [[ "$number" =~ ^[1-9][0-9]*$ ]]; then
    key="$(coord_issue_key "$number")" || return 3
  else
    id="$(jq -r '.id // empty' <<<"$candidate")" || return 3
    key="$(coord_unit_key "$id")" || return 3
  fi
  tick_id="${tick_id:-${BASHPID:-$PPID}:$(coord_now_s)}"
  coord_remote_refresh || return 3
  if coord_read "$key" >/dev/null 2>&1; then
    printf 'claimed\n'
    return 0
  else
    status=$?
    (( status == 1 )) || return 3
  fi
  if claim="$(coord_place_claim_record "$key")"; then :; else
    status=$?
    (( status == 1 )) || return 3
    claim='{}'
  fi
  now="$(coord_now_s)" || return 3
  hosts="$(coord_place_live_hosts "$now")" || return 3
  qualified="$(coord_place_qualified_hosts "$hosts" "$candidate" "$provider")" || return 3
  if [[ "$(jq -r 'length' <<<"$qualified")" == 0 ]]; then
    coord_remote_refresh force || return 3
    hosts="$(coord_place_live_hosts "$now")" || return 3
    qualified="$(coord_place_qualified_hosts "$hosts" "$candidate" "$provider")" || return 3
  fi
  if [[ "$(jq -r 'length' <<<"$qualified")" == 0 ]]; then
    coord_place_event_claim "$key" || return 3
    printf 'unplaceable\n'
    return 0
  fi
  [[ "$(jq -r --arg host "$ZF_HOST_ID" 'any(.[]; .host == $host)' <<<"$qualified")" == true ]] || { printf 'ineligible\n'; return 0; }
  if coord_place_affinity_wait "$claim" "$stage" "$qualified" "$now"; then
    printf 'affinity\n'
    return 0
  fi
  ranked="$(while IFS= read -r host; do
    [[ -n "$host" ]] || continue
    printf '%s\t%s\n' "$(coord_place_rank "$host" "$key")" "$host"
  done < <(jq -r '.[].host' <<<"$qualified") | LC_ALL=C sort -t $'\t' -k1,1n -k2,2)" || return 3
  count=0
  rank=-1
  while IFS=$'\t' read -r _ host; do
    [[ -n "$host" ]] || continue
    if [[ "$host" == "$ZF_HOST_ID" ]]; then rank=$count; break; fi
    count=$((count + 1))
  done <<<"$ranked"
  (( rank >= 0 )) || return 3
  visible_ticks="$(coord_place_visible_ticks "$candidate" "$claim" "$now")" || return 3
  if coord_place_staggered "$rank" "$visible_ticks"; then
    printf 'eligible\n'
  else
    printf 'stagger\n'
  fi
}

coord_place_filter_issues_json() {
  local input="$1" stage="$2" provider="${3:-}" row result output='[]' tick_id="${BASHPID:-$PPID}:$(coord_now_s)"
  jq -e 'type == "array" and all(.[]; type == "object")' <<<"$input" >/dev/null 2>&1 || return 2
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    result="$(coord_place_candidate "$row" "$stage" "$provider" "$tick_id")" || {
      printf 'coord placement unknown stage=%s\n' "$stage" >&2
      return 3
    }
    [[ "$result" != eligible ]] || output="$(jq -cn --slurpfile output <(printf '%s\n' "$output") --slurpfile row <(printf '%s\n' "$row") '$output[0] + [$row[0]]')" || return 3
  done < <(jq -c '.[]' <<<"$input")
  printf '%s\n' "$output"
}
