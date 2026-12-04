#!/usr/bin/env bash
set -euo pipefail
readonly engine_artifact_dir=engine
unset ZF_INTENDED_WARNINGS_SUPPRESSED
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

artifact_sha_hint() {
  local info="$1/BUILD-INFO" sha
  sha=$(sed -n 's/^engine_sha=//p' "$info" 2>/dev/null | head -n 1)
  [[ -n "$sha" ]] || sha=$(sed -n 's/^zenoforge_sha=//p' "$info" 2>/dev/null | head -n 1)
  printf '%s' "${sha:-unknown}"
}

artifact_refuse() {
  printf 'publish-preflight: artifact SHA=%s refused: %s\n' "$1" "$2" >&2
  exit 1
}

artifact_gate_status() {
  case "$1" in
    shell-syntax|node-syntax|python-syntax) return 0 ;;
    unit-paths|resolved-config|suite-set|dropped-file-refs|advisor-runner|prompt-contract) return 1 ;;
    *) return 2 ;;
  esac
}

validate_artifact_policy() {
  local artifact="$1" sha="$2" policy="$1/$engine_artifact_dir/publish-preflight/pin-gates.tsv" gate status
  [[ -f "$policy" && ! -L "$policy" ]] || artifact_refuse "$sha" 'engine-owned pin policy is missing or linked'
  while IFS= read -r gate || [[ -n "$gate" ]]; do
    [[ -n "$gate" && "$gate" != \#* ]] || continue
    [[ "$gate" != *$'\t'* && "$gate" != *' '* && "$gate" != *$'\r'* ]] \
      || artifact_refuse "$sha" "malformed engine-owned pin policy row '$gate'"
    if artifact_gate_status "$gate"; then
      continue
    else
      status=$?
      if [[ "$status" == 1 ]]; then
        artifact_refuse "$sha" "unsupported target-specific gate '$gate'"
      fi
      artifact_refuse "$sha" "unsupported engine pin gate '$gate'"
    fi
  done < "$policy"
  printf 'publish-preflight: policy OK SHA=%s\n' "$sha"
}

run_artifact_gate() {
  local gate="$1" artifact="$2" sha="$3" file relative result
  local gate_status
  if artifact_gate_status "$gate"; then
    gate_status=0
  else
    gate_status=$?
    if [[ "$gate_status" == 1 ]]; then
      artifact_refuse "$sha" "unsupported target-specific gate '$gate'"
    fi
    artifact_refuse "$sha" "unsupported engine pin gate '$gate'"
  fi
  case "$gate" in
    shell-syntax)
      while IFS= read -r -d '' file; do
        if ! result=$(bash -n "$file" 2>&1); then
          relative=${file#"$artifact"/}
          artifact_refuse "$sha" "shell syntax failed for $relative: ${result:-bash -n failed}"
        fi
      done < <(find "$artifact/engine" "$artifact/.agents/skills" -type f -name '*.sh' -print0 | sort -z)
      ;;
    node-syntax)
      command -v node >/dev/null || artifact_refuse "$sha" 'node is required by the node-syntax gate'
      while IFS= read -r -d '' file; do
        if ! result=$(node --check "$file" 2>&1); then
          relative=${file#"$artifact"/}
          artifact_refuse "$sha" "node syntax failed for $relative: ${result:-node --check failed}"
        fi
      done < <(find "$artifact/engine" "$artifact/.agents/skills" -type f \( -name '*.js' -o -name '*.cjs' -o -name '*.mjs' \) -print0 | sort -z)
      ;;
    python-syntax)
      command -v python3 >/dev/null || artifact_refuse "$sha" 'python3 is required by the python-syntax gate'
      while IFS= read -r -d '' file; do
        if ! result=$(python3 -I -c 'import ast,sys; ast.parse(open(sys.argv[1], encoding="utf-8").read(), filename=sys.argv[1])' "$file" 2>&1); then
          relative=${file#"$artifact"/}
          artifact_refuse "$sha" "python syntax failed for $relative: ${result:-python parse failed}"
        fi
      done < <(find "$artifact/engine" "$artifact/.agents/skills" -type f -name '*.py' -print0 | sort -z)
      ;;
  esac
  printf 'publish-preflight: gate=%s OK SHA=%s\n' "$gate" "$sha"
}

preflight_artifact() {
  local artifact="$1" sha check_output gate policy
  sha=$(artifact_sha_hint "$artifact")
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || artifact_refuse "$sha" 'BUILD-INFO does not contain a full engine SHA'
  [[ -d "$artifact" && ! -L "$artifact" ]] || artifact_refuse "$sha" 'artifact directory is missing or linked'
  if ! check_output=$(bash "$here/../pin-build.sh" --artifact-check-internal "$artifact" 2>&1); then
    artifact_refuse "$sha" "artifact check failed: $check_output"
  fi
  artifact=$(cd -- "$artifact" && pwd -P) || artifact_refuse "$sha" 'artifact directory cannot be resolved'
  policy="$here/pin-gates.tsv"
  validate_artifact_policy "$artifact" "$sha"
  while IFS= read -r gate || [[ -n "$gate" ]]; do
    [[ -n "$gate" && "$gate" != \#* ]] || continue
    run_artifact_gate "$gate" "$artifact" "$sha"
  done < "$policy"
  printf 'publish-preflight: OK SHA=%s artifact=%s\n' "$sha" "$artifact"
}

if [[ "${1:-}" == --artifact ]]; then
  [[ $# == 2 ]] || artifact_refuse unknown 'usage: run.sh --artifact <artifact-dir>'
  artifact="$2"
  [[ -f "$artifact/$engine_artifact_dir/publish-preflight/run.sh" && ! -L "$artifact/$engine_artifact_dir/publish-preflight/run.sh" ]] \
    || artifact_refuse "$(artifact_sha_hint "$artifact")" 'artifact preflight command is missing or linked'
  artifact=$(cd -- "$artifact" && pwd -P) || artifact_refuse "$(artifact_sha_hint "$2")" 'artifact directory cannot be resolved'
  if [[ "$here" != "$artifact/$engine_artifact_dir/publish-preflight" ]]; then
    exec bash "$artifact/$engine_artifact_dir/publish-preflight/run.sh" --artifact-internal "$artifact"
  fi
  preflight_artifact "$artifact"
  exit 0
fi

if [[ "${1:-}" == --artifact-internal ]]; then
  [[ $# == 2 ]] || artifact_refuse unknown 'usage: run.sh --artifact-internal <artifact-dir>'
  preflight_artifact "$2"
  exit 0
fi

if [[ "${1:-}" == --validate-policy-internal ]]; then
  [[ $# == 2 ]] || artifact_refuse unknown 'usage: run.sh --validate-policy-internal <artifact-dir>'
  artifact="$2"
  sha=$(artifact_sha_hint "$artifact")
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || artifact_refuse "$sha" 'BUILD-INFO does not contain a full engine SHA'
  validate_artifact_policy "$artifact" "$sha"
  exit 0
fi

if [[ $# -lt 5 || $# -gt 6 || ( $# -eq 6 && -z "$6" ) ]]; then
  echo "usage: run.sh <live version dir> <new version dir> <target repo> <live ref> <new ref> [intended-change list]" >&2
  exit 2
fi
live_version=$1
new_version=$2
target_repo=$3
live_ref=$4
new_ref=$5
intended=()
[[ $# -eq 5 ]] || intended=("$6")

run_gate() {
  local gate="$1"
  case "$gate" in
    unit-paths)
      echo "publish-preflight: checking unit paths"
      if ! bash "$here/unit-paths-check.sh" "$live_version" "$new_version"; then
        echo "publish-preflight: unit-paths check failed" >&2; return 1
      fi
      ;;
    resolved-config)
      echo "publish-preflight: checking resolved config"
      if [[ "${ZF_PREFLIGHT_PREVIOUSLY_LIVE:-0}" == 1 ]]; then
        echo "publish-preflight: skipping resolved-config comparison for previously live version"
      elif ! python3 -I "$here/resolved-config-check.py" \
        "$live_version" "$target_repo" "$live_ref" "$new_version" "$target_repo" "$new_ref" "${intended[@]}"; then
        echo "publish-preflight: resolved-config check failed" >&2; return 1
      fi
      # Both config and dropped-file checks consume the same row format. Emit each stale-row
      # warning once per preflight, from the first comparison that reads the list.
      export ZF_INTENDED_WARNINGS_SUPPRESSED=1
      ;;
    suite-set)
      echo "publish-preflight: checking suite set"
      if ! python3 -I "$here/suite-set-check.py" "$live_version" "$new_version" "$target_repo" "$new_ref"; then
        echo "publish-preflight: suite-set check failed" >&2; return 1
      fi
      ;;
    dropped-file-refs)
      echo "publish-preflight: checking dropped file references"
      if [[ "${ZF_PREFLIGHT_PREVIOUSLY_LIVE:-0}" == 1 ]]; then
        echo "publish-preflight: skipping dropped-file-refs comparison for previously live version"
      elif ! python3 -I "$here/dropped-file-refs-check.py" "$live_version" "$new_version" "${intended[@]}"; then
        echo "publish-preflight: dropped-file-refs check failed" >&2; return 1
      fi
      export ZF_INTENDED_WARNINGS_SUPPRESSED=1
      ;;
    advisor-runner)
      echo "publish-preflight: checking advisor runner"
      if [[ "${ZF_PREFLIGHT_PREVIOUSLY_LIVE:-0}" == 1 ]]; then
        echo "publish-preflight: skipping advisor-runner check for previously live version"
      elif git -C "$target_repo" show "$new_ref:.zenoforge/advisor.json" 2>/dev/null | jq -e 'has("batchRunner")' >/dev/null 2>&1; then
        echo "publish-preflight: advisor.json sets batchRunner, which replaces the engine runner with a product fork; remove the key" >&2
        return 1
      fi
      ;;
    prompt-contract)
      echo "publish-preflight: checking prompt contracts"
      if [[ "${ZF_PREFLIGHT_PREVIOUSLY_LIVE:-0}" == 1 ]]; then
        echo "publish-preflight: skipping prompt-contract check for previously live version"
      elif ! python3 -I "$here/prompt-contract-check.py" "$new_version" "$target_repo" "$new_ref"; then
        echo "publish-preflight: prompt-contract check failed" >&2; return 1
      fi
      ;;
    *) echo "publish-preflight: unknown gate in gates.tsv: $gate" >&2; return 2 ;;
  esac
}

while IFS= read -r gate; do
  [[ -n "$gate" && "$gate" != \#* ]] || continue
  run_gate "$gate" || exit $?
done < "$here/gates.tsv"

echo "publish-preflight: OK"
