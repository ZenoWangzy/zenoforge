#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == sync || "${1:-}" == check ]]; then
  exec "$(dirname -- "${BASH_SOURCE[0]}")/sync-downstream-skills-files.sh" "$@"
fi

script_dir="$(cd -L "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -L)"
release_dir="$(cd -L "$script_dir/.." && pwd -L)"
overlay_dir="${ZF_SKILL_OVERLAY_DIR:-}"
while (( $# )); do
  case "$1" in
    --release-dir)
      (( $# >= 2 )) || { echo 'usage: sync-downstream-skills.sh [--release-dir DIR] [--overlay-dir DIR]' >&2; exit 2; }
      release_dir="$2"
      shift 2
      ;;
    --overlay-dir)
      (( $# >= 2 )) || { echo 'usage: sync-downstream-skills.sh [--release-dir DIR] [--overlay-dir DIR]' >&2; exit 2; }
      overlay_dir="$2"
      shift 2
      ;;
    *)
      echo 'usage: sync-downstream-skills.sh [--release-dir DIR] [--overlay-dir DIR]' >&2
      exit 2
      ;;
  esac
done

[[ -d "$release_dir" ]] || { echo 'sync-downstream-skills: release directory is unavailable' >&2; exit 1; }
[[ -d "$release_dir/.agents/skills" && -f "$release_dir/.agents/matt-skills.manifest.json" ]] || { echo 'sync-downstream-skills: Matt skill source or pin manifest is missing' >&2; exit 1; }
[[ -d "$release_dir/engine/vendor/pstack/skills" && -f "$release_dir/engine/vendor/pstack/UPSTREAM" && -f "$release_dir/engine/vendor/pstack/plugin.json" ]] || { echo 'sync-downstream-skills: pstack source or pin metadata is missing' >&2; exit 1; }
[[ -f "$release_dir/engine/vendor/ub-mode/SKILL.md" ]] || { echo 'sync-downstream-skills: ub-mode source is missing' >&2; exit 1; }
[[ -z "$overlay_dir" || -d "$overlay_dir" ]] || { echo 'sync-downstream-skills: overlay directory is unavailable' >&2; exit 1; }
jq -e '(.commit | type == "string") and (.files | type == "array") and ([.files[] | select(endswith("/SKILL.md"))] | length > 0)' "$release_dir/.agents/matt-skills.manifest.json" >/dev/null || { echo 'sync-downstream-skills: Matt skill pin manifest is invalid' >&2; exit 1; }

matt_pin="$(jq -r '.commit' "$release_dir/.agents/matt-skills.manifest.json")"
pstack_pin="$(sed -n 's/^sha: *//p' "$release_dir/engine/vendor/pstack/UPSTREAM" | head -n 1)"
[[ "$matt_pin" =~ ^[[:xdigit:]]{40}$ && "$pstack_pin" =~ ^[[:xdigit:]]{40}$ ]] || { echo 'sync-downstream-skills: skill pins must be full commit SHAs' >&2; exit 1; }

claude_home="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
codex_home="${CODEX_HOME:-$HOME/.codex}"
data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
marketplace="$data_home/zenoforge/claude-marketplace"
plugins="$marketplace/plugins"
command -v claude >/dev/null 2>&1 || { echo 'sync-downstream-skills: claude CLI is required to refresh the local marketplace' >&2; exit 1; }

mkdir -p "$claude_home/skills" "$codex_home/skills" "$marketplace/.claude-plugin" "$plugins"
cleanup_stale_stages() {
  local stage name pid
  for stage in "$plugins"/.matt-skills.* "$plugins"/.pstack.*; do
    [[ -d "$stage" ]] || continue
    name="${stage##*/}"
    pid="${name#.matt-skills.}"
    pid="${pid#.pstack.}"
    pid="${pid%%.*}"
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    kill -0 "$pid" 2>/dev/null && continue
    rm -r "$stage"
  done
}
cleanup_stale_stages
seen_names=$'\n'
link_skill() {
  local name="$1" source="$2" destination
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "sync-downstream-skills: unsupported skill name: $name" >&2; return 1; }
  case "$seen_names" in
    *$'\n'"$name"$'\n'*) return 0 ;;
  esac
  seen_names+="$name"$'\n'
  for destination in "$claude_home/skills/$name" "$codex_home/skills/$name"; do
    [[ -e "$destination" || -L "$destination" ]] && continue
    ln -s "$source" "$destination" 2>/dev/null || [[ -e "$destination" || -L "$destination" ]]
  done
}

link_skill_root() {
  local root="$1" skill_file source name
  for skill_file in "$root"/*/SKILL.md; do
    [[ -f "$skill_file" ]] || continue
    source="${skill_file%/SKILL.md}"
    name="${source##*/}"
    link_skill "$name" "$source"
  done
}

link_skill_root "$release_dir/.agents/skills"
link_skill_root "$release_dir/engine/vendor/pstack/skills"
link_skill ub-mode "$release_dir/engine/vendor/ub-mode"
prune_stale_links() {
  local skills_dir="$1" destination target
  for destination in "$skills_dir"/*; do
    [[ -L "$destination" ]] || continue
    target="$(readlink "$destination")"
    case "$target" in
      "$release_dir/.agents/skills/"*|"$release_dir/engine/vendor/pstack/skills/"*|"$release_dir/engine/vendor/ub-mode")
        [[ -f "$destination/SKILL.md" ]] || rm "$destination"
        ;;
    esac
  done
}
prune_stale_links "$claude_home/skills"
prune_stale_links "$codex_home/skills"

patch_frontmatter() {
  local skill_file="$1" overlay_file="$2"
  python3 - "$skill_file" "$overlay_file" <<'PY'
import json
import re
import sys
from pathlib import Path

skill_path = Path(sys.argv[1])
overlay_path = Path(sys.argv[2])
patch = json.loads(overlay_path.read_text(encoding="utf-8"))
if not isinstance(patch, dict):
    raise SystemExit("frontmatter overlay must be a JSON object")
if any(not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]*", key) for key in patch):
    raise SystemExit("frontmatter overlay keys must be top-level names")

original = skill_path.read_text(encoding="utf-8")
if original.startswith("---\n"):
    marker = original.find("\n---\n", 4)
    if marker < 0:
        raise SystemExit("skill frontmatter has no closing delimiter")
    fields = original[4:marker].splitlines()
    body = original[marker + 5:]
else:
    fields = []
    body = original

for key, value in patch.items():
    field = f"{key}: {json.dumps(value, ensure_ascii=False, separators=(',', ':'))}"
    pattern = re.compile(rf"^{re.escape(key)}\s*:")
    for index, line in enumerate(fields):
        if pattern.match(line):
            fields[index] = field
            break
    else:
        fields.append(field)

skill_path.write_text("---\n" + "\n".join(fields) + "\n---\n" + body, encoding="utf-8")
PY
}

apply_overlay() {
  local plugin="$1" skill="$2" skill_file="$3" overlay_file
  [[ -n "$overlay_dir" ]] || return 0
  overlay_file="$overlay_dir/$plugin/$skill.json"
  [[ -f "$overlay_file" ]] || return 0
  patch_frontmatter "$skill_file" "$overlay_file"
}

apply_agent_model_overrides() {
  local override_file
  [[ -n "$overlay_dir" ]] || return 0
  override_file="$overlay_dir/pstack/agent-models.json"
  [[ -f "$override_file" ]] || return 0
  "$script_dir/sync-downstream-skills-files.sh" apply-agent-model-overrides "$stage_pstack/agents" "$override_file"
}

stage_matt=""
stage_pstack=""
cleanup() {
  [[ -z "$stage_matt" || ( ! -e "$stage_matt" && ! -L "$stage_matt" ) ]] || rm -r "$stage_matt"
  [[ -z "$stage_pstack" || ( ! -e "$stage_pstack" && ! -L "$stage_pstack" ) ]] || rm -r "$stage_pstack"
}
trap cleanup EXIT

replace_plugin() {
  local stage="$1" target="$2"
  if [[ -d "$target" && ! -L "$target" ]] && diff -qr "$stage" "$target" >/dev/null; then
    rm -r "$stage"
    return 0
  fi
  [[ ! -d "$target" || -L "$target" ]] || chmod -R u+w "$target"
  if [[ -e "$target" || -L "$target" ]]; then rm -r "$target"; fi
  mv "$stage" "$target"
}

stage_matt="$(mktemp -d "$plugins/.matt-skills.$$.XXXXXX")"
mkdir -p "$stage_matt/.claude-plugin" "$stage_matt/skills"
while IFS= read -r skill; do
  [[ -n "$skill" ]] || continue
  [[ "$skill" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "sync-downstream-skills: unsupported Matt skill name: $skill" >&2; exit 1; }
  source="$release_dir/.agents/skills/$skill"
  [[ -f "$source/SKILL.md" ]] || { echo "sync-downstream-skills: manifest skill is missing: $skill" >&2; exit 1; }
  cp -RL "$source" "$stage_matt/skills/$skill"
  apply_overlay matt-skills "$skill" "$stage_matt/skills/$skill/SKILL.md"
done < <(jq -r '.files[] | select(endswith("/SKILL.md")) | split("/")[0]' "$release_dir/.agents/matt-skills.manifest.json" | LC_ALL=C sort -u)
if [[ -f "$release_dir/.agents/skills/LICENSE-mattpocock-skills" ]]; then
  cp -a "$release_dir/.agents/skills/LICENSE-mattpocock-skills" "$stage_matt/LICENSE"
fi
jq -n --arg version "$matt_pin" '{name:"matt-skills",version:$version,description:"Matt Pocock skills pinned by the live engine release"}' > "$stage_matt/.claude-plugin/plugin.json"
replace_plugin "$stage_matt" "$plugins/matt-skills"
stage_matt=""

stage_pstack="$(mktemp -d "$plugins/.pstack.$$.XXXXXX")"
cp -RL "$release_dir/engine/vendor/pstack/." "$stage_pstack/"
apply_agent_model_overrides
while IFS= read -r skill_file; do
  [[ -f "$skill_file" ]] || continue
  skill="${skill_file%/SKILL.md}"
  skill="${skill##*/}"
  apply_overlay pstack "$skill" "$stage_pstack/skills/$skill/SKILL.md"
done < <(printf '%s\n' "$release_dir/engine/vendor/pstack/skills"/*/SKILL.md)
mkdir -p "$stage_pstack/.claude-plugin"
jq --arg version "$pstack_pin" '{name:"pstack",version:$version,description:.description,author:.author,homepage:.homepage,repository:.repository,license:.license,keywords:.keywords} | with_entries(select(.value != null))' \
  "$release_dir/engine/vendor/pstack/plugin.json" > "$stage_pstack/.claude-plugin/plugin.json"
replace_plugin "$stage_pstack" "$plugins/pstack"
stage_pstack=""

jq -n --arg matt_version "$matt_pin" --arg pstack_version "$pstack_pin" '{
  name:"zenoforge-shared",
  description:"Shared skills from the live engine release",
  owner:{name:"Zenoforge"},
  plugins:[
    {name:"matt-skills",version:$matt_version,source:"./plugins/matt-skills"},
    {name:"pstack",version:$pstack_version,source:"./plugins/pstack"}
  ]
}' > "$marketplace/.claude-plugin/marketplace.json.tmp"
if ! cmp -s "$marketplace/.claude-plugin/marketplace.json.tmp" "$marketplace/.claude-plugin/marketplace.json"; then
  mv "$marketplace/.claude-plugin/marketplace.json.tmp" "$marketplace/.claude-plugin/marketplace.json"
else
  rm "$marketplace/.claude-plugin/marketplace.json.tmp"
fi

claude plugin marketplace add "$marketplace" --scope user >/dev/null
claude plugin marketplace update zenoforge-shared >/dev/null
installed_plugins="$(claude plugin list --json)"
jq -e 'type == "array"' <<< "$installed_plugins" >/dev/null || { echo 'sync-downstream-skills: Claude plugin list was not a JSON array' >&2; exit 1; }
for plugin in matt-skills pstack; do
  plugin_id="$plugin@zenoforge-shared"
  if jq -e --arg id "$plugin_id" 'any(.[]; .id == $id)' <<< "$installed_plugins" >/dev/null; then
    claude plugin update "$plugin_id" >/dev/null
  fi
done
installed_plugins="$(claude plugin list --json)"
jq -e 'type == "array"' <<< "$installed_plugins" >/dev/null || { echo 'sync-downstream-skills: Claude plugin list was not a JSON array after refresh' >&2; exit 1; }
stale_pstack_plugins="$(jq -r --arg pin "$pstack_pin" '
  .[]
  | select((.id | type) == "string" and (.id | startswith("pstack@")))
  | select(has("version") and ((.version | type) != "string" or .version != $pin))
  | [.id, (if (.version | type) == "string" then .version else "(invalid)" end)]
  | @tsv
' <<< "$installed_plugins")"
if [[ -n "$stale_pstack_plugins" ]]; then
  while IFS=$'\t' read -r plugin_id installed_version; do
    printf 'sync-downstream-skills: installed pstack plugin %s has version %s; expected pin %s\n' \
      "$plugin_id" "$installed_version" "$pstack_pin" >&2
  done <<< "$stale_pstack_plugins"
  exit 1
fi
printf 'sync-downstream-skills: linked shared skills and refreshed Matt skills and pstack at %s\n' "$release_dir"
