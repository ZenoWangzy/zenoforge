land_direct_main_sync_script_paths() {
  local stem="$1" landed_tree="$2" source_tree="$3" path name candidate
  shift 3
  local -a paths=() candidates=()
  local -A selected=()
  mapfile -t candidates < <(git ls-tree -r --name-only "$source_tree" -- ":(glob)**/sync-$stem-*.sh")
  for path in "$@"; do
    name="${path##*/}"
    if [[ "$name" == sync-"$stem"-*.sh && "$name" != *.test.sh ]]; then
      git cat-file -e "$landed_tree:$path" 2>/dev/null || continue
      git cat-file -e "$source_tree:$path" 2>/dev/null || continue
      [[ -z "${selected[$path]+x}" ]] || continue
      selected[$path]=1
      paths+=("$path")
      continue
    fi
    for candidate in "${candidates[@]}"; do
      name="${candidate##*/}"
      [[ "$name" == sync-"$stem"-*.sh && "$name" != *.test.sh ]] || continue
      git cat-file -e "$landed_tree:$candidate" 2>/dev/null || continue
      git grep -F -q -- "${path##*/}" "$source_tree" -- "$candidate" || continue
      [[ -z "${selected[$candidate]+x}" ]] || continue
      selected[$candidate]=1
      paths+=("$candidate")
    done
  done
  if ((${#paths[@]} == 0)); then
    printf 'land-direct-main: no %s sync scripts selected from changed sources\n' "$stem" >&2
    return 0
  fi
  printf '%s\n' "${paths[@]}" | LC_ALL=C sort -u
}

LAND_COORD_LANE_OWNER=""
LAND_COORD_LANE_OWNED=0

land_coord_lane_begin() {
  local wait="${1:-0}" status
  LAND_COORD_LANE_OWNER="${ZF_COORD_LANE_OWNER:-}"
  if [[ "${ZF_COORD_LANE:-}" == land && -n "$LAND_COORD_LANE_OWNER" ]]; then
    if coord_assert_owned lane-land "$LAND_COORD_LANE_OWNER"; then return 0; else status=$?; fi
    echo 'land-direct-main: inherited land lane ownership is no longer current' >&2
    return "$status"
  fi
  LAND_COORD_LANE_OWNER="$(coord_new_owner)" || return $?
  if coord_lane_acquire land "$LAND_COORD_LANE_OWNER" "$wait"; then
    LAND_COORD_LANE_OWNED=1
    return 0
  else
    status=$?
  fi
  echo "land-direct-main: could not acquire land lane status=$status" >&2
  return "$status"
}

land_coord_lane_assert() {
  local status
  if coord_assert_owned lane-land "$LAND_COORD_LANE_OWNER"; then return 0; else status=$?; fi
  echo 'land-direct-main: land lane ownership expired before push' >&2
  return "$status"
}

land_coord_lane_release() {
  [[ "$LAND_COORD_LANE_OWNED" == 1 && -n "$LAND_COORD_LANE_OWNER" ]] || return 0
  if coord_lane_release land "$LAND_COORD_LANE_OWNER"; then :; else
    local status=$?
    echo 'land-direct-main: could not release land lane' >&2
    return "$status"
  fi
  LAND_COORD_LANE_OWNED=0
}

land_coord_lane_cleanup() {
  land_coord_lane_release || :
}
