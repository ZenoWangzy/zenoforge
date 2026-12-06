source "$land_script_dir/rule-file-paths.sh"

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
  local commit="$1" changed_file="$2"
  git grep -z -I -l -F -e "$changed_file" "$commit" -- \
    ':(glob)**/*.test.*' ':(glob)**/tests/**'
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
    [[ "${subject,,}" == '[skip ci]'* ]] || continue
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

ci_running_test_referenced_change() {
  local range="$1" commit message changed_file grep_status commit_test_reference
  local -a changed_files=()
  local commits
  commits="$(git rev-list --reverse "$range")" || return 1
  [[ -n "$commits" ]] || return 1
  while IFS= read -r commit; do
    message="$(git show -s --format=%B "$commit")" || return 1
    if grep -Eqi '\[(skip ci|ci skip|no ci|skip actions|actions skip)\]|^[[:space:]]*skip-checks:[[:space:]]*true[[:space:]]*$' <<< "$message"; then
      return 1
    fi
    commit_test_reference=0
    changed_files=()
    while IFS= read -r -d '' changed_file; do changed_files+=("$changed_file"); done \
      < <(git diff-tree --root --no-commit-id --name-only --no-renames -r -z "$commit")
    for changed_file in "${changed_files[@]}"; do
      if test_file_references_path "$commit" "$changed_file" >/dev/null; then
        commit_test_reference=1
        break
      else
        grep_status=$?
        ((grep_status == 1)) || return "$grep_status"
      fi
    done
    ((commit_test_reference)) || return 1
  done <<< "$commits"
  return 0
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
