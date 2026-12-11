#!/usr/bin/env bash
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR

channel_ref=refs/engine/release-channels
channel_remote=${ZF_ENGINE_CHANNEL_REMOTE:-https://github.com/ZenoWangzy/zenoforge.git}
channel_engine_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$channel_engine_dir/lib.d/transport.sh"

channel_error() {
  printf 'release-channel: %s\n' "$*" >&2
}

channel_name_valid() {
  [[ "$1" == stable || "$1" == candidate ]]
}

channel_sha_valid() {
  [[ "$1" =~ ^[0-9a-f]{40}$ ]]
}

channel_default_sha() {
  local version_info="$channel_engine_dir/../BUILD-INFO" sha=''
  if [[ -r "$version_info" ]]; then
    sha=$(sed -n -E 's/^(zenoforge_sha|engine_sha)=([0-9a-f]{40})$/\2/p' "$version_info" | head -n 1)
  fi
  if ! channel_sha_valid "${sha:-}"; then
    sha=$(git -C "$channel_engine_dir" rev-parse --verify 'HEAD^{commit}' 2>/dev/null) || {
      channel_error 'current engine revision is unavailable for default channel'
      return 3
    }
  fi
  channel_sha_valid "$sha" || {
    channel_error 'current engine revision is malformed'
    return 3
  }
  printf '%s\n' "$sha"
}

channel_reason_valid() {
  [[ -n "$1" && "$1" =~ [^[:space:]] ]]
}

channel_record_valid() {
  jq -e '
    type == "object" and .version == 1
    and (.channels | type == "object" and keys == ["candidate", "stable"]
      and all(.[]; type == "string" and test("^[0-9a-f]{40}$")))
    and (.history | type == "array" and all(.[];
      type == "object"
      and (.id | type == "number" and floor == . and . >= 1)
      and (.operation | IN("initialize", "promote", "rollback"))
      and (.channel | IN("stable", "candidate"))
      and has("from_sha") and (.from_sha == null or (.from_sha | type == "string" and test("^[0-9a-f]{40}$")))
      and (.to_sha | type == "string" and test("^[0-9a-f]{40}$"))
      and (.reason | type == "string" and test("[^[:space:]]"))
      and (.at | type == "string" and length > 0)
      and (if .operation == "rollback" then (.rollback_of | type == "number" and floor == . and . >= 1) and .rollback_of < .id
        else (has("rollback_of") | not) end)
    ))
    and ([.history[].id] == [range(1; (.history | length) + 1)])
  ' <<<"$1" >/dev/null 2>&1
}

channel_timeout_seconds() {
  local timeout_seconds=${ZF_ENGINE_CHANNEL_TIMEOUT_SECONDS:-60}
  [[ "$timeout_seconds" =~ ^[1-9][0-9]*$ ]] || timeout_seconds=60
  printf '%s\n' "$timeout_seconds"
}

channel_lock_acquire() {
  exec {CHANNEL_LOCK_FD}>"$channel_cache_root/repo.lock" || return 3
  flock -x "$CHANNEL_LOCK_FD" || {
    exec {CHANNEL_LOCK_FD}>&-
    CHANNEL_LOCK_FD=''
    return 3
  }
}

channel_lock_release() {
  [[ -n "$CHANNEL_LOCK_FD" ]] || return 0
  flock -u "$CHANNEL_LOCK_FD" || :
  exec {CHANNEL_LOCK_FD}>&-
  CHANNEL_LOCK_FD=''
}

channel_store_open() {
  local timeout_seconds remote_hash remote_key existing
  [[ -n "$channel_remote" ]] || { channel_error 'shared store remote is empty'; return 2; }
  remote_hash=$(printf '%s' "$channel_remote" | cksum) || return 3
  remote_key=${remote_hash%% *}
  channel_state_home=${ZF_STATE_HOME:-${ZF_HOME:-$HOME/.zenoforge}/state}
  channel_cache_root="$channel_state_home/release-channel/$remote_key"
  channel_repo="$channel_cache_root/repo.git"
  (umask 077; mkdir -p -- "$channel_cache_root") || return 3
  chmod 700 -- "$channel_cache_root" || return 3
  channel_lock_acquire || return 3
  if [[ ! -d "$channel_repo" ]]; then
    (umask 077; git init --bare --template= --quiet "$channel_repo") || {
      channel_lock_release
      return 3
    }
  fi
  if [[ "$(git --git-dir="$channel_repo" rev-parse --is-bare-repository 2>/dev/null)" != true ]]; then
    channel_error 'local release-channel cache is not a bare repository'
    channel_lock_release
    return 3
  fi
  git -C "$channel_repo" config user.name zenoforge-release-channel || {
    channel_lock_release
    return 3
  }
  git -C "$channel_repo" config user.email zenoforge-release-channel@users.noreply.github.com || {
    channel_lock_release
    return 3
  }
  if existing=$(git -C "$channel_repo" remote get-url origin 2>/dev/null); then
    [[ "$existing" == "$channel_remote" ]] || {
      channel_error 'local release-channel cache has a different shared store remote'
      channel_lock_release
      return 3
    }
  else
    git -C "$channel_repo" remote add origin "$channel_remote" || {
      channel_lock_release
      return 3
    }
  fi
  chmod 600 -- "$channel_repo/config" || {
    channel_lock_release
    return 3
  }
  channel_lock_release
  timeout_seconds=$(channel_timeout_seconds)
  CHANNEL_TIMEOUT_SECONDS=$timeout_seconds
}

channel_remote_oid() {
  local output oid remote_ref
  output=$(command timeout -k 10 "${CHANNEL_TIMEOUT_SECONDS}s" git -C "$channel_repo" ls-remote --refs origin "$channel_ref" 2>/dev/null) || {
    channel_error 'shared store read failed'
    return 3
  }
  [[ -n "$output" ]] || return 1
  [[ "$output" != *$'\n'* ]] || { channel_error 'shared store ref read was ambiguous'; return 3; }
  IFS=$'\t' read -r oid remote_ref <<<"$output"
  [[ "$remote_ref" == "$channel_ref" && "$oid" =~ ^[0-9a-f]{40,64}$ ]] || {
    channel_error 'shared store ref was malformed'
    return 3
  }
  CHANNEL_REMOTE_OID=$oid
}

channel_fetch_record() {
  local oid=$1 actual record
  actual=$(git -C "$channel_repo" rev-parse refs/engine/release-channels 2>/dev/null) || actual=''
  if [[ "$actual" != "$oid" ]]; then
    channel_lock_acquire || return 3
    actual=$(git -C "$channel_repo" rev-parse refs/engine/release-channels 2>/dev/null) || actual=''
    if [[ "$actual" != "$oid" ]]; then
      if ! git_fetch_bounded "$channel_repo" "+$channel_ref:refs/engine/release-channels" >/dev/null 2>&1; then
        channel_lock_release
        channel_error 'shared store fetch failed'
        return 3
      fi
      actual=$(git -C "$channel_repo" rev-parse refs/engine/release-channels 2>/dev/null) || {
        channel_lock_release
        return 3
      }
    fi
    channel_lock_release
  fi
  [[ "$actual" == "$oid" ]] || { channel_error 'shared store changed during read'; return 3; }
  record=$(git -C "$channel_repo" cat-file blob "$oid:channels.json" 2>/dev/null) || {
    channel_error 'shared channel record was missing'
    return 3
  }
  channel_record_valid "$record" || { channel_error 'shared channel record was malformed'; return 3; }
  CHANNEL_RECORD=$record
  CHANNEL_REMOTE_OID=$oid
}

channel_read() {
  local oid
  if channel_remote_oid; then
    oid=$CHANNEL_REMOTE_OID
    channel_fetch_record "$oid"
  else
    local status=$?
    (( status == 1 )) && channel_error 'shared channel record is not initialized'
    return "$status"
  fi
}

channel_make_commit() {
  local record=$1 expected=$2 message=$3 blob tree commit
  blob=$(printf '%s\n' "$record" | git -C "$channel_repo" hash-object -w --stdin) || return 3
  tree=$(printf '100644 blob %s\tchannels.json\n' "$blob" | git -C "$channel_repo" mktree) || return 3
  if [[ -n "$expected" ]]; then
    commit=$(GIT_AUTHOR_NAME=zenoforge-release-channel GIT_AUTHOR_EMAIL=zenoforge-release-channel@users.noreply.github.com \
      GIT_COMMITTER_NAME=zenoforge-release-channel GIT_COMMITTER_EMAIL=zenoforge-release-channel@users.noreply.github.com \
      git -C "$channel_repo" commit-tree "$tree" -p "$expected" -m "$message") || return 3
  else
    commit=$(GIT_AUTHOR_NAME=zenoforge-release-channel GIT_AUTHOR_EMAIL=zenoforge-release-channel@users.noreply.github.com \
      GIT_COMMITTER_NAME=zenoforge-release-channel GIT_COMMITTER_EMAIL=zenoforge-release-channel@users.noreply.github.com \
      git -C "$channel_repo" commit-tree "$tree" -m "$message") || return 3
  fi
  CHANNEL_NEW_OID=$commit
}

channel_write() {
  local record=$1 expected=$2 message=$3 status
  channel_lock_acquire || return 3
  if channel_make_commit "$record" "$expected" "$message"; then :; else
    status=$?
    channel_lock_release
    return "$status"
  fi
  if command timeout -k 10 "${CHANNEL_TIMEOUT_SECONDS}s" git -C "$channel_repo" push --porcelain \
    --force-with-lease="$channel_ref:$expected" origin "$CHANNEL_NEW_OID:$channel_ref" >/dev/null 2>&1; then
    channel_lock_release
    return 0
  fi
  channel_lock_release
  if channel_remote_oid && channel_fetch_record "$CHANNEL_REMOTE_OID"; then
    if [[ "$CHANNEL_REMOTE_OID" == "$CHANNEL_NEW_OID" ]] || \
      git -C "$channel_repo" merge-base --is-ancestor "$CHANNEL_NEW_OID" "$CHANNEL_REMOTE_OID" 2>/dev/null; then
      return 0
    fi
    channel_error 'shared channel update lost a concurrent write'
    return 1
  fi
  channel_error 'shared channel update outcome is unknown'
  return 3
}

channel_event() {
  local operation=$1 channel=$2 from_sha=$3 to_sha=$4 reason=$5 rollback_of=${6:-} at id
  at=$(date -u +%Y-%m-%dT%H:%M:%SZ) || return 3
  id=$(jq -r '((.history | map(.id) | max) // 0) + 1' <<<"$CHANNEL_RECORD") || return 3
  CHANNEL_RECORD=$(jq -c --arg operation "$operation" --arg channel "$channel" --arg from "$from_sha" --arg to "$to_sha" \
    --rawfile reason <(printf '%s' "$reason") --arg at "$at" --arg rollback_of "$rollback_of" --argjson id "$id" \
    '.channels[$channel] = $to
     | .history += [{id:$id,operation:$operation,channel:$channel,from_sha:$from,to_sha:$to,reason:$reason,at:$at}
       + (if $operation == "rollback" then {rollback_of:($rollback_of | tonumber)} else {} end)]' \
    <<<"$CHANNEL_RECORD") || return 3
  channel_record_valid "$CHANNEL_RECORD"
}

channel_init() {
  local stable_sha=$1 candidate_sha=$2 reason=$3 at record
  channel_sha_valid "$stable_sha" && channel_sha_valid "$candidate_sha" || { channel_error 'initial channels require full engine SHAs'; return 2; }
  channel_reason_valid "$reason" || { channel_error 'an initialization reason is required'; return 2; }
  if channel_remote_oid; then
    channel_error 'shared channel record is already initialized'
    return 1
  else
    local status=$?
    (( status == 1 )) || return "$status"
  fi
  at=$(date -u +%Y-%m-%dT%H:%M:%SZ) || return 3
  record=$(jq -cn --arg stable "$stable_sha" --arg candidate "$candidate_sha" --rawfile reason <(printf '%s' "$reason") --arg at "$at" \
    '{version:1,channels:{stable:$stable,candidate:$candidate},history:[
      {id:1,operation:"initialize",channel:"stable",from_sha:null,to_sha:$stable,reason:$reason,at:$at},
      {id:2,operation:"initialize",channel:"candidate",from_sha:null,to_sha:$candidate,reason:$reason,at:$at}
    ]}') || return 3
  channel_write "$record" '' 'initialize release channels'
}

channel_resolve() {
  local selection=$1 status
  if channel_sha_valid "$selection"; then
    printf '%s\n' "$selection"
    return 0
  fi
  channel_name_valid "$selection" || { channel_error "unknown channel '$selection'"; return 2; }
  if channel_remote_oid; then
    channel_fetch_record "$CHANNEL_REMOTE_OID" || return $?
  else
    status=$?
    (( status == 1 )) || return "$status"
    channel_default_sha
    return $?
  fi
  jq -er --arg channel "$selection" '.channels[$channel]' <<<"$CHANNEL_RECORD"
}

channel_show() {
  channel_read || return $?
  jq . <<<"$CHANNEL_RECORD"
}

channel_promote() {
  local channel=$1 engine_sha=$2 reason=$3 current record
  channel_name_valid "$channel" || { channel_error "unknown channel '$channel'"; return 2; }
  channel_sha_valid "$engine_sha" || { channel_error 'promotion requires a full engine SHA'; return 2; }
  channel_reason_valid "$reason" || { channel_error 'a promotion reason is required'; return 2; }
  channel_read || return $?
  current=$(jq -er --arg channel "$channel" '.channels[$channel]' <<<"$CHANNEL_RECORD") || return 3
  channel_event promote "$channel" "$current" "$engine_sha" "$reason" || return $?
  channel_write "$CHANNEL_RECORD" "$CHANNEL_REMOTE_OID" "promote $channel to $engine_sha"
}

channel_rollback() {
  local channel=$1 promotion_id=$2 reason=$3 target current
  channel_name_valid "$channel" || { channel_error "unknown channel '$channel'"; return 2; }
  [[ "$promotion_id" =~ ^[1-9][0-9]*$ ]] || { channel_error 'rollback requires a promotion history id'; return 2; }
  channel_reason_valid "$reason" || { channel_error 'a rollback reason is required'; return 2; }
  channel_read || return $?
  target=$(jq -er --arg channel "$channel" --argjson id "$promotion_id" \
    '[.history[] | select(.id == $id and .operation == "promote" and .channel == $channel)][-1].from_sha // empty' \
    <<<"$CHANNEL_RECORD") || { channel_error 'rollback promotion has no recorded prior SHA'; return 2; }
  current=$(jq -er --arg channel "$channel" '.channels[$channel]' <<<"$CHANNEL_RECORD") || return 3
  if ! jq -e --arg channel "$channel" --argjson id "$promotion_id" --arg current "$current" \
    'any(.history[]; .id == $id and .operation == "promote" and .channel == $channel and .to_sha == $current)' \
    <<<"$CHANNEL_RECORD" >/dev/null; then
    channel_error "rollback refused: $channel is live on $(jq -r --arg channel "$channel" \
      '[.history[] | select(.channel == $channel)][-1] | "\(.to_sha) (\(.operation) \(.id))"' <<<"$CHANNEL_RECORD"), not on promotion $promotion_id"
    return 1
  fi
  channel_event rollback "$channel" "$current" "$target" "$reason" "$promotion_id" || return $?
  channel_write "$CHANNEL_RECORD" "$CHANNEL_REMOTE_OID" "roll back $channel to $target"
}

channel_state_home=''
channel_cache_root=''
channel_repo=''
CHANNEL_LOCK_FD=''
case "${1:-}" in
  validate)
    (($# == 2)) || exit 2
    channel_name_valid "$2" || { channel_error "unknown channel '$2'"; exit 2; }
    ;;
  show)
    (($# == 1)) || exit 2
    channel_store_open || exit $?
    channel_show
    ;;
  resolve)
    (($# == 2)) || exit 2
    if channel_sha_valid "$2"; then channel_resolve "$2"; exit $?; fi
    channel_name_valid "$2" || { channel_error "unknown channel '$2'"; exit 2; }
    channel_store_open || exit $?
    channel_resolve "$2"
    ;;
  init)
    (($# == 4)) || exit 2
    channel_store_open || exit $?
    channel_init "$2" "$3" "$4"
    ;;
  promote)
    (($# == 4)) || exit 2
    channel_store_open || exit $?
    channel_promote "$2" "$3" "$4"
    ;;
  rollback)
    (($# == 4)) || exit 2
    channel_store_open || exit $?
    channel_rollback "$2" "$3" "$4"
    ;;
  *)
    channel_error 'usage: channel.sh validate <channel> | show | resolve <stable|candidate|full-sha> | init <stable-sha> <candidate-sha> <reason> | promote <channel> <full-sha> <reason> | rollback <channel> <promotion-id> <reason>'
    exit 2
    ;;
esac
