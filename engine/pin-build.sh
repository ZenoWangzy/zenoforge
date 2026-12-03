#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

die() { printf 'pin-build: %s\n' "$*" >&2; exit 1; }

build() {
  local engine_sha="$1" out_root="$2" engine_repo version stage
  engine_repo=${ZF_LOCAL_CLONE:-}
  [[ -n "$engine_repo" ]] || die 'ZF_LOCAL_CLONE is required for an engine release build'
  [[ "$engine_sha" =~ ^[0-9a-f]{40}$ ]] || die 'engine SHA must be a full SHA'
  git -C "$engine_repo" cat-file -e "$engine_sha^{commit}" 2>/dev/null || die "engine commit is unavailable: $engine_sha"
  version="$out_root/$engine_sha"
  if [[ -e "$version" ]]; then
    check "$version"
    printf 'pin-build: %s exists\n' "$version"
    return 0
  fi
  mkdir -p "$out_root"
  stage=$(mktemp -d "$out_root/.pin-build.XXXXXXXX")
  if ! git -C "$engine_repo" archive "$engine_sha" engine .agents/skills | tar -x -C "$stage"; then
    rm -rf -- "$stage"
    die "could not extract engine release artifact $engine_sha"
  fi
  [[ -d "$stage/engine" ]] || { rm -rf -- "$stage"; die "engine tree is missing at $engine_sha"; }
  [[ -d "$stage/.agents/skills/code-review" ]] || { rm -rf -- "$stage"; die 'engine release artifact has no code-review skill'; }
  [[ -f "$stage/.agents/skills/web-advisor-provider/ask.cjs" ]] \
    || { rm -rf -- "$stage"; die 'engine release artifact has no web-advisor provider'; }
  printf 'id=%s\nzenoforge_sha=%s\n' "$engine_sha" "$engine_sha" > "$stage/BUILD-INFO"
  chmod -R a-w "$stage"
  mv -- "$stage" "$version"
  printf 'pin-build: built %s\n' "$version"
}

check_files() {
  local root="$1" file ext
  while IFS= read -r -d '' file; do
    ext=${file##*.}
    case "$ext" in
      sh) bash -n "$file" ;;
      py) python3 -I -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$file" ;;
      mjs|cjs|js) node --check "$file" >/dev/null ;;
      json) jq -e . "$file" >/dev/null ;;
    esac
  done < <(find "$root" -type f -print0)
}

check() {
  local version="$1" id engine_sha engine_dir
  engine_dir="$version/engine"
  [[ -d "$engine_dir" && -f "$version/BUILD-INFO" ]] || die "not an engine release artifact: $version"
  [[ ! -e "$version/build" && ! -e "$version/pack" ]] || die 'engine release artifact contains a product build or pack'
  id=$(sed -n 's/^id=//p' "$version/BUILD-INFO")
  engine_sha=$(sed -n 's/^zenoforge_sha=//p' "$version/BUILD-INFO")
  [[ "$engine_sha" =~ ^[0-9a-f]{40}$ && "$id" == "$engine_sha" && "$(basename "$version")" == "$id" ]] \
    || die 'engine release artifact id does not match BUILD-INFO'
  [[ -x "$engine_dir/engine-sync.sh" && -x "$engine_dir/pin-build.sh" \
    && -f "$engine_dir/engine-pin.sh" \
    && -f "$engine_dir/publish-preflight/pin-gates.tsv" ]] \
    || die 'engine release artifact is missing pin inputs'
  [[ -f "$version/.agents/skills/code-review/SKILL.md" \
    && -f "$version/.agents/skills/web-advisor-provider/SKILL.md" \
    && -f "$version/.agents/skills/web-advisor-provider/ask.cjs" ]] \
    || die 'engine release artifact is missing an engine-owned skill'
  [[ -z "$(find "$version" ! -type l -perm /222 -print -quit)" ]] || die "engine release artifact is writable: $version"
  check_files "$engine_dir"
  check_files "$version/.agents/skills"
  printf 'pin-build: check OK %s\n' "$version"
}

preflight() {
  local version="$1" agent_home live_engine live_version target_config_output unit_environment_file engine_dir
  agent_home=${AGENT_HOME:-${ZF_HOME:-}}
  [[ -n "$agent_home" ]] || die 'AGENT_HOME is required for preflight'
  live_engine=$(readlink -e "$agent_home/engine-live" 2>/dev/null) || die "cannot resolve $agent_home/engine-live"
  live_version=$(dirname "$live_engine")
  engine_dir="$version/engine"
  [[ -d "$live_version/engine" && -d "$engine_dir" ]] || die 'preflight expects engine release artifacts in live and new versions'
  if [[ -d "$version/pack" && -f "$version/PACK-FILES" && -f "$version/BUILD-INFO" ]] \
    && grep -q '^product_sha=' "$version/BUILD-INFO"; then
    [[ -f "$engine_dir/publish-preflight/pin-gates.tsv" ]] \
      || die 'legacy pin artifact is missing engine-owned preflight gates'
  else
    check "$version"
  fi
  bash "$engine_dir/publish-preflight/run.sh" --engine-pin "$live_version" "$version"
  if [[ -f "$engine_dir/ci-target-config.mjs" ]]; then
    if ! target_config_output=$(node "$engine_dir/ci-target-config.mjs" --check-required "$agent_home/engine.env" "$engine_dir/deploy.env" 2>&1); then
      die "required target configuration preflight failed: $target_config_output"
    fi
  fi
  printf 'publish-preflight: OK snapshot=%s live=%s\n' "$version" "$live_version"
}

converge() {
  local home="$1" engine=${ZF_BUILD_ENGINE:-} engine_repo=${ZF_LOCAL_CLONE:-} version live engine_dir
  [[ "$engine" =~ ^[0-9a-f]{40}$ ]] || die 'converge needs the desired engine SHA in ZF_BUILD_ENGINE'
  [[ -n "$home" ]] || die 'converge needs AGENT_HOME'
  [[ -n "$engine_repo" ]] || die 'converge needs ZF_LOCAL_CLONE'
  version="$home/engine-versions/$engine"
  engine_dir="$version/engine"
  build "$engine" "$home/engine-versions" >/dev/null
  check "$version" >/dev/null
  AGENT_HOME="$home" preflight "$version" >/dev/null
  live=$(readlink -e -- "$home/engine-live") || die "cannot resolve $home/engine-live"
  if [[ "$live" == "$(readlink -e -- "$version/engine")" ]]; then
    rm -f -- "$home/engine-versions/.lag-since"
    printf 'converge: engine-live already at %s\n' "$engine"
    return 0
  fi
  env -u ZF_REPO_DIR -u ZF_CONFIG_ROOT -u ZF_PIN_SNAPSHOT \
    AGENT_HOME="$home" ZF_PIN_PATH=1 ZF_BUILD_ENGINE="$engine" ZF_LOCAL_CLONE="$engine_repo" \
    bash "$engine_dir/engine-sync.sh" --pin-eval "$version" || return 1
  ln -sfn "engine-versions/$engine/engine" "$home/.engine-live.$$"
  mv -Tf -- "$home/.engine-live.$$" "$home/engine-live"
  rm -f -- "$home/engine-versions/.lag-since"
  printf 'engine-sync: converged engine-live %s -> %s\n' "$(basename -- "$(dirname -- "$live")")" "$engine"
}

case "${1:-}" in
  --build)
    [[ $# == 4 && "$3" == --out && -n "$4" ]] || die 'usage: --build <engine-sha> --out <versions-root>'
    build "$2" "$4"
    ;;
  --check)
    [[ $# == 2 ]] || die 'usage: --check <engine-version-dir>'
    check "$2"
    ;;
  --preflight)
    [[ $# == 2 ]] || die 'usage: --preflight <engine-version-dir>'
    preflight "$2"
    ;;
  --converge)
    [[ $# == 2 ]] || die 'usage: --converge <agent-home>'
    converge "$2"
    ;;
  *)
    die 'usage: --build <engine-sha> --out <versions-root> | --check <engine-version-dir> | --preflight <engine-version-dir> | --converge <agent-home>'
    ;;
esac
