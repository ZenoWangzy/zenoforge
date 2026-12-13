#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s sync|check <consumer-checkout>\n' "${0##*/}" >&2
  exit 2
}

fail() {
  printf 'sync-downstream-skills: %s\n' "$*" >&2
  exit 2
}

if [[ "${1:-}" == apply-agent-model-overrides ]]; then
  [[ $# == 3 ]] || { printf 'Usage: %s apply-agent-model-overrides <agents-dir> <override-map>\n' "${0##*/}" >&2; exit 2; }
  agents_dir=$2
  override_file=$3
  [[ -d "$agents_dir" && ! -L "$agents_dir" ]] || fail "pstack agents directory not found: $agents_dir"
  [[ -f "$override_file" && ! -L "$override_file" ]] || fail "pstack agent model override map not found: $override_file"
  python3 - "$agents_dir" "$override_file" <<'PY'
import json
import re
import sys
from pathlib import Path

agents_dir = Path(sys.argv[1])
overrides = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
if not isinstance(overrides, dict):
    raise SystemExit("pstack agent model overrides must be a JSON object")

for name, model in overrides.items():
    if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name):
        raise SystemExit("pstack agent model override names must be agent file names without .md")
    if not isinstance(model, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._/-]*", model):
        raise SystemExit(f"invalid model for pstack agent {name}")
    agent_file = agents_dir / f"{name}.md"
    if not agent_file.is_file() or agent_file.is_symlink():
        raise SystemExit(f"pstack agent model override target is missing: {name}.md")
    original = agent_file.read_text(encoding="utf-8")
    if not original.startswith("---\n"):
        raise SystemExit(f"pstack agent has no frontmatter: {name}.md")
    marker = original.find("\n---\n", 4)
    if marker < 0:
        raise SystemExit(f"pstack agent frontmatter has no closing delimiter: {name}.md")
    fields = original[4:marker].splitlines()
    for index, line in enumerate(fields):
        if re.match(r"^model\s*:", line):
            fields[index] = f"model: {model}"
            break
    else:
        fields.append(f"model: {model}")
    agent_file.write_text("---\n" + "\n".join(fields) + "\n---\n" + original[marker + 5:], encoding="utf-8")
PY
  exit 0
fi

[[ $# == 2 ]] || usage
mode=$1
target=$2
case "$mode" in
  sync|check) ;;
  *) usage ;;
esac

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
manifest="$repo_root/.agents/matt-skills.manifest.json"
skills_root="$repo_root/.agents/skills"
[[ -f "$manifest" && ! -L "$manifest" ]] || fail "skills manifest not found: $manifest"
[[ -d "$skills_root" && ! -L "$skills_root" ]] || fail "pinned skills directory not found: $skills_root"
jq -e '
  (.files | type == "array" and length > 0) and
  (.files | length == (unique | length)) and
  all(.files[];
    type == "string" and length > 0 and
    (startswith("/") | not) and
    (contains("\n") | not) and
    (contains("\r") | not) and
    (split("/") | all(.[]; . != "" and . != "." and . != ".."))
  )
' "$manifest" >/dev/null || fail "invalid skills manifest: $manifest"

[[ -d "$target" ]] || fail "consumer checkout directory not found: $target"
target="$(cd -- "$target" && pwd -P)"
git_root="$(git -C "$target" rev-parse --show-toplevel 2>/dev/null)" || fail "not a Git checkout: $target"
git_root="$(cd -- "$git_root" && pwd -P)"
[[ "$git_root" == "$target" ]] || fail "consumer path must be the checkout root: $target"
[[ "$target" != "$repo_root" ]] || fail 'consumer checkout must differ from the pinned source checkout'

for directory in "$target/.agents" "$target/.agents/skills"; do
  [[ ! -L "$directory" ]] || fail "refusing symlink destination directory: $directory"
  [[ ! -e "$directory" || -d "$directory" ]] || fail "destination is not a directory: $directory"
done
if [[ "$mode" == sync ]]; then
  [[ -d "$target/.agents" ]] || mkdir "$target/.agents"
  [[ -d "$target/.agents/skills" ]] || mkdir "$target/.agents/skills"
fi

while IFS= read -r path; do
  source_file="$skills_root/$path"
  [[ -f "$source_file" && ! -L "$source_file" ]] || fail "pinned source file not found: $path"
done < <(jq -r '.files[]' "$manifest")

destination_path() {
  local path=$1 parent="$target/.agents/skills" count i destination
  local -a parts
  IFS='/' read -r -a parts <<< "$path"
  count=${#parts[@]}
  for ((i = 0; i < count - 1; i++)); do
    parent="$parent/${parts[i]}"
    [[ ! -L "$parent" ]] || fail "refusing symlink destination directory: $parent"
    [[ ! -e "$parent" || -d "$parent" ]] || fail "destination is not a directory: $parent"
    if [[ "$mode" == sync && ! -d "$parent" ]]; then
      mkdir "$parent"
    fi
  done
  destination="$parent/${parts[count - 1]}"
  [[ ! -L "$destination" ]] || fail "refusing symlink destination file: $path"
  [[ ! -e "$destination" || -f "$destination" ]] || fail "destination is not a regular file: $path"
  printf '%s\n' "$destination"
}

pending_tmp=''
cleanup() {
  if [[ -n "$pending_tmp" && -e "$pending_tmp" ]]; then
    rm "$pending_tmp" || :
  fi
}
trap cleanup EXIT

file_count=0
updated_count=0
drift_count=0
while IFS= read -r path; do
  destination="$(destination_path "$path")"
  source_file="$skills_root/$path"
  file_count=$((file_count + 1))
  if [[ "$mode" == check ]]; then
    if [[ ! -f "$destination" ]]; then
      printf 'drift: missing %s\n' "$path"
      drift_count=$((drift_count + 1))
    elif ! cmp -s "$source_file" "$destination"; then
      printf 'drift: modified %s\n' "$path"
      drift_count=$((drift_count + 1))
    fi
    continue
  fi
  if [[ -f "$destination" ]] && cmp -s "$source_file" "$destination"; then
    continue
  fi
  pending_tmp="$(mktemp "$(dirname -- "$destination")/.sync-downstream-skills.XXXXXX")"
  cp -p "$source_file" "$pending_tmp"
  mv -f "$pending_tmp" "$destination"
  pending_tmp=''
  updated_count=$((updated_count + 1))
done < <(jq -r '.files[]' "$manifest")

if [[ "$mode" == check ]]; then
  if ((drift_count > 0)); then
    printf 'sync-downstream-skills: %d of %d pinned files drifted\n' "$drift_count" "$file_count"
    exit 1
  fi
  printf 'sync-downstream-skills: %d pinned files in sync\n' "$file_count"
else
  printf 'sync-downstream-skills: updated %d of %d pinned files\n' "$updated_count" "$file_count"
fi
