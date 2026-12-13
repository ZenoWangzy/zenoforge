scheduler_full_tick_entry() {
  [[ "${AUTOPI_TEST_LIBRARY_ONLY:-false}" != true ]] || return 0
  if [[ "${AUTOPI_FULL_TICK_GUARDED:-false}" == true ]]; then unset AUTOPI_FULL_TICK_GUARDED; return 0; fi
  case "${1:-}" in
    --views|--refill|--ci-admission|--merge|--harvest-station|--existing-walk|--intake-judge|--release-deps|--dispatch-station|--tick-step|--unretire|--size-waiver-check|--rule|--rule-check|--update-budget-only|--tick-guard-skipped) return 0 ;;
  esac
  exec python3 "${BASH_SOURCE[0]%/*}/tick-guard.py" "$HERE" "$@"
}
