roadmap_snapshot_atomic_write() {
  local file="$1" value="$2" tmp
  mkdir -p -- "$(dirname -- "$file")" || return 1
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  if ! printf '%s\n' "$value" > "$tmp" || ! mv -f -- "$tmp" "$file"; then
    rm -f -- "$tmp"
    return 1
  fi
}

roadmap_snapshot_cache_write() {
  roadmap_snapshot_atomic_write "$1" "$2"
}

roadmap_snapshot_load() {
  local snapshot_file="$1" repo="$2" now="$3" ttl="$4" snapshot fetched_at tree
  [[ -r "$snapshot_file" ]] || return 1
  [[ "$ttl" =~ ^[1-9][0-9]{0,8}$ ]] || return 1
  snapshot="$(cat -- "$snapshot_file" 2>/dev/null)" || return 1
  fetched_at="$(jq -er --arg repo "$repo" --argjson now "$now" '
    select(type == "object" and .repo == $repo)
    | .fetched_at | select(type == "number" and . > 0 and . <= $now and . == floor)
  ' <<< "$snapshot" 2>/dev/null)" || return 1
  (( now >= fetched_at && now - fetched_at <= ttl )) || return 1
  tree="$(jq -ce --arg repo "$repo" 'select(type == "object" and .repo == $repo) | .tree' <<< "$snapshot" 2>/dev/null)" || return 1
  roadmap_tree_is_valid "$tree" || return 1
  ROADMAP_SNAPSHOT_FETCHED_AT="$fetched_at"
  ROADMAP_SNAPSHOT_AGE_SECONDS=$((now - fetched_at))
  ROADMAP_SNAPSHOT_TREE="$tree"
}

roadmap_snapshot_load_for_repo() {
  local repo="$1" now="$2" ttl="$3" snapshot legacy
  snapshot="$(roadmap_snapshot_path "$repo")" || return 1
  if [[ -n "${ZF_ROADMAP_SNAPSHOT_FILE:-}" || -e "$snapshot" || -L "$snapshot" ]]; then
    roadmap_snapshot_load "$snapshot" "$repo" "$now" "$ttl"
    return $?
  fi
  legacy="$(roadmap_snapshot_legacy_path)" || return 1
  roadmap_snapshot_load "$legacy" "$repo" "$now" "$ttl"
}

roadmap_snapshot_write() {
  local snapshot_file="$1" repo="$2" tree_file="$3" snapshot
  snapshot="$(jq -cn --arg repo "$repo" --slurpfile tree "$tree_file" \
    '{repo:$repo,fetched_at:(now | floor),tree:$tree[0]}')" || return 1
  roadmap_snapshot_atomic_write "$snapshot_file" "$snapshot"
}

roadmap_snapshot_probe() {
  local repo="$1" probe_since="$2" response total
  response="$(gh api search/issues -X GET -f q="repo:$repo is:issue updated:>=$probe_since" -F per_page=1 2>/dev/null)" || return 1
  total="$(jq -er '
    select(type == "object" and .incomplete_results == false and (.items | type == "array"))
    | .total_count as $total
    | select(($total | type) == "number" and $total >= 0 and $total == ($total | floor))
    | select($total != 0 or (.items | length == 0))
    | $total
  ' <<< "$response" 2>/dev/null)" || return 1
  [[ "$total" == 0 ]]
}

roadmap_snapshot_probe_since() {
  local fetched_at="$1" overlap="${ZF_ROADMAP_SNAPSHOT_PROBE_OVERLAP_SECONDS:-120}" probe_epoch
  [[ "$overlap" =~ ^[0-9]{1,9}$ ]] || overlap=120
  probe_epoch=$((fetched_at - overlap))
  (( probe_epoch >= 0 )) || probe_epoch=0
  date -u -d "@$probe_epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null
}

roadmap_fetch_for_admission() {
  local cache_file="$1" repo="$2" tree fetched_at now ttl probe_since
  ttl="${ZF_ROADMAP_SNAPSHOT_TTL_SECONDS:-7200}"
  ROADMAP_TREE_STALE=0
  ROADMAP_SNAPSHOT_AGE_SECONDS=0
  ROADMAP_SNAPSHOT_REUSED=0
  now="$(date +%s)" || return 1
  if roadmap_snapshot_load_for_repo "$repo" "$now" "$ttl"; then
    fetched_at="$ROADMAP_SNAPSHOT_FETCHED_AT"
    tree="$ROADMAP_SNAPSHOT_TREE"
    if probe_since="$(roadmap_snapshot_probe_since "$fetched_at")" \
      && roadmap_snapshot_probe "$repo" "$probe_since" \
      && roadmap_snapshot_cache_write "$cache_file" "$tree"; then
      ROADMAP_SNAPSHOT_REUSED=1
      echo "roadmap: snapshot=reused age_seconds=$ROADMAP_SNAPSHOT_AGE_SECONDS ttl_seconds=$ttl" >&2
      return 0
    fi
  fi
  ROADMAP_SNAPSHOT_AGE_SECONDS=0
  if roadmap_fetch_tree "$cache_file" "$repo"; then return 0; fi
  now="$(date +%s)" || return 1
  fetched_at=0
  if roadmap_snapshot_load_for_repo "$repo" "$now" "$ttl"; then
    fetched_at="$ROADMAP_SNAPSHOT_FETCHED_AT"
    tree="$ROADMAP_SNAPSHOT_TREE"
    roadmap_snapshot_cache_write "$cache_file" "$tree" || return 1
    ROADMAP_TREE_STALE=1
    supervisor_inbox_append_once "roadmap-stale:$repo:$fetched_at" \
      "roadmap-stale node=roadmap status=stale-$fetched_at snapshot=stale age_seconds=$ROADMAP_SNAPSHOT_AGE_SECONDS ttl_seconds=$ttl repo=$repo; fresh tree read failed; admission uses last good tree, holds and blockers still enforced" || true
    echo "roadmap: snapshot=stale age_seconds=$ROADMAP_SNAPSHOT_AGE_SECONDS ttl_seconds=$ttl" >&2
    return 0
  fi
  rm -f -- "$cache_file" "$cache_file.placed" "$cache_file.linked"
  supervisor_inbox_append_once "roadmap-unavailable:$repo:$fetched_at" \
    "roadmap-unavailable node=roadmap status=closed-$fetched_at age_seconds=$((now - fetched_at)) ttl_seconds=$ttl repo=$repo; fresh read failed and snapshot missing, invalid or expired; admission closed" || true
  return 1
}
