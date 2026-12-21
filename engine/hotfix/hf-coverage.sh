#!/usr/bin/env bash
transport_path="$(dirname -- "${BASH_SOURCE[0]}")/../lib.d/transport.sh"
if [[ ! -f "$transport_path" ]]; then transport_path="$(git rev-parse --show-toplevel)/engine/lib.d/transport.sh"; fi
source "$transport_path"

HF_COVERAGE_PATHS=()
HF_COVERAGE_UNSHIPPED=0
HF_COVERAGE_TOTAL=0
HF_COVERAGE_COORD=
HF_COVERAGE_SELECTED=none
HF_COVERAGE_SELECTED_PATHS=()

hf_coverage_route() {
  local path=$1 name=${1##*/}
  case "$name" in
    package.json | pnpm-lock.yaml | package-lock.json | npm-shrinkwrap.json | yarn.lock | bun.lock | bun.lockb | \
      Cargo.lock | Gemfile.lock | Pipfile.lock | poetry.lock | uv.lock | composer.lock | *.lock | *.lockb | *lock.yaml | *lock.yml | \
      .npmrc | pnpm-workspace.yaml | requirements*.txt | *constraints*.txt | Dockerfile* | *.Dockerfile | *.dockerfile)
      printf 'image\n'
      return
      ;;
  esac
  case "$path" in
    migrations | migrations/* | */migrations | */migrations/* | migration | migration/* | */migration | */migration/* | \
      *compose*.yml | *compose*.yaml)
      printf 'image\n'
      return
      ;;
  esac
  if [[ $path =~ (^|/)(tests|test|__tests__|fixtures|lessons|docs|\.github|\.agents|\.zenoforge)/ ]] || \
    [[ $name == *.test.* || $name == *.spec.* || $name == test_*.py ]]; then
    printf 'none\n'
    return
  fi
  if [[ $path =~ ^packages/[^/]+/runtime/vecta/variants/.+/topics/[^/]+\.md$ ]]; then
    printf 'topics\n'
  elif [[ $path =~ ^packages/fruit-industry-pack/runtime/hermes/fruit-v4-workbench-hooks/(__init__|direct_review|document_review)\.py$ ]]; then
    printf 'hook\n'
  elif [[ $path == packages/ui-blocks/* || $path == infra/open-webui/source-patches/* || $path == infra/open-webui/patches/branding/* ]]; then
    printf 'webui-static\n'
  elif [[ $path == packages/fruit-industry-pack/src/* ]]; then
    printf 'dist\n'
  elif [[ $path == packages/fleet-gateway/src/* || $path == packages/fleet-gateway/assets/* || \
    $path == packages/workflow-engine/src/* || $path == packages/sports-rights-industry-pack/src/* ]]; then
    printf 'runtime-dist:fleet-gateway\n'
  elif [[ $path == packages/channel-gateway/src/* ]]; then
    printf 'runtime-dist:channel-gateway\n'
  elif [[ $path == packages/employee-runtime/src/* || $path == packages/employee-runtime/hermes-patches/* || $path == scripts/office/* ]]; then
    printf 'runtime-dist:employee-runtime\n'
  elif [[ $path == packages/shared/src/* || $path == packages/auth-tokens/src/* || $path == packages/agent-runtime/src/* || $path == packages/doc-tools/src/* ]]; then
    printf 'runtime-dist:fleet-gateway,runtime-dist:channel-gateway\n'
  else
    printf 'image\n'
  fi
}

hf_coverage_route_label() {
  case "$1" in
    topics) printf 'hf-apply-topics.sh\n' ;;
    hook) printf 'hf-apply-hook.sh\n' ;;
    dist) printf 'hf-apply-dist.sh\n' ;;
    webui-static) printf 'hf-apply-webui-static.sh\n' ;;
    runtime-dist:fleet-gateway) printf 'hf-apply-runtime-dist.sh fleet-gateway\n' ;;
    runtime-dist:channel-gateway) printf 'hf-apply-runtime-dist.sh channel-gateway\n' ;;
    runtime-dist:employee-runtime) printf 'hf-apply-runtime-dist.sh employee-runtime\n' ;;
    runtime-dist:fleet-gateway,runtime-dist:channel-gateway) printf 'hf-apply-runtime-dist.sh fleet-gateway 或 channel-gateway\n' ;;
    image) printf '需镜像发版\n' ;;
    none) printf '不需要发\n' ;;
    *) printf '需镜像发版\n' ;;
  esac
}

hf_coverage_route_matches() {
  local routes=,$1, selected=$2
  [[ $routes == *,$selected,* ]]
}

hf_coverage_emit() {
  if [[ -n ${HF_COVERAGE_COORD:-} ]]; then
    tee -a "$HF_COVERAGE_COORD"
  else
    cat
  fi
}

hf_coverage_commit_allowed() {
  local repo=$1 requested=$2 candidate pr_number pr_sha
  [[ $requested =~ ^[0-9a-fA-F]{7,64}$ ]] || return 2
  requested=${requested,,}
  git -C "$repo" fetch -q origin main || return 1
  candidate=$(git -C "$repo" rev-parse --verify "$requested^{commit}" 2>/dev/null || true)
  if [[ $candidate =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] && \
    git -C "$repo" merge-base --is-ancestor "$candidate" origin/main 2>/dev/null; then
    HF_COVERAGE_SHA=$candidate
    HF_COVERAGE_CARRIER=$candidate
    return 0
  fi
  unset GH_TOKEN
  while IFS=$'\t' read -r pr_number pr_sha; do
    [[ $pr_number =~ ^[1-9][0-9]*$ && $pr_sha == "$requested"* ]] || continue
    git -C "$repo" fetch -q origin "pull/$pr_number/head" || return 1
    candidate=$(git -C "$repo" rev-parse --verify 'FETCH_HEAD^{commit}') || return 1
    [[ $candidate == "$pr_sha" ]] || return 1
    HF_COVERAGE_SHA=$candidate
    HF_COVERAGE_CARRIER=$pr_number
    return 0
  done < <(cd "$repo" && gh pr list --label hotfix --state open --json number,headRefOid -q '.[] | [.number,.headRefOid] | @tsv')
  printf 'hf-coverage: %s is neither an origin/main ancestor nor an open hotfix PR head\n' "$requested" >&2
  return 1
}

hf_coverage_lookup_commit() {
  local repo=$1 requested=$2 candidate pr_number pr_sha
  [[ $requested =~ ^[0-9a-fA-F]{7,64}$ ]] || return 2
  requested=${requested,,}
  git -C "$repo" fetch -q origin main || return 1
  candidate=$(git -C "$repo" rev-parse --verify "$requested^{commit}" 2>/dev/null || true)
  if [[ $candidate =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
    HF_COVERAGE_SHA=$candidate
    return 0
  fi
  unset GH_TOKEN
  while IFS=$'\t' read -r pr_number pr_sha; do
    [[ $pr_number =~ ^[1-9][0-9]*$ && $pr_sha == "$requested"* ]] || continue
    git -C "$repo" fetch -q origin "pull/$pr_number/head" || return 1
    candidate=$(git -C "$repo" rev-parse --verify 'FETCH_HEAD^{commit}') || return 1
    [[ $candidate == "$pr_sha" ]] || return 1
    HF_COVERAGE_SHA=$candidate
    return 0
  done < <(cd "$repo" && gh pr list --label hotfix --state open --json number,headRefOid -q '.[] | [.number,.headRefOid] | @tsv')
  printf 'hf-coverage: source revision is unavailable: %s\n' "$requested" >&2
  return 1
}

hf_coverage_collect_paths() {
  local repo=$1 sha=$2 parent
  HF_COVERAGE_PATHS=()
  if git -C "$repo" merge-base --is-ancestor "$sha" origin/main 2>/dev/null; then
    parent=$(git -C "$repo" rev-parse --verify "$sha^1" 2>/dev/null || true)
    if [[ $parent =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
      mapfile -d '' -t HF_COVERAGE_PATHS < <(git -C "$repo" diff --no-renames --name-only -z "$parent" "$sha")
    fi
  else
    mapfile -d '' -t HF_COVERAGE_PATHS < <(git -C "$repo" diff --no-renames --name-only -z "origin/main...$sha")
  fi
}

hf_coverage_path_was_selected() {
  local path=$1 selected=$2; shift 2
  local candidate
  hf_coverage_route_matches "$(hf_coverage_route "$path")" "$selected" || return 1
  (($# == 0)) && return 0
  for candidate in "$@"; do [[ $candidate == "$path" ]] && return 0; done
  return 1
}

hf_coverage_begin() {
  local repo=$1 sha=$2 selected=$3 coord=$4 path route label; shift 4
  local -a selected_paths=("$@")
  hf_coverage_collect_paths "$repo" "$sha"
  HF_COVERAGE_TOTAL=${#HF_COVERAGE_PATHS[@]}
  HF_COVERAGE_UNSHIPPED=0
  HF_COVERAGE_COORD=$coord
  HF_COVERAGE_SELECTED=$selected
  HF_COVERAGE_SELECTED_PATHS=("${selected_paths[@]}")
  printf '\nHotfix candidate %s changed paths (%s files)\n' "$sha" "$HF_COVERAGE_TOTAL" | hf_coverage_emit
  if ((${#HF_COVERAGE_PATHS[@]} == 0)); then
    printf 'CANDIDATE: no changed files\n' | hf_coverage_emit
  fi
  for path in "${HF_COVERAGE_PATHS[@]}"; do
    route=$(hf_coverage_route "$path")
    label=$(hf_coverage_route_label "$route")
    printf 'CANDIDATE: %s -> %s\n' "$path" "$label" | hf_coverage_emit
    if [[ $route == none ]]; then
      printf 'NOT-NEEDED: %s -> %s\n' "$path" "$label" | hf_coverage_emit
      continue
    fi
    if ! hf_coverage_path_was_selected "$path" "$selected" "${selected_paths[@]}"; then
      printf 'NOT-SHIPPED: %s -> %s\n' "$path" "$label" | hf_coverage_emit
      HF_COVERAGE_UNSHIPPED=$((HF_COVERAGE_UNSHIPPED + 1))
    fi
  done
}

hf_coverage_mark_not_shipped() {
  local path=$1 candidate route label
  for candidate in "${HF_COVERAGE_PATHS[@]}"; do
    [[ $candidate == "$path" ]] || continue
    if ! hf_coverage_path_was_selected "$candidate" "$HF_COVERAGE_SELECTED" "${HF_COVERAGE_SELECTED_PATHS[@]}"; then
      return 0
    fi
  done
  route=$(hf_coverage_route "$path")
  label=$(hf_coverage_route_label "$route")
  if [[ $route == none ]]; then
    for candidate in "${HF_COVERAGE_PATHS[@]}"; do [[ $candidate == "$path" ]] && return 0; done
    printf 'NOT-NEEDED: %s -> %s\n' "$path" "$label" | hf_coverage_emit
    return 0
  fi
  printf 'NOT-SHIPPED: %s -> %s\n' "$path" "$label" | hf_coverage_emit
  HF_COVERAGE_UNSHIPPED=$((HF_COVERAGE_UNSHIPPED + 1))
}

hf_coverage_finish() {
  if ((HF_COVERAGE_UNSHIPPED > 0)); then
    printf 'PARTIAL: %s 个文件没送\n' "$HF_COVERAGE_UNSHIPPED" | hf_coverage_emit
  else
    printf 'OK\n' | hf_coverage_emit
  fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
  source "$here/../config.sh"
  (($# == 2 || $# == 3)) && [[ $1 == list && ( $# == 2 || -f $3 ) ]] || {
    echo 'usage: hf-coverage.sh list <sha> [coord.md]' >&2
    exit 2
  }
  coord=${3:-}
  config=$(zf_config_file hotfix.json) || config=
  [[ -n $config && -r $config ]] || { echo 'hf-coverage: configure apply_dist in hotfix.json' >&2; exit 1; }
  repo_home_relative=$(jq -er '.apply_dist.repo_home_relative | select(type == "string" and length > 0)' "$config") || {
    echo 'hf-coverage: apply_dist.repo_home_relative is missing' >&2
    exit 1
  }
  repo_env=$(jq -er '.apply_dist.repo_env | select(type == "string" and test("^[A-Za-z_][A-Za-z0-9_]*$"))' "$config") || {
    echo 'hf-coverage: apply_dist.repo_env is missing' >&2
    exit 1
  }
  [[ $repo_home_relative != /* && /$repo_home_relative/ != */../* ]] || {
    echo 'hf-coverage: invalid source checkout path' >&2
    exit 1
  }
  repo=$(printenv "$repo_env" 2>/dev/null || true)
  [[ -n $repo ]] || repo="$HOME/$repo_home_relative"
  [[ -d $repo ]] || { printf 'hf-coverage: source repository is unavailable: %s\n' "$repo" >&2; exit 1; }
  hf_coverage_lookup_commit "$repo" "$2"
  hf_coverage_begin "$repo" "$HF_COVERAGE_SHA" none "$coord"
  hf_coverage_finish
fi
