#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

die() { printf 'pin-build: %s\n' "$*" >&2; exit 1; }

# The target names its review skill directory (the same variable engine/config.sh documents); the engine holds no target names.
review_skill=${ZF_REVIEW_SKILL:-}

hash_tree() {
  local source="$1" hash_root repo tree
  [[ -d "$source" ]] || die "snapshot tree is missing: $source"
  hash_root=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-hash.XXXXXXXX")
  repo="$hash_root/repo"
  mkdir -p "$repo"
  git init -q --initial-branch=main "$repo"
  cp -a "$source/." "$repo/"
  GIT_CONFIG_NOSYSTEM=1 git -C "$repo" add -A -f
  tree=$(GIT_CONFIG_NOSYSTEM=1 git -C "$repo" write-tree)
  rm -rf "$hash_root"
  printf '%s' "${tree:0:12}"
}

copy_pack() {
  local pack_root="$1" version="$2" source rel built place
  local engine_root="$version/engine"
  mkdir -p "$version/pack"
  cp -a "$pack_root/." "$version/pack/"
  : > "$version/PACK-FILES"
  while IFS= read -r -d '' source; do
    rel=${source#"$pack_root/scripts/agent/"}
    built="$engine_root/$rel"
    mkdir -p "$(dirname "$built")"
    place=new
    [[ -e "$built" ]] && place=override
    cp -a "$source" "$built"
    printf 'scripts/agent/%s\t%s\tPACK\t%s\n' "$rel" "$rel" "$place" >> "$version/PACK-FILES"
  done < <(find "$pack_root/scripts/agent" \( -type f -o -type l \) -print0 | sort -z)
}

build() {
  local engine_sha="$1" product_sha="$2" out_root="$3" snapshot engine_repo pack_root skills_root
  local pack12 review12 advisor12 id version stage engine_root
  engine_repo=${ZF_LOCAL_CLONE:-}
  snapshot=${ZF_PIN_SNAPSHOT:-${ZF_CONFIG_ROOT:-}}
  [[ -n "$engine_repo" ]] || die 'ZF_LOCAL_CLONE is required for a pin build'
  [[ -d "$snapshot" ]] || die "pin snapshot is missing: $snapshot"
  [[ "$engine_sha" =~ ^[0-9a-f]{40}$ ]] || die 'engine SHA must be a full SHA'
  git -C "$engine_repo" cat-file -e "$engine_sha^{commit}" 2>/dev/null || die "engine commit is unavailable: $engine_sha"
  pack_root="$snapshot/build/pack"
  skills_root="$snapshot/skills"
  [[ -d "$skills_root" ]] || skills_root="$snapshot/.agents/skills"
  [[ -d "$pack_root/scripts/agent" ]] || die 'pin snapshot pack is missing scripts/agent'
  pack12=$(hash_tree "$pack_root")
  [[ -n "$review_skill" ]] || die 'ZF_REVIEW_SKILL is required for a pin build'
  review12=$(hash_tree "$skills_root/$review_skill")
  advisor12=$(hash_tree "$skills_root/web-advisor-provider")
  id="${engine_sha:0:12}-${pack12:0:12}-${review12:0:12}-${advisor12:0:12}"
  version="$out_root/$id"
  engine_root="$version/engine"
  if [[ -e "$version" ]]; then
    [[ -x "$engine_root/engine-sync.sh" ]] || die "existing version is incomplete: $version"
    printf 'pin-build: %s exists\n' "$version"
    return 0
  fi
  mkdir -p "$out_root"
  stage=$(mktemp -d "$out_root/.pin-build.XXXXXXXX")
  git -C "$engine_repo" archive "$engine_sha" engine/ | tar -x -C "$stage"
  [[ -d "$stage/engine" ]] || die "engine tree is missing at $engine_sha"
  copy_pack "$pack_root" "$stage"
  mkdir -p "$stage/.agents/skills"
  cp -a "$skills_root/$review_skill" "$stage/.agents/skills/"
  cp -a "$skills_root/web-advisor-provider" "$stage/.agents/skills/"
  {
    printf 'id=%s\n' "$id"
    printf 'zenoforge_sha=%s\n' "$engine_sha"
    printf 'product_sha=%s\n' "$product_sha"
    printf 'pack_sha=snapshot:%s\n' "$pack12"
    printf 'pack_tree=%s\n' "$pack12"
    printf 'review_skill_tree=%s\n' "$review12"
    printf 'advisor_skill_tree=%s\n' "$advisor12"
    printf 'pack_files=%s\n' "$(wc -l < "$stage/PACK-FILES")"
  } > "$stage/BUILD-INFO"
  chmod -R a-w "$stage"
  mv -- "$stage" "$version"
  printf 'pin-build: built %s\n' "$version"
}

check() {
  local version="$1" id row orig built source place ext
  local engine_root="$version/engine"
  [[ -d "$version/engine" && -f "$version/BUILD-INFO" && -f "$version/PACK-FILES" ]] \
    || die "not an engine version directory: $version"
  id=$(sed -n 's/^id=//p' "$version/BUILD-INFO")
  [[ "$(basename "$version")" == "$id" ]] || die 'version id does not match BUILD-INFO'
  [[ -z "$(find "$version" ! -type l -perm /222 -print -quit)" ]] || die "version is writable: $version"
  while IFS=$'\t' read -r orig built source place; do
    [[ -n "$orig" && -n "$built" ]] || continue
    case "$built" in
      /*|*..*) die "invalid PACK-FILES destination: $built" ;;
    esac
    [[ -f "$engine_root/$built" ]] || die "pack file is missing: $built"
    ext=${built##*.}
    case "$ext" in
      sh) bash -n "$engine_root/$built" ;;
      py) python3 -I -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$engine_root/$built" ;;
      mjs|cjs) command -v node >/dev/null || true; node --check "$engine_root/$built" 2>/dev/null || die "syntax error: $built" ;;
      json) jq -e . "$engine_root/$built" >/dev/null || die "syntax error: $built" ;;
    esac
  done < "$version/PACK-FILES"
  [[ -n "$review_skill" ]] || die 'ZF_REVIEW_SKILL is required for a pin check'
  [[ -f "$version/.agents/skills/$review_skill/SKILL.md" ]] || die 'review skill is missing'
  [[ -f "$version/.agents/skills/web-advisor-provider/SKILL.md" ]] || die 'advisor skill is missing'
  [[ -f "$version/.agents/skills/web-advisor-provider/ask.cjs" ]] || die 'advisor provider is missing'
  printf 'pin-build: check OK %s\n' "$version"
}

preflight() {
  local version="$1" agent_home live_engine live_version
  agent_home=${AGENT_HOME:-${ZF_HOME:-}}
  [[ -n "$agent_home" ]] || die 'AGENT_HOME is required for preflight'
  live_engine=$(readlink -e "$agent_home/engine-live" 2>/dev/null) || die "cannot resolve $agent_home/engine-live"
  live_version=$(dirname "$live_engine")
  [[ -d "$live_version/engine" && -d "$version/engine" ]] || die 'preflight expects engine directories in live and new versions'
  check "$version"
  printf 'publish-preflight: OK snapshot=%s live=%s\n' "$version" "$live_version"
}

case "${1:-}" in
  --build)
    [[ $# -ge 5 && "$4" == --out && -n "$5" ]] || die 'usage: --build <engine-sha> <product-sha> --out <versions-root>'
    build "$2" "$3" "$5"
    ;;
  --check)
    [[ $# == 2 ]] || die 'usage: --check <version-dir>'
    check "$2"
    ;;
  --preflight)
    [[ $# -ge 2 && $# -le 3 ]] || die 'usage: --preflight <version-dir> [intended-change-list]'
    preflight "$2"
    ;;
  *)
    die 'usage: --build <engine-sha> <product-sha> --out <versions-root> | --check <version-dir> | --preflight <version-dir> [intended-change-list]'
    ;;
esac
