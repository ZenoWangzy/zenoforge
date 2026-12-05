worker_write_guard_check_redirection() {
  local command="$1" regex='(&>>|&>|>>|>\||<>|>)[[:space:]]*("[^"]*"|'\''[^'\'']*'\''|[^[:space:]]+)' target matched name replacement root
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
    while [[ "$target" =~ \$\{([0-9]+)\} ]]; do
      matched="${BASH_REMATCH[0]}"
      name="${BASH_REMATCH[1]}"
      replacement="${@:name:1}"
      target="${target%%"$matched"*}${replacement}${target#*"$matched"}"
    done
    while [[ "$target" =~ \$\{([A-Za-z_][A-Za-z0-9_]*)\} ]]; do
      matched="${BASH_REMATCH[0]}"
      name="${BASH_REMATCH[1]}"
      replacement="${!name-}"
      target="${target%%"$matched"*}${replacement}${target#*"$matched"}"
    done
    while [[ "$target" =~ \$([0-9]+) ]]; do
      matched="${BASH_REMATCH[0]}"
      name="${BASH_REMATCH[1]}"
      replacement="${@:name:1}"
      target="${target%%"$matched"*}${replacement}${target#*"$matched"}"
    done
    while [[ "$target" =~ \$([A-Za-z_][A-Za-z0-9_]*) ]]; do
      matched="${BASH_REMATCH[0]}"
      name="${BASH_REMATCH[1]}"
      replacement="${!name-}"
      target="${target%%"$matched"*}${replacement}${target#*"$matched"}"
    done
    if [[ "$target" == *'$('* || "$target" == *'`'* ]]; then
      for root in "${ZF_WORKER_WRITE_GUARD_ROOT:-}" "${ZF_WORKER_WRITE_GUARD_ALLOW:-}"; do
        [[ -n "$root" && "$target" == *"$root"* ]] || continue
        replacement="${target#*"$root"}"
        matched="$root"
        while [[ -n "$replacement" ]]; do
          name="${replacement:0:1}"
          case "$name" in '"'|"'"|')'|';'|','|' '|$'\t') break ;; esac
          matched+="$name"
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

worker_write_guard_check_redirection "$BASH_COMMAND"
trap 'worker_write_guard_check_redirection "$BASH_COMMAND"' DEBUG
set -o functrace
if [[ -n "${ZF_WORKER_WRITE_GUARD_PREVIOUS_BASH_ENV:-}" \
  && -r "$ZF_WORKER_WRITE_GUARD_PREVIOUS_BASH_ENV" \
  && "$ZF_WORKER_WRITE_GUARD_PREVIOUS_BASH_ENV" != "${BASH_ENV:-}" ]]; then
  source "$ZF_WORKER_WRITE_GUARD_PREVIOUS_BASH_ENV"
  trap 'worker_write_guard_check_redirection "$BASH_COMMAND"' DEBUG
fi
