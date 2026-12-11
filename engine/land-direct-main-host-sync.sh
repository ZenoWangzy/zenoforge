cihost_sync_archive() {
  (
    set -euo pipefail
    local tree="$1" sync_script="${2:-}" root path relative candidate archive_root script_dir verify_script destination
    shift || true
    [[ -z "$sync_script" ]] || shift
    local -a roots=() sync_roots=() source_refs=() changed_paths=("$@") vendor_paths=()
    local -A seen_roots=()
    read -ra sync_roots <<< "$ZF_CIHOST_SYNC_ROOTS"
    for root in ${sync_roots[@]+"${sync_roots[@]}"}; do
      if git cat-file -e "$tree:$root" 2>/dev/null && [[ -z "${seen_roots[$root]+x}" ]]; then
        roots+=("$root")
        seen_roots[$root]=1
      fi
      if git cat-file -e "$tree:.zenoforge/build/pack/$root" 2>/dev/null; then
        root=".zenoforge/build/pack/$root"
        if [[ -z "${seen_roots[$root]+x}" ]]; then
          roots+=("$root")
          seen_roots[$root]=1
        fi
      fi
    done
    if [[ -n "$sync_script" ]]; then
      root="${sync_script%/*}"
      local covered=0 configured_root
      for configured_root in "${roots[@]}"; do
        case "$sync_script" in "$configured_root"|"$configured_root"/*) covered=1; break ;; esac
      done
      if (( ! covered )) && git cat-file -e "$tree:$root" 2>/dev/null \
        && [[ -z "${seen_roots[$root]+x}" ]]; then
        roots+=("$root")
        seen_roots[$root]=1
      fi
    fi
    ((${#roots[@]})) || { echo 'land-direct-main: no host sync archive roots exist in the selected tree' >&2; exit 1; }

    archive_root="$(mktemp -d)"
    trap 'rm -rf -- "$archive_root"' EXIT
    git archive "$tree" "${roots[@]}" | tar -x -C "$archive_root"

    if [[ -n "$sync_script" && -d "$archive_root/.zenoforge/build/pack/scripts/agent/systemd" ]]; then
      script_dir="${sync_script%/*}"
      [[ -f "$archive_root/$sync_script" ]] || { echo "land-direct-main: sync script is absent from archive: $sync_script" >&2; exit 1; }
      mapfile -t vendor_paths < <(git ls-tree -r --name-only "$tree" -- .zenoforge/build/pack/scripts/agent/systemd)
      for path in ${vendor_paths[@]+"${vendor_paths[@]}"}; do
        [[ -f "$archive_root/$path" ]] || continue
        relative="${path#.zenoforge/build/pack/scripts/agent/systemd/}"
        candidate="$archive_root/$script_dir/$relative"
        if [[ -e "$candidate" ]] && ! cmp -s -- "$archive_root/$path" "$candidate"; then
          echo "land-direct-main: pack host artifact conflicts with sync source: $script_dir/$relative" >&2
          exit 1
        fi
        if [[ ! -e "$candidate" ]]; then
          mkdir -p -- "$(dirname -- "$candidate")"
          cp -p -- "$archive_root/$path" "$candidate"
        fi
      done

      mapfile -t source_refs < <(
        grep -oE '\$script_dir/[[:alnum:]_.-]+(/[[:alnum:]_.-]+)*' "$archive_root/$sync_script" \
          | sed 's#^\$script_dir/##' | LC_ALL=C sort -u || true
      )
      for relative in ${source_refs[@]+"${source_refs[@]}"}; do
        [[ -f "$archive_root/$script_dir/$relative" ]] && continue
        candidate=''
        if [[ -n "${ZF_ENGINE_DIR:-}" ]] && declare -F zf_host_ops_file >/dev/null 2>&1; then
          candidate="$(zf_host_ops_file "scripts/agent/systemd/$relative" "$ZF_ENGINE_DIR/systemd/$relative")" || candidate=''
        fi
        if [[ ! -f "$candidate" ]]; then
          candidate="${ZF_HOST_OPS_DIR:-${AGENT_HOME:-${HOME:?HOME is not set}/.zenoforge}/host-ops}/scripts/agent/systemd/$relative"
        fi
        if [[ ! -f "$candidate" && -n "${ZF_ENGINE_DIR:-}" ]]; then
          candidate="$ZF_ENGINE_DIR/systemd/$relative"
        fi
        [[ -f "$candidate" ]] || { echo "land-direct-main: host sync source missing: $relative" >&2; exit 1; }
        mkdir -p -- "$archive_root/$script_dir/$(dirname -- "$relative")"
        cp -p -- "$candidate" "$archive_root/$script_dir/$relative"
      done

      local verify_count=0
      verify_script="$archive_root/$script_dir/.land-direct-main-verify-host-artifacts.sh"
      {
        printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' 'archive_root="${1:?archive root is required}"' \
          'install_root="${CIHOST_VERIFY_ROOT:-}"' \
          'verify_file() {' \
          '  local source="$1" destination="$install_root$2"' \
          '  cmp -s -- "$source" "$destination" || {' \
          '    printf "land-direct-main: installed host artifact drift: %s\\n" "$2" >&2' \
          '    return 1' \
          '  }' \
          '}'
        for path in ${changed_paths[@]+"${changed_paths[@]}"}; do
          case "$path" in
            .zenoforge/build/pack/scripts/agent/systemd/*.sh)
              destination="/usr/local/libexec/vecta/${path##*/}"
              ;;
            .zenoforge/build/pack/scripts/agent/systemd/*.service|.zenoforge/build/pack/scripts/agent/systemd/*.timer)
              destination="/etc/systemd/system/${path##*/}"
              ;;
            .zenoforge/build/pack/scripts/agent/systemd/*.service.d/*.conf)
              relative="${path#.zenoforge/build/pack/scripts/agent/systemd/}"
              destination="/etc/systemd/system/$relative"
              ;;
            *) continue ;;
          esac
          printf 'verify_file "$archive_root"/%q %q\n' "$path" "$destination"
          verify_count=$((verify_count + 1))
        done
      } > "$verify_script"
      if ((verify_count)); then chmod 0755 "$verify_script"; else rm -f -- "$verify_script"; fi
    fi

    tar -C "$archive_root" -cf - "${roots[@]}"
  )
}
