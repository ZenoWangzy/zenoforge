worker_write_guard_check_redirection() {
  local command="$1" regex='(&>>|&>|>>|>\||<>|>)[[:space:]]*("[^"]*"|"\$\([^)]*\)"|'\''[^'\'']*'\''|[^[:space:]]+)' parameter_regex='\$\{([A-Za-z_][A-Za-z0-9_]*)(:-|-|%%|%|##|#)([^}]*)\}' target matched name replacement root char operator fallback
  shift
  if [[ "$command" =~ ^[[:space:]]*(if[[:space:]]+)?\[\[ ]]; then command="${command#*]]}"; fi
  while [[ "$command" =~ $regex ]]; do
    target="${BASH_REMATCH[2]}"
    matched="${BASH_REMATCH[0]}"
    command="${command#*"$matched"}"
    if [[ "$target" == '"'*'"' ]]; then
      target="${target#\"}"
      target="${target%\"}"
    elif [[ "$target" == "'"*"'" ]]; then
      target="${target#\'}"
      target="${target%\'}"
    fi
    while [[ "$target" =~ $parameter_regex ]]; do
      matched="${BASH_REMATCH[0]}"
      name="${BASH_REMATCH[1]}"
      operator="${BASH_REMATCH[2]}"
      fallback="${BASH_REMATCH[3]:-}"
      replacement="${!name-}"
      case "$operator" in
        ':-') [[ -n "$replacement" ]] || replacement="$fallback" ;;
        '-') [[ -v "$name" ]] || replacement="$fallback" ;;
        '%') replacement="${replacement%$fallback}" ;;
        '%%') replacement="${replacement%%$fallback}" ;;
        '#') replacement="${replacement#$fallback}" ;;
        '##') replacement="${replacement##$fallback}" ;;
      esac
      target="${target%%"$matched"*}${replacement}${target#*"$matched"}"
    done
    while [[ "$target" =~ (\$\{([0-9]+|[A-Za-z_][A-Za-z0-9_]*)\}|\$([0-9]|[A-Za-z_][A-Za-z0-9_]*)) ]]; do
      matched="${BASH_REMATCH[0]}"
      name="${BASH_REMATCH[2]:-${BASH_REMATCH[3]:-}}"
      if [[ "$name" =~ ^[0-9]+$ ]]; then replacement="${@:name:1}"; else replacement="${!name-}"; fi
      target="${target%%"$matched"*}${replacement}${target#*"$matched"}"
    done
    if [[ "$target" == *'$('* || "$target" == *'`'* ]]; then
      for root in "${ZF_WORKER_WRITE_GUARD_ROOT:-}" "${ZF_WORKER_WRITE_GUARD_ALLOW:-}"; do
        [[ -n "$root" && "$target" == *"$root"* ]] || continue
        replacement="${target#*"$root"}"
        matched="$root"
        while [[ -n "$replacement" ]]; do
          char="${replacement:0:1}"
          case "$char" in '"'|"'"|')'|';'|','|' '|$'\t') break ;; esac
          matched+="$char"
          replacement="${replacement:1}"
        done
        if ! python3 -c 'import sitecustomize,sys; sitecustomize._guard(sys.argv[1])' "$matched" 2>&1; then
          exit 126
        fi
      done
    else
      [[ "$target" == '~/'* ]] && target="$HOME/${target#~/}"
      if ! python3 -c 'import sitecustomize,sys; sitecustomize._guard(sys.argv[1])' "$target" 2>&1; then
        exit 126
      fi
    fi
  done
}

worker_write_guard_check_redirection "$BASH_COMMAND" "$@"
trap '[[ "${FUNCNAME[0]:-}" == worker_write_guard_check_redirection ]] || worker_write_guard_check_redirection "$BASH_COMMAND" "$@"' DEBUG
set -o functrace
if [[ -n "${ZF_WORKER_WRITE_GUARD_PREVIOUS_BASH_ENV:-}" \
  && -r "$ZF_WORKER_WRITE_GUARD_PREVIOUS_BASH_ENV" \
  && "$ZF_WORKER_WRITE_GUARD_PREVIOUS_BASH_ENV" != "${BASH_ENV:-}" ]]; then
  source "$ZF_WORKER_WRITE_GUARD_PREVIOUS_BASH_ENV"
  trap '[[ "${FUNCNAME[0]:-}" == worker_write_guard_check_redirection ]] || worker_write_guard_check_redirection "$BASH_COMMAND" "$@"' DEBUG
fi
[[ "${ZF_WORKER_WRITE_GUARD_POSIX_SH:-0}" != 1 ]] || set -o posix
