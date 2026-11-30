merge_live_luna_worker_for_clone() {
  local clone="$1" scratch="${WORKER_SCRATCH_ROOT:-${HOME:-/tmp}/.zenoforge/scratch}/luna" dir cwd pid
  [[ -d "$clone" && -d "$scratch" ]] || return 1
  for dir in "$scratch"/*; do
    [[ -d "$dir" && ! -e "$dir/rc" ]] || continue
    IFS= read -r cwd < "$dir/cwd" || continue
    [[ "$cwd" == "$clone" ]] || continue
    IFS= read -r pid < "$dir/wrapper.pid" || continue
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null || continue
    printf '%s' "${dir##*/}"
    return 0
  done
  return 1
}
