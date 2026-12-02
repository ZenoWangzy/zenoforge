#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

die() { printf 'pin-build: %s\n' "$*" >&2; exit 1; }

review_name() {
  local root="$1" name=${ZF_REVIEW_SKILL:-}
  [[ -n "$name" && -d "$root/$name" ]] || name=$(cd -- "$root" 2>/dev/null && compgen -G '*code-review' | head -n 1) || :
  [[ -n "$name" && -d "$root/$name" ]] || die "review skill directory is missing under $root"
  printf '%s' "$name"
}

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
  review_skill=$(review_name "$skills_root") || exit 1
  review12=$(hash_tree "$skills_root/$review_skill")
  advisor12=$(hash_tree "$skills_root/web-advisor-provider")
  id="${engine_sha:0:12}-${pack12:0:12}-${review12:0:12}-${advisor12:0:12}"
  version="$out_root/$id"
  engine_root="$version/engine"
  if [[ -e "$version" ]]; then
    [[ -x "$engine_root/engine-sync.sh" && ( ! -f "$snapshot/build/engine.env.flip" || -f "$engine_root/deploy.env" ) ]] \
      || die "existing version is incomplete: $version"
    printf 'pin-build: %s exists\n' "$version"
    return 0
  fi
  mkdir -p "$out_root"
  stage=$(mktemp -d "$out_root/.pin-build.XXXXXXXX")
  git -C "$engine_repo" archive "$engine_sha" engine/ | tar -x -C "$stage"
  [[ -d "$stage/engine" ]] || die "engine tree is missing at $engine_sha"
  copy_pack "$pack_root" "$stage"
  [[ ! -f "$snapshot/build/engine.env.flip" ]] || deploy_env "$stage/engine" "$snapshot/build"
  git -C "$engine_repo" archive "$engine_sha" .agents/skills 2>/dev/null | tar -x -C "$stage" || :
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
  review_skill=$(review_name "$version/.agents/skills") || exit 1
  [[ -f "$version/.agents/skills/$review_skill/SKILL.md" ]] || die 'review skill is missing'
  [[ -f "$version/.agents/skills/web-advisor-provider/SKILL.md" ]] || die 'advisor skill is missing'
  [[ -f "$version/.agents/skills/web-advisor-provider/ask.cjs" ]] || die 'advisor provider is missing'
  printf 'pin-build: check OK %s\n' "$version"
}

preflight() {
  local version="$1" agent_home live_engine live_version target_config_output unit_environment_file
  agent_home=${AGENT_HOME:-${ZF_HOME:-}}
  [[ -n "$agent_home" ]] || die 'AGENT_HOME is required for preflight'
  live_engine=$(readlink -e "$agent_home/engine-live" 2>/dev/null) || die "cannot resolve $agent_home/engine-live"
  live_version=$(dirname "$live_engine")
  [[ -d "$live_version/engine" && -d "$version/engine" ]] || die 'preflight expects engine directories in live and new versions'
  check "$version"
  if [[ -f "$version/engine/ci-target-config.mjs" ]]; then
    if ! target_config_output=$(node "$version/engine/ci-target-config.mjs" --check-required "$agent_home/engine.env" "$version/engine/deploy.env" 2>&1); then
      die "required target configuration preflight failed: $target_config_output"
    fi
  fi
  printf 'publish-preflight: OK snapshot=%s live=%s\n' "$version" "$live_version"
}

deploy_env() {
  local out=$1/deploy.env BUILD_DIR=$2 key val name mode lit pub
  local -A kd=()
  while IFS=$'\t' read -r mode lit pub _; do
    [[ $mode == KEEP-DEPLOY && -n ${pub:-} ]] && kd[$pub]=$lit
  done < "$BUILD_DIR/runtime-deploy-identities.tsv"
  {
    echo '# deploy.env, written by pin-build.sh --build from the pin snapshot build/engine.env.flip (no secrets); config.sh sources it.'
    echo '# Caller-set values win; KEEP-DEPLOY rows of runtime-deploy-identities.tsv alias runtime names both ways.'
    echo '_zf_deploy_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"'
    awk '/^# Layout$/{f=1; next} /^# Identity and host literals/{f=0} /^# G9 settings/{f=1; next} f && /^[A-Z0-9_]+="/' "$BUILD_DIR/engine.env.flip" | while IFS='=' read -r key val; do
      val=${val#\"}; val=${val%\"}
      name=${kd[${key}]:-$key}
      case $key in
        ZF_ENGINE_DIR|ZF_ENGINE_LIVE|ZF_PACK_DIR) val='$_zf_deploy_dir' ;;
        ZF_RELEASE_TRAIN_SCRIPT) val='$_zf_deploy_dir/../scripts/release/mac-autopilot/release_train.sh' ;;
        *) val=${val/#"$HOME"/\$HOME} ;;
      esac
      case $key in
        ZF_PACK_DIR|ZF_RELEASE_TRAIN_SCRIPT|ZF_CIHOST_*|ZF_CI_RUNNER_PREFIX|ZF_ACCEPTANCE_USER|ZF_INFRA_*|ZF_DEPLOY_*|ZF_PACK_PR_GATE|ZF_PACK_HOOK_STEP|ZF_SECRET_CONFIG_NAMES)
          printf 'export %s="${%s-%s}"\n' "$name" "$name" "$val" ;;
        *) printf 'export %s="${%s:-%s}"\n' "$name" "$name" "$val" ;;
      esac
    done
    while IFS=$'\t' read -r mode lit pub _; do
      [[ $mode == KEEP-DEPLOY && -n ${lit:-} && -n ${pub:-} ]] || continue
      printf 'if [[ -v %s || -v %s ]]; then\n' "$pub" "$lit"
      printf '  export %s="${%s-${%s-}}"\n' "$pub" "$pub" "$lit"
      printf '  export %s="${%s}"\n' "$lit" "$pub"
      printf 'fi\n'
    done < "$BUILD_DIR/runtime-deploy-identities.tsv"
    echo 'export AGENT_HOME="${AGENT_HOME:-$ZF_HOME}"'
    echo 'unset _zf_deploy_dir'
  } > "$out"
}

converge() {
  local snapshot="$1" home="$2" engine=${ZF_BUILD_ENGINE:-} out version live
  [[ "$engine" =~ ^[0-9a-f]{40}$ ]] || die 'converge needs the desired engine SHA in ZF_BUILD_ENGINE'
  out=$(ZF_PIN_SNAPSHOT="$snapshot" build "$engine" "$engine" "$home/engine-versions") || exit 1
  version=${out#pin-build: built }
  version=${version#pin-build: }
  version=${version% exists}
  check "$version" >/dev/null
  AGENT_HOME="$home" preflight "$version" >/dev/null
  live=$(readlink -e -- "$home/engine-live") || die "cannot resolve $home/engine-live"
  if [[ "$live" == "$(readlink -e -- "$version/engine")" ]]; then
    rm -f -- "$home/engine-versions/.lag-since"
    printf 'converge: engine-live already at %s\n' "$(basename -- "$version")"
    return 0
  fi
  AGENT_HOME="$home" ZF_PIN_PATH=1 ZF_REPO_DIR="$snapshot" ZF_CONFIG_ROOT="$snapshot" \
    bash "$here/engine-sync.sh" --pin-eval "$version" || return 1
  ln -sfn "engine-versions/$(basename -- "$version")/engine" "$home/.engine-live.$$"
  mv -Tf -- "$home/.engine-live.$$" "$home/engine-live"
  rm -f -- "$home/engine-versions/.lag-since"
  printf 'engine-sync: converged engine-live %s -> %s\n' "$(basename -- "$(dirname -- "$live")")" "$(basename -- "$version")"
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
  --converge)
    [[ $# == 3 ]] || die 'usage: --converge <pin-snapshot> <agent-home>'
    converge "$2" "$3"
    ;;
  *)
    die 'usage: --build <engine-sha> <product-sha> --out <versions-root> | --check <version-dir> | --preflight <version-dir> [intended-change-list] | --converge <pin-snapshot> <agent-home>'
    ;;
esac
