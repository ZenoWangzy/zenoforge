source "$(dirname -- "${BASH_SOURCE[0]}")/gh-graphql-fallback.sh"

gh_tick_cache_get() {
  local key="$1" fetch="$2" cache lock_fd="" output="" tmp="" rc=0 cache_rc=0
  shift 2
  [[ -n "${GH_TICK_CACHE_DIR:-}" ]] || { "$fetch" "$@" || { rc=$?; printf 'gh_tick_cache_get: fetch failed without tick cache rc=%s fetch=%s key=%s\n' "$rc" "$fetch" "$key" >&2; return "$rc"; }; return 0; }
  cache="$GH_TICK_CACHE_DIR/$key"
  mkdir -p -- "$GH_TICK_CACHE_DIR" 2>/dev/null || {
    cache_rc=$?
    "$fetch" "$@" || { rc=$?; printf 'gh_tick_cache_get: cache directory creation failed rc=%s and fetch failed rc=%s key=%s\n' "$cache_rc" "$rc" "$key" >&2; return "$rc"; }
    return 0
  }
  exec {lock_fd}>>"$cache.lock" || { rc=$?; printf 'gh_tick_cache_get: open lock failed rc=%s key=%s\n' "$rc" "$key" >&2; return 1; }
  flock -x "$lock_fd" || { rc=$?; exec {lock_fd}>&-; printf 'gh_tick_cache_get: acquire lock failed rc=%s key=%s\n' "$rc" "$key" >&2; return 1; }
  if [[ -f "$cache" ]]; then
    cat "$cache" || { rc=$?; printf 'gh_tick_cache_get: read cached response failed rc=%s key=%s\n' "$rc" "$key" >&2; }
  else
    output="$("$fetch" "$@")" || { rc=$?; printf 'gh_tick_cache_get: fetch failed rc=%s fetch=%s key=%s\n' "$rc" "$fetch" "$key" >&2; }
    if (( rc == 0 )); then
      tmp="$(mktemp "$cache.XXXXXX")" || tmp=""
      if [[ -n "$tmp" ]]; then
        if printf '%s' "$output" >"$tmp" && mv -f -- "$tmp" "$cache"; then :; else rm -f -- "$tmp"; fi
      fi
      printf '%s' "$output"
    fi
  fi
  flock -u "$lock_fd" || :
  exec {lock_fd}>&-
  return "$rc"
}

gh_tick_cache_begin() {
  [[ -n "${GH_TICK_CACHE_DIR:-}" ]] && return 0
  mkdir -p -- "$AGENT_HOME/state" || return 1
  GH_TICK_CACHE_DIR="$(mktemp -d "$AGENT_HOME/state/gh-tick.XXXXXX")" || return 1
  GH_TICK_CACHE_OWNED=true
  export GH_TICK_CACHE_DIR
}

gh_tick_cache_end() {
  [[ "${GH_TICK_CACHE_OWNED:-}" == true ]] || return 0
  rm -rf -- "$GH_TICK_CACHE_DIR"
  unset GH_TICK_CACHE_DIR GH_TICK_CACHE_OWNED
}

gh_graphql_cached_with() {
  local fetch="$1" key
  shift
  key="$(printf '%s\0' "$@" | sha256sum)" || return 1
  key="${key%% *}"
  [[ "$key" =~ ^[[:xdigit:]]{64}$ ]] || return 1
  if gh_fallback_graphql_read "$@"; then
    ZF_GH_RETRY_MAX_ATTEMPTS=1 gh_tick_cache_get "graphql-$key.json" gh_fallback_run gh_fallback_graphql_attempt gh_fallback_graphql_rest "$fetch" "$@"
  else
    gh_tick_cache_get "graphql-$key.json" "$fetch" "$@"
  fi
}

gh_graphql_cached() {
  gh_graphql_cached_with gh "$@"
}
