source "$land_script_dir/rule-file-paths.sh"

land_engine_pin_sensitive_path() {
  case "$1" in
    engine/*|.agents/skills/*|tools/pin-*|tools/zf-pin-*|tools/auto-pin*|tools/merge-pr*|tools/quick-land.sh) return 0 ;;
    *) return 1 ;;
  esac
}

land_engine_pin_sensitive_range() {
  local repo="$1" base="$2" head="$3" paths path
  paths="$(git -C "$repo" diff --name-only --no-renames "$base...$head")" || return 2
  while IFS= read -r path; do
    land_engine_pin_sensitive_path "$path" && return 0
  done <<< "$paths"
  return 1
}

land_engine_live_artifact() {
  local live_engine
  live_engine="$(cd -- "$1" 2>/dev/null && pwd -P)" || return 1
  [[ "$live_engine" == */engine && -d "${live_engine%/engine}/engine" ]] || return 1
  printf '%s\n' "${live_engine%/engine}"
}

land_engine_artifact_preflight() (
  set -uo pipefail
  local engine_repo_input="${1:-}" selected_sha="${2:-unknown}" live_artifact_input="${3:-}"
  local engine_repo live_artifact runner out_root output status=0 reason runner_cmd
  if (($# != 3)); then
    printf 'zf-pin-dry: selected sha=%s refused: expected engine repository, full candidate SHA, and live engine artifact\n' "$selected_sha" >&2
    return 1
  fi
  engine_repo="$(git -C "$engine_repo_input" rev-parse --show-toplevel 2>/dev/null)" || {
    printf 'zf-pin-dry: selected sha=%s refused: engine repository is unavailable\n' "$selected_sha" >&2
    return 1
  }
  if [[ ! "$selected_sha" =~ ^[0-9a-f]{40}$ ]] \
      || [[ "$(git -C "$engine_repo" rev-parse --verify "$selected_sha^{commit}" 2>/dev/null || true)" != "$selected_sha" ]]; then
    printf 'zf-pin-dry: selected sha=%s refused: candidate SHA must be a full commit SHA available in the engine repository\n' "$selected_sha" >&2
    return 1
  fi
  live_artifact="$(cd -- "$live_artifact_input" 2>/dev/null && pwd -P)" || {
    printf 'zf-pin-dry: selected sha=%s refused: live engine artifact is unavailable\n' "$selected_sha" >&2
    return 1
  }
  runner="$live_artifact/engine/pin-build.sh"
  [[ -f "$runner" && ! -L "$runner" ]] || {
    printf 'zf-pin-dry: selected sha=%s refused: live artifact has no engine pin-build command\n' "$selected_sha" >&2
    return 1
  }
  command -v timeout >/dev/null 2>&1 || {
    printf 'zf-pin-dry: selected sha=%s refused: timeout command is unavailable\n' "$selected_sha" >&2
    return 1
  }
  out_root="$(mktemp -d "${TMPDIR:-/tmp}/zf-engine-artifact.XXXXXXXX")" || {
    printf 'zf-pin-dry: selected sha=%s refused: cannot create artifact workspace\n' "$selected_sha" >&2
    return 1
  }
  trap 'chmod -R u+w -- "$out_root" >/dev/null 2>&1 || :; rm -r -- "$out_root" >/dev/null 2>&1 || :' EXIT
  runner_cmd='
set -euo pipefail
engine_repo="$1"
selected_sha="$2"
live_artifact="$3"
out_root="$4"
runner="$live_artifact/engine/pin-build.sh"
bash "$runner" --artifact-build "$engine_repo" "$selected_sha" --out "$out_root"
artifact="$out_root/$selected_sha"
[[ -d "$artifact" ]] || { echo "artifact build did not create selected SHA $selected_sha" >&2; exit 1; }
bash "$runner" --artifact-check "$artifact"
bash "$runner" --artifact-preflight "$artifact"
'
  if output="$(env -i PATH="$PATH" TMPDIR="${TMPDIR:-/tmp}" timeout --signal=TERM --kill-after=5s 500s \
      bash -c "$runner_cmd" artifact-preflight "$engine_repo" "$selected_sha" "$live_artifact" "$out_root" 2>&1)"; then
    printf '%s\n' "$output" >&2
    printf 'zf-pin-dry: selected sha=%s passed\n' "$selected_sha" >&2
    return 0
  else
    status=$?
  fi
  if [[ "$status" == 124 || "$status" == 137 ]]; then
    reason='artifact preflight timed out'
  else
    reason="$(awk 'NF { line = $0 } END { print line }' <<< "$output")"
    [[ -n "$reason" ]] || reason="artifact build, check, or preflight failed with status $status"
  fi
  printf '%s\n' "$output" >&2
  printf 'zf-pin-dry: selected sha=%s refused: %s\n' "$selected_sha" "$reason" >&2
  return 1
)

skip_ci_test_reference_exemption() {
  local subject="$1" changed_file kind pack_rel="${ZF_PACK_REL:-engine}" all_config=1 pin_build=0
  shift
  if [[ "$subject" == '[skip ci] chore(engine): pin zenoforge '* ]]; then
    for changed_file in "$@"; do
      case "$changed_file" in
        .zenoforge/build.json) pin_build=1 ;;
        .zenoforge/build/intended-changes.tsv) ;;
        *) return 1 ;;
      esac
    done
    ((pin_build))
    return
  fi
  (($# > 0)) || all_config=0
  for changed_file in "$@"; do
    if [[ ! "$changed_file" =~ ^\.zenoforge/([^/]*|mac-autopilot/[^/]*)\.json$ ]]; then
      all_config=0
      break
    fi
  done
  ((all_config)) && return 0
  if [[ "$subject" == '[skip ci] chore(factory): '* ]]; then
    (($# == 1)) && [[ "$1" == .zenoforge/mac-autopilot/config.template.json ]]
    return
  fi
  case "$subject" in
    '[skip ci] fold merged lesson fragments'|'[skip ci] fold lesson documentation') kind=fold ;;
    '[skip ci] assign merged lesson IDs') kind=assign ;;
    *) return 1 ;;
  esac
  (($# > 0)) || return 1
  for changed_file in "$@"; do
    case "$changed_file" in
      lessons/RULES.md|lessons/CATALOG.md|lessons/full/*.md) ;;
      lessons/pending/*.json)
        [[ "$kind" == fold ]] || return 1
        ;;
      "$pack_rel"/state/incident-guards.json|"$pack_rel"/state/incident-guards.d/*.json|\
        .zenoforge/state/incident-guards.json|.zenoforge/state/incident-guards.d/*.json)
        [[ "$kind" == assign ]] || return 1
        ;;
      *) return 1 ;;
    esac
  done
}

test_file_references_path() {
  local commit="$1" changed_file="$2" grep_status test_entry test_file source stripped repo_root helper_path candidates_file
  local -a candidates=()
  repo_root="$(git rev-parse --show-toplevel)" || return 2
  helper_path="$land_script_dir/source-comments.mjs"
  candidates_file="$(mktemp "${TMPDIR:-/tmp}/zf-land-skip-ci-candidates.XXXXXX")" || return 2
  if git grep -z -I -l -F -e "$changed_file" "$commit" -- \
    ':(glob)**/*.test.*' ':(glob)**/tests/**' > "$candidates_file"; then
    mapfile -d '' -t candidates < "$candidates_file"
  else
    grep_status=$?
    rm -f -- "$candidates_file"
    return "$grep_status"
  fi
  rm -f -- "$candidates_file"
  for test_entry in "${candidates[@]}"; do
    test_file="${test_entry#${commit}:}"
    source="$(git show "$commit:$test_file")" || return 2
    if ! stripped="$(printf '%s' "$source" | \
      ZF_SOURCE_COMMENT_HELPER="$helper_path" ZF_SOURCE_COMMENT_PATH="$test_file" \
        node --input-type=module -e '
          import { pathToFileURL } from "node:url";
          let source = "";
          for await (const chunk of process.stdin) source += chunk;
          const helper = await import(pathToFileURL(process.env.ZF_SOURCE_COMMENT_HELPER));
          const testPath = process.env.ZF_SOURCE_COMMENT_PATH;
          const kind = helper.sourceCommentKind(testPath);
          if (!kind) throw new Error(`unsupported test file source kind: ${testPath}`);
          const stripped = helper.stripSourceComments(kind, source, testPath);
          if (typeof stripped !== "string") throw new Error(`could not strip comments from ${testPath}`);
          process.stdout.write(stripped);
        ')"; then
      printf 'land-direct-main: could not strip source comments from test file=%s\n' "$test_file" >&2
      return 2
    fi
    if grep -F -q -e "$changed_file" <<< "$stripped"; then
      printf '%s\0' "$test_entry"
      return 0
    fi
  done
  return 1
}

refuse_skip_ci_test_references() {
  local range="$1" commit subject changed_file grep_status test_file
  local matches_file
  local -a test_files=() changed_files=()
  local commits
  commits="$(git rev-list --reverse "$range")" || return 1
  [[ -n "$commits" ]] || return 0
  matches_file="$(mktemp "${TMPDIR:-/tmp}/zf-land-skip-ci-tests.XXXXXX")" || return 1
  while IFS= read -r commit; do
    subject="$(git show -s --format=%s "$commit")" || { rm -f -- "$matches_file"; return 1; }
    message="$(git show -s --format=%B "$commit")" || { rm -f -- "$matches_file"; return 1; }
    if ! grep -Eqi '\[(skip ci|ci skip|no ci|skip actions|actions skip)\]|^[[:space:]]*skip-checks:[[:space:]]*true[[:space:]]*$' <<< "$message"; then continue; fi
    changed_files=()
    while IFS= read -r -d '' changed_file; do changed_files+=("$changed_file"); done \
      < <(git diff-tree --root --no-commit-id --name-only --no-renames -r -z "$commit")
    if skip_ci_test_reference_exemption "$subject" "${changed_files[@]}"; then
      continue
    fi
    for changed_file in "${changed_files[@]}"; do
      if test_file_references_path "$commit" "$changed_file" > "$matches_file"; then
        mapfile -d '' -t test_files < "$matches_file"
        printf 'land-direct-main: refusing [skip ci] commit=%s changed file %s is referenced by test files:\n' \
          "$commit" "$changed_file" >&2
        for test_file in "${test_files[@]}"; do
          printf '  %s\n' "${test_file#"$commit":}" >&2
        done
        printf 'land-direct-main: next step: land without [skip ci] (PR or CI-running commit) instead\n' >&2
        rm -f -- "$matches_file"
        return 1
      else
        grep_status=$?
        if ((grep_status != 1)); then
          printf 'land-direct-main: could not check [skip ci] test references for commit=%s changed file=%s\n' \
            "$commit" "$changed_file" >&2
          rm -f -- "$matches_file"
          return "$grep_status"
        fi
      fi
    done
  done <<< "$commits"
  rm -f -- "$matches_file"
}

build_json_pin_only() {
  local base="$1" head="$2" before after
  before="$(git show "$base:.zenoforge/build.json" 2>/dev/null | jq -S 'del(.engine)')" || return 1
  after="$(git show "$head:.zenoforge/build.json" 2>/dev/null | jq -S 'del(.engine)')" || return 1
  [[ "$before" == "$after" ]]
}

syntax_only_landing() {
  local base="$1" head="$2" pack_rel="${ZF_PACK_REL:-engine}" path found=0
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    found=1
    case "$path" in packages/*|infra/*|deploy/*|migrations/*) return 1 ;; esac
    case "$path" in
      .zenoforge/build.json) build_json_pin_only "$base" "$head" || return 1 ;;
      *.md|docs/*|lessons/*|"$pack_rel"/state/*.json|.zenoforge/build/intended-changes.tsv|.zenoforge/state/hand-priority.json|.zenoforge/state/incident-guards.json|.zenoforge/state/incident-guards.d/*.json|\
        "$pack_rel"/prompts/*|.zenoforge/prompts/*|\
        "$pack_rel"/mac-autopilot/config.template.json|.zenoforge/mac-autopilot/config.template.json|.agents/skills/*) ;;
      *) land_direct_main_judging_path "$path" || return 1 ;;
    esac
  done < <(git diff --name-only --no-renames "$base...$head")
  (( found == 1 ))
}

land_direct_main_judging_path() {
  local path="$1" rule_file manifest_path repo_dir
  local mandatory_list
  mandatory_list="$(rule_manifest_mandatory_paths "$land_script_dir/state/rule-files.json")" || return 1
  repo_dir="$(git rev-parse --show-toplevel)" || return 1
  while IFS= read -r rule_file; do
    [[ -n "$rule_file" ]] || continue
    rule_manifest_path_aliases "$rule_file" "$repo_dir"
    for manifest_path in "${rule_manifest_aliases[@]}"; do
      rule_manifest_path_matches "$path" "$manifest_path" && return 0
    done
  done <<< "$mandatory_list"
  return 1
}

land_direct_main_judging_landing() {
  local base="$1" head="$2" path
  while IFS= read -r path; do
    land_direct_main_judging_path "$path" && return 0
  done < <(git diff --name-only --no-renames "$base...$head")
  return 1
}

land_direct_main_rule_actor() {
  local actor="${ZF_AGENT_NAME-}" branch
  case "$actor" in
    supervisor) printf supervisor; return 0 ;;
    ''|head) ;;
    *) printf '%s' "$actor"; return 0 ;;
  esac
  branch="$(git branch --show-current 2>/dev/null || true)"
  if [[ -n "$branch" ]]; then
    printf 'unit:%s' "$branch"
  else
    printf unit
  fi
}
