#!/usr/bin/env bash
set -euo pipefail
readonly engine_artifact_dir=engine
export LC_ALL=C
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

die() { printf 'pin-build: %s\n' "$*" >&2; exit 1; }

review_name() {
  local root="$1" name=${ZF_REVIEW_SKILL:-}
  [[ -n "$name" && -d "$root/$name" ]] || name=$(cd -- "$root" 2>/dev/null && compgen -G '*code-review' | head -n 1) || :
  [[ -n "$name" && -d "$root/$name" ]] || die "review skill directory is missing under $root"
  printf '%s' "$name"
}

hash_tree_cleanup() {
  local status=$? hash_root="$1"
  trap - EXIT
  chmod -R u+w -- "$hash_root" 2>/dev/null || :
  rm -rf -- "$hash_root" || status=1
  exit "$status"
}

hash_tree_prune() {
  local scratch_parent="$1" stale
  while IFS= read -r -d '' stale; do
    chmod -R u+w -- "$stale" 2>/dev/null || :
    rm -rf -- "$stale" || return 1
  done < <(find "$scratch_parent" -mindepth 1 -maxdepth 1 -type d -name 'zf-pin-hash.*' -mmin +60 -print0)
}

hash_tree() (
  local source="$1" length=${2:-12} scratch_parent=${3:-${TMPDIR:-/tmp}}
  local hash_root repo tree cleanup_cmd
  [[ -d "$source" ]] || die "snapshot tree is missing: $source"
  [[ -d "$scratch_parent" && -w "$scratch_parent" ]] || scratch_parent=${TMPDIR:-/tmp}
  hash_tree_prune "$scratch_parent" || return 1
  hash_root=$(mktemp -d "$scratch_parent/zf-pin-hash.XXXXXXXX") || return 1
  printf -v cleanup_cmd 'hash_tree_cleanup %q' "$hash_root"
  trap "$cleanup_cmd" EXIT
  repo="$hash_root/repo"
  mkdir -p "$repo" || return 1
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git init -q --initial-branch=main "$repo" || return 1
  cp -a "$source/." "$repo/" || return 1
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$repo" add -A -f || return 1
  tree=$(GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$repo" write-tree) || return 1
  printf '%s' "${tree:0:length}"
)

artifact_die() {
  local sha=${1:-unknown}
  shift || :
  printf 'pin-build: artifact SHA=%s refused: %s\n' "$sha" "$*" >&2
  exit 1
}

artifact_info_value() {
  sed -n "s/^$2=//p" "$1"
}

artifact_sha_hint() {
  local info="$1/BUILD-INFO" sha
  sha=$(sed -n 's/^engine_sha=//p' "$info" 2>/dev/null | head -n 1)
  [[ -n "$sha" ]] || sha=$(sed -n 's/^zenoforge_sha=//p' "$info" 2>/dev/null | head -n 1)
  printf '%s' "${sha:-unknown}"
}

artifact_field_count() {
  awk -F= -v key="$2" '$1 == key { count++ } END { print count + 0 }' "$1"
}

verify_artifact_source_binding() {
  python3 -I - "$1" "$2" "$3" "$4" <<'PY'
import base64, hashlib, sys
info_path, expected_sha, engine_tree, skills_tree = sys.argv[1:]
values = {}
with open(info_path, encoding='utf-8') as info:
    for line in info:
        key, separator, value = line.rstrip('\n').partition('=')
        if key in ('source_commit', 'source_root_tree', 'source_agents_tree'):
            if key in values or not separator:
                raise SystemExit(1)
            values[key] = value
if set(values) != {'source_commit', 'source_root_tree', 'source_agents_tree'}:
    raise SystemExit(1)
try:
    commit = base64.b64decode(values['source_commit'], validate=True)
    root_tree = base64.b64decode(values['source_root_tree'], validate=True)
    agents_tree = base64.b64decode(values['source_agents_tree'], validate=True)
except Exception:
    raise SystemExit(1)
def object_sha(kind, value):
    return hashlib.sha1(f'{kind} {len(value)}\0'.encode() + value).hexdigest()
if object_sha('commit', commit) != expected_sha:
    raise SystemExit(1)
commit_tree = commit.split(b'\n', 1)[0].split(b' ', 1)
if len(commit_tree) != 2 or commit_tree[0] != b'tree':
    raise SystemExit(1)
root_sha = commit_tree[1].decode('ascii', errors='strict')
if object_sha('tree', root_tree) != root_sha:
    raise SystemExit(1)
def entries(tree):
    result = {}
    offset = 0
    while offset < len(tree):
        space = tree.find(b' ', offset)
        end = tree.find(b'\0', space + 1)
        if space < 0 or end < 0 or end + 21 > len(tree):
            raise SystemExit(1)
        mode = tree[offset:space]
        name = tree[space + 1:end]
        result[name] = (mode, tree[end + 1:end + 21].hex())
        offset = end + 21
    return result
root_entries = entries(root_tree)
engine_entry = root_entries.get(b'engine')
agents_entry = root_entries.get(b'.agents')
if engine_entry is None or engine_entry[0] != b'40000' or engine_entry[1] != engine_tree:
    raise SystemExit(1)
if agents_entry is None or agents_entry[0] != b'40000' or object_sha('tree', agents_tree) != agents_entry[1]:
    raise SystemExit(1)
skills_entry = entries(agents_tree).get(b'skills')
if skills_entry is None or skills_entry[0] != b'40000' or skills_entry[1] != skills_tree:
    raise SystemExit(1)
PY
}

artifact_check() {
  local version="$1" expected_sha=${2:-} info="$1/BUILD-INFO" sha artifact_format id engine_sha zenoforge_sha engine_tree skills_tree
  local field path name skill_count=0 policy_output
  sha=$(artifact_sha_hint "$version")
  [[ -d "$version" && ! -L "$version" ]] || artifact_die "$sha" 'artifact directory is missing or linked'
  [[ -f "$info" && ! -L "$info" ]] || artifact_die "$sha" 'BUILD-INFO is missing or linked'
  [[ $(artifact_field_count "$info" engine_sha) == 1 && $(artifact_field_count "$info" zenoforge_sha) == 1 ]] \
    || artifact_die "$sha" 'BUILD-INFO must record one engine SHA and one Zenoforge SHA'
  [[ $(artifact_field_count "$info" artifact_format) == 1 && $(artifact_field_count "$info" id) == 1 \
    && $(artifact_field_count "$info" engine_tree) == 1 && $(artifact_field_count "$info" skills_tree) == 1 \
    && $(artifact_field_count "$info" source_commit) == 1 && $(artifact_field_count "$info" source_root_tree) == 1 \
    && $(artifact_field_count "$info" source_agents_tree) == 1 ]] \
    || artifact_die "$sha" 'BUILD-INFO is missing an artifact identity or tree hash'
  artifact_format=$(artifact_info_value "$info" artifact_format)
  id=$(artifact_info_value "$info" id)
  engine_sha=$(artifact_info_value "$info" engine_sha)
  zenoforge_sha=$(artifact_info_value "$info" zenoforge_sha)
  engine_tree=$(artifact_info_value "$info" engine_tree)
  skills_tree=$(artifact_info_value "$info" skills_tree)
  [[ "$engine_sha" =~ ^[0-9a-f]{40}$ ]] || artifact_die "$sha" 'BUILD-INFO engine SHA is not a full lowercase SHA'
  sha="$engine_sha"
  [[ -z "$expected_sha" || "$expected_sha" == "$sha" ]] || artifact_die "$sha" 'artifact SHA differs from the selected SHA'
  [[ "$artifact_format" == engine-release-v1 && "$id" == "$sha" && "$zenoforge_sha" == "$sha" ]] \
    || artifact_die "$sha" 'BUILD-INFO identity fields do not match the selected SHA'
  [[ -n "$expected_sha" || "$(basename -- "$version")" == "$sha" ]] || artifact_die "$sha" 'artifact directory does not match the selected SHA'
  [[ "$engine_tree" =~ ^[0-9a-f]{40}$ && "$skills_tree" =~ ^[0-9a-f]{40}$ ]] \
    || artifact_die "$sha" 'BUILD-INFO tree hashes are invalid'
  while IFS='=' read -r field _; do
    case "$field" in
      artifact_format|id|engine_sha|zenoforge_sha|engine_tree|skills_tree|source_commit|source_root_tree|source_agents_tree) ;;
      *) artifact_die "$sha" "unsupported BUILD-INFO field '$field'" ;;
    esac
  done < "$info"
  verify_artifact_source_binding "$info" "$sha" "$engine_tree" "$skills_tree" \
    >/dev/null 2>&1 || artifact_die "$sha" 'BUILD-INFO source binding does not match the selected SHA'
  while IFS= read -r -d '' path; do
    name=${path##*/}
    case "$name" in
      BUILD-INFO|engine|.agents) ;;
      *) artifact_die "$sha" "unsupported artifact path '$name'" ;;
    esac
  done < <(find "$version" -mindepth 1 -maxdepth 1 -print0)
  while IFS= read -r -d '' path; do
    name=${path##*/}
    [[ "$name" == skills ]] || artifact_die "$sha" "unsupported bundled path '$name'"
  done < <(find "$version/.agents" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
  [[ -d "$version/engine" && ! -L "$version/engine" ]] || artifact_die "$sha" 'engine input directory is missing or linked'
  [[ -d "$version/.agents/skills" && ! -L "$version/.agents" && ! -L "$version/.agents/skills" ]] \
    || artifact_die "$sha" 'bundled engine skills directory is missing or linked'
  [[ -f "$version/$engine_artifact_dir/pin-build.sh" && ! -L "$version/$engine_artifact_dir/pin-build.sh" \
    && -f "$version/$engine_artifact_dir/publish-preflight/run.sh" && ! -L "$version/$engine_artifact_dir/publish-preflight/run.sh" \
    && -f "$version/$engine_artifact_dir/publish-preflight/pin-gates.tsv" && ! -L "$version/$engine_artifact_dir/publish-preflight/pin-gates.tsv" ]] \
    || artifact_die "$sha" 'engine build or pin policy input is missing or linked'
  [[ -f "$version/.agents/skills/implement/SKILL.md" \
    && -f "$version/.agents/skills/code-review/SKILL.md" \
    && -f "$version/.agents/skills/tdd/SKILL.md" ]] || artifact_die "$sha" 'required bundled engine skill is missing'
  while IFS= read -r -d '' path; do
    if [[ "${path##*/}" == LICENSE-mattpocock-skills ]]; then
      [[ -f "$path" && ! -L "$path" ]] || artifact_die "$sha" 'bundled engine skill license is missing or linked'
      continue
    fi
    if [[ ! -L "$path" && -f "$path" ]]; then
      continue
    fi
    [[ -d "$path" && ! -L "$path" && -f "$path/SKILL.md" ]] \
      || artifact_die "$sha" "invalid bundled engine skill '$(basename -- "$path")'"
    skill_count=$((skill_count + 1))
  done < <(find "$version/.agents/skills" -mindepth 1 -maxdepth 1 -print0)
  (( skill_count > 0 )) || artifact_die "$sha" 'bundled engine skills are empty'
  if ! python3 -I -c 'import os,sys
root=os.path.realpath(sys.argv[1])
for base,dirs,files in os.walk(root, followlinks=False):
 for name in dirs+files:
  path=os.path.join(base,name)
  if os.path.islink(path):
   resolved=os.path.realpath(path)
   if os.path.commonpath((root,resolved)) != root or not os.path.exists(path):
    raise SystemExit(1)' "$version" >/dev/null 2>&1; then
    artifact_die "$sha" 'artifact contains a broken or escaping symlink'
  fi
  [[ -z "$(find "$version" ! -type l -perm /222 -print -quit)" ]] || artifact_die "$sha" 'artifact is writable'
  [[ "$(hash_tree "$version/engine" 40 "$(dirname -- "$version")")" == "$engine_tree" ]] || artifact_die "$sha" 'engine tree does not match BUILD-INFO'
  [[ "$(hash_tree "$version/.agents/skills" 40 "$(dirname -- "$version")")" == "$skills_tree" ]] || artifact_die "$sha" 'skills tree does not match BUILD-INFO'
  if ! policy_output=$(bash "$version/$engine_artifact_dir/publish-preflight/run.sh" --validate-policy-internal "$version" 2>&1); then
    artifact_die "$sha" "engine-owned pin policy is invalid: $policy_output"
  fi
  printf 'pin-build: artifact check OK SHA=%s path=%s\n' "$sha" "$version"
}

artifact_build() {
  local engine_repo="$1" engine_sha="$2" out_root="$3" artifact resolved_sha engine_tree skills_tree payload_engine_tree payload_skills_tree source_commit source_root_tree source_agents_tree stage source_path
  [[ "$engine_sha" =~ ^[0-9a-f]{40}$ ]] || artifact_die "$engine_sha" 'expected a full engine SHA'
  [[ -d "$engine_repo" ]] || artifact_die "$engine_sha" "engine repository is missing: $engine_repo"
  resolved_sha=$(git -C "$engine_repo" rev-parse --verify "$engine_sha^{commit}" 2>/dev/null) \
    || artifact_die "$engine_sha" 'selected engine commit is unavailable'
  [[ "$resolved_sha" == "$engine_sha" ]] || artifact_die "$engine_sha" 'selected SHA does not resolve to itself'
  engine_tree=$(git -C "$engine_repo" rev-parse "$engine_sha:engine" 2>/dev/null) \
    || artifact_die "$engine_sha" 'selected commit has no engine tree'
  skills_tree=$(git -C "$engine_repo" rev-parse "$engine_sha:.agents/skills" 2>/dev/null) \
    || artifact_die "$engine_sha" 'selected commit has no bundled engine skills'
  source_commit=$(git -C "$engine_repo" cat-file commit "$engine_sha" | base64 | tr -d '\n') \
    || artifact_die "$engine_sha" 'selected commit metadata is unavailable'
  source_root_tree=$(git -C "$engine_repo" cat-file tree "$engine_sha^{tree}" | base64 | tr -d '\n') \
    || artifact_die "$engine_sha" 'selected root tree metadata is unavailable'
  source_agents_tree=$(git -C "$engine_repo" cat-file tree "$engine_sha:.agents" | base64 | tr -d '\n') \
    || artifact_die "$engine_sha" 'selected skills tree metadata is unavailable'
  for source_path in \
    engine/pin-build.sh \
    engine/publish-preflight/run.sh \
    engine/publish-preflight/pin-gates.tsv \
    .agents/skills/implement/SKILL.md \
    .agents/skills/code-review/SKILL.md \
    .agents/skills/tdd/SKILL.md; do
    if ! git -C "$engine_repo" cat-file -e "$engine_sha:$source_path" 2>/dev/null; then
      if [[ "$source_path" == engine/pin-build.sh || "$source_path" == engine/publish-preflight/run.sh \
        || "$source_path" == engine/publish-preflight/pin-gates.tsv ]]; then
        artifact_die "$engine_sha" 'engine build or pin policy input is missing'
      fi
      artifact_die "$engine_sha" "selected commit is missing required engine input '$source_path'"
    fi
  done
  artifact="$out_root/$engine_sha"
  if [[ -e "$artifact" || -L "$artifact" ]]; then
    artifact_check "$artifact"
    printf 'pin-build: artifact exists SHA=%s path=%s\n' "$engine_sha" "$artifact"
    return 0
  fi
  mkdir -p -- "$out_root" || artifact_die "$engine_sha" "cannot create artifact root: $out_root"
  stage=$(mktemp -d "$out_root/.pin-artifact.XXXXXXXX") || artifact_die "$engine_sha" 'cannot create artifact staging directory'
  if ! git -C "$engine_repo" archive --format=tar "$engine_sha" engine .agents/skills | tar -x -C "$stage"; then
    artifact_die "$engine_sha" 'could not extract engine-owned release inputs'
  fi
  [[ -d "$stage/engine" && -d "$stage/.agents/skills" ]] || artifact_die "$engine_sha" 'selected commit is missing engine-owned release inputs'
  payload_engine_tree=$(hash_tree "$stage/engine" 40 "$out_root") || artifact_die "$engine_sha" 'could not hash engine input tree'
  payload_skills_tree=$(hash_tree "$stage/.agents/skills" 40 "$out_root") || artifact_die "$engine_sha" 'could not hash bundled skill tree'
  [[ "$payload_engine_tree" == "$engine_tree" ]] || artifact_die "$engine_sha" 'engine archive does not match the selected commit'
  [[ "$payload_skills_tree" == "$skills_tree" ]] || artifact_die "$engine_sha" 'skill archive does not match the selected commit'
  {
    printf 'artifact_format=engine-release-v1\n'
    printf 'id=%s\n' "$engine_sha"
    printf 'engine_sha=%s\n' "$engine_sha"
    printf 'zenoforge_sha=%s\n' "$engine_sha"
    printf 'engine_tree=%s\n' "$engine_tree"
    printf 'skills_tree=%s\n' "$skills_tree"
    printf 'source_commit=%s\n' "$source_commit"
    printf 'source_root_tree=%s\n' "$source_root_tree"
    printf 'source_agents_tree=%s\n' "$source_agents_tree"
  } > "$stage/BUILD-INFO"
  [[ -f "$stage/$engine_artifact_dir/pin-build.sh" && ! -L "$stage/$engine_artifact_dir/pin-build.sh" \
    && -f "$stage/$engine_artifact_dir/publish-preflight/run.sh" && ! -L "$stage/$engine_artifact_dir/publish-preflight/run.sh" \
    && -f "$stage/$engine_artifact_dir/publish-preflight/pin-gates.tsv" && ! -L "$stage/$engine_artifact_dir/publish-preflight/pin-gates.tsv" ]] \
    || artifact_die "$engine_sha" 'engine build or pin policy input is missing or linked'
  [[ -f "$stage/.agents/skills/implement/SKILL.md" \
    && -f "$stage/.agents/skills/code-review/SKILL.md" \
    && -f "$stage/.agents/skills/tdd/SKILL.md" ]] || artifact_die "$engine_sha" 'required bundled engine skill is missing'
  chmod -R a-w "$stage"
  mv -T -- "$stage" "$artifact" || artifact_die "$engine_sha" 'could not publish immutable artifact directory'
  printf 'pin-build: built artifact SHA=%s path=%s\n' "$engine_sha" "$artifact"
}

is_engine_artifact() {
  [[ -d "$1" && -f "$1/BUILD-INFO" && -d "$1/engine" && ! -f "$1/PACK-FILES" ]]
}

artifact_check_command() {
  local version="$1" sha
  sha=$(artifact_sha_hint "$version")
  [[ -f "$version/$engine_artifact_dir/pin-build.sh" && ! -L "$version/$engine_artifact_dir/pin-build.sh" ]] \
    || artifact_die "$sha" 'artifact pin-build command is missing or linked'
  exec bash "$version/$engine_artifact_dir/pin-build.sh" --artifact-check-internal "$version"
}

artifact_preflight_command() {
  local version="$1" sha
  sha=$(artifact_sha_hint "$version")
  [[ -f "$version/$engine_artifact_dir/publish-preflight/run.sh" && ! -L "$version/$engine_artifact_dir/publish-preflight/run.sh" ]] \
    || artifact_die "$sha" 'artifact preflight command is missing or linked'
  exec bash "$version/$engine_artifact_dir/publish-preflight/run.sh" --artifact-internal "$version"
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

check_built_engine_sources() {
  python3 -I - "$1" <<'PY'
import os, re, sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
source_command = re.compile(r'''(?:^\s*|[;&|]\s*(?:then\s+)?)(?:source|\.)\s+["']\$here/([^"']+)["']''')
here_assignment = re.compile(r'^\s*here\s*=')

def here_base(script, lines, line_index):
    assignment = next((line for line in reversed(lines[:line_index])
                       if not line.lstrip().startswith('#') and here_assignment.match(line)), '')
    if not assignment:
        return script.parent
    if re.search(r'\$(?:ZF_)?ENGINE_DIR\b', assignment):
        return root
    if 'dirname' not in assignment or not ('BASH_SOURCE' in assignment or '$0' in assignment):
        return script.parent
    levels = assignment.split('dirname', 1)[1].split('&&', 1)[0].count('/..')
    base = script.parent
    for _ in range(levels):
        base = base.parent
    return base

for script in sorted(root.rglob('*')):
    if '.test.' in script.name or not script.is_file():
        continue
    if script.suffix != '.sh':
        with script.open(encoding='utf-8', errors='replace') as source_file:
            shebang = source_file.readline()
        if not shebang.startswith('#!') or not re.search(r'\b(?:bash|sh|dash|zsh)\b', shebang):
            continue
    lines = script.read_text(encoding='utf-8', errors='replace').splitlines()
    for line_index, line in enumerate(lines):
        if line.lstrip().startswith('#'):
            continue
        for match in source_command.finditer(line):
            target = (here_base(script, lines, line_index) / match.group(1)).resolve()
            try:
                target.relative_to(root)
                target_name = Path('engine') / target.relative_to(root)
                exists = target.is_file()
            except ValueError:
                target_name = Path('engine') / os.path.relpath(target, root)
                exists = False
            if not exists:
                script_name = Path('engine') / script.relative_to(root)
                print(f'pin-build: {script_name} sources {target_name}, missing from built engine; land the engine change first or ship the file in the pack', file=sys.stderr)
                raise SystemExit(1)
PY
}

sibling_links() {
  local stage=$1 repo n
  repo=${ZF_SIBLING_REPO:-$(dirname -- "$2")/checkout}
  [[ -d "$repo/scripts" ]] || die "sibling links: no target checkout at '$repo' (set ZF_SIBLING_REPO)"
  mkdir -p "$stage/scripts"
  ln -sfn ../engine "$stage/scripts/agent"
  for n in "$repo"/scripts/* "$repo"/scripts/.[!.]*; do
    [[ -e $n ]] || continue; n=${n##*/}
    [[ $n == agent || -e $stage/$n || -L $stage/$n ]] || ln -s "$repo/scripts/$n" "$stage/$n"
    [[ -e $stage/scripts/$n || -L $stage/scripts/$n ]] || ln -s "$repo/scripts/$n" "$stage/scripts/$n"
  done
  for n in "$repo"/* "$repo"/.[!.]*; do
    [[ -e $n ]] || continue; n=${n##*/}
    [[ $n == scripts || $n == .git ]] && continue
    [[ -e $stage/$n || -L $stage/$n ]] || ln -s "$repo/$n" "$stage/$n"
    [[ -e $2/$n || -L $2/$n ]] || ln -s "$repo/$n" "$2/$n"
  done
  return 0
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
  mkdir -p -- "$out_root"
  pack12=$(hash_tree "$pack_root" 12 "$out_root")
  review_skill=$(review_name "$skills_root") || exit 1
  review12=$(hash_tree "$skills_root/$review_skill" 12 "$out_root")
  advisor12=$(hash_tree "$skills_root/web-advisor-provider" 12 "$out_root")
  id="${engine_sha:0:12}-${pack12:0:12}-${review12:0:12}-${advisor12:0:12}"
  version="$out_root/$id"
  engine_root="$version/engine"
  if [[ -e "$version" ]]; then
    [[ -x "$engine_root/engine-sync.sh" && ( ! -f "$snapshot/build/engine.env.flip" || -f "$engine_root/deploy.env" ) ]] \
      || die "existing version is incomplete: $version"
    check_built_engine_sources "$engine_root" || return 1
    printf 'pin-build: %s exists\n' "$version"
    return 0
  fi
  stage=$(mktemp -d "$out_root/.pin-build.XXXXXXXX")
  git -C "$engine_repo" archive "$engine_sha" engine/ | tar -x -C "$stage"
  [[ -d "$stage/engine" ]] || die "engine tree is missing at $engine_sha"
  copy_pack "$pack_root" "$stage"
  [[ ! -f "$snapshot/build/engine.env.flip" ]] || deploy_env "$stage/engine" "$snapshot/build"
  if ! check_built_engine_sources "$stage/engine"; then
    chmod -R u+w -- "$stage" 2>/dev/null || :
    rm -rf -- "$stage" || :
    return 1
  fi
  git -C "$engine_repo" archive "$engine_sha" .agents/skills 2>/dev/null | tar -x -C "$stage" || :
  mkdir -p "$stage/.agents/skills"
  cp -a "$skills_root/$review_skill" "$stage/.agents/skills/"
  cp -a "$skills_root/web-advisor-provider" "$stage/.agents/skills/"
  git -C "$engine_repo" archive "$engine_sha" .agents/matt-skills.manifest.json 2>/dev/null | tar -x -C "$stage" || :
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
  sibling_links "$stage" "$out_root"
  chmod -R a-w "$stage"
  mv -- "$stage" "$version"
  printf 'pin-build: built %s\n' "$version"
}

check() {
  local version="$1" id row orig built source place ext
  local engine_root="$version/engine"
  [[ -d "$version/engine" && -f "$version/BUILD-INFO" && -f "$version/PACK-FILES" ]] \
    || die "not an engine version directory: $version"
  check_built_engine_sources "$engine_root" || return 1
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
  local version="$1" agent_home live_engine live_version target_config_output target_config_warning unit_environment_file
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
    target_config_warning=$(grep '^Warning: ' <<<"$target_config_output" || true)
    if [[ -n "$target_config_warning" ]]; then
      printf '%s\n' "$target_config_warning" >&2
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
  local snapshot="$1" home="$2" engine=${ZF_BUILD_ENGINE:-} engine_repo=${ZF_LOCAL_CLONE:-} out version live
  local hotfix_lock_fd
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
  exec {hotfix_lock_fd}>"$home/engine-versions/.hotfix.lock"
  flock -x "$hotfix_lock_fd"
  if ! ZF_ENGINE_LIVE_LINK="$home/engine-live" ZF_HOTFIX_LOCK_HELD=1 \
    bash "$here/bin/zf-live-hotfix" reapply-to "$version/engine"; then
    chmod -R u+w -- "$version" 2>/dev/null || :
    if ! rm -rf -- "$version"; then
      printf 'pin-build: could not remove candidate after hotfix refusal: %s\n' "$version" >&2
    fi
    flock -u "$hotfix_lock_fd" || :
    exec {hotfix_lock_fd}<&-
    return 1
  fi
  ln -sfn "engine-versions/$(basename -- "$version")/engine" "$home/.engine-live.$$"
  mv -Tf -- "$home/.engine-live.$$" "$home/engine-live"
  flock -u "$hotfix_lock_fd"
  exec {hotfix_lock_fd}<&-
  rm -f -- "$home/engine-versions/.lag-since"
  printf 'engine-sync: converged engine-live %s -> %s\n' "$(basename -- "$(dirname -- "$live")")" "$(basename -- "$version")"
  if ! bash "$engine_repo/tools/sync-downstream-skills.sh" --release-dir "$home/engine-live/.." >/dev/null 2>&1; then
    printf 'engine-sync: warning: downstream skill sync failed after pin flip\n' >&2
  fi
}

case "${1:-}" in
  --artifact-build)
    [[ $# == 5 && "$4" == --out && -n "$2" && -n "$3" && -n "$5" ]] \
      || artifact_die "${3:-unknown}" 'usage: --artifact-build <engine-repository> <full-engine-sha> --out <artifact-root>'
    artifact_build "$2" "$3" "$5"
    ;;
  --artifact-check)
    [[ $# == 2 ]] || artifact_die unknown 'usage: --artifact-check <artifact-dir>'
    artifact_check_command "$2"
    ;;
  --artifact-check-internal)
    [[ $# -ge 2 && $# -le 3 ]] || artifact_die unknown 'usage: --artifact-check-internal <artifact-dir> [selected-sha]'
    artifact_check "$2" "${3:-}"
    ;;
  --artifact-preflight)
    [[ $# == 2 ]] || artifact_die unknown 'usage: --artifact-preflight <artifact-dir>'
    artifact_preflight_command "$2"
    ;;
  --build)
    [[ $# -ge 5 && "$4" == --out && -n "$5" ]] || die 'usage: --build <engine-sha> <product-sha> --out <versions-root>'
    build "$2" "$3" "$5"
    ;;
  --check)
    [[ $# == 2 ]] || die 'usage: --check <version-dir>'
    if is_engine_artifact "$2"; then artifact_check_command "$2"; else check "$2"; fi
    ;;
  --preflight)
    [[ $# -ge 2 && $# -le 3 ]] || die 'usage: --preflight <version-dir> [intended-change-list]'
    if is_engine_artifact "$2"; then
      [[ $# == 2 ]] || artifact_die "$(artifact_sha_hint "$2")" 'engine release preflight does not accept an intended-change list'
      artifact_preflight_command "$2"
    else
      preflight "$2"
    fi
    ;;
  --converge)
    [[ $# == 3 ]] || die 'usage: --converge <pin-snapshot> <agent-home>'
    converge "$2" "$3"
    ;;
  *)
    die 'usage: --artifact-build <engine-repository> <full-engine-sha> --out <artifact-root> | --artifact-check <artifact-dir> | --artifact-preflight <artifact-dir> | --build <engine-sha> <product-sha> --out <versions-root> | --check <version-dir> | --preflight <version-dir> [intended-change-list] | --converge <pin-snapshot> <agent-home>'
    ;;
esac
