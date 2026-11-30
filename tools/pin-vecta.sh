#!/usr/bin/env bash
# Prepare a Vecta engine pin in an isolated worktree and run the publish preflight
# before choosing or entering a delivery lane.
set -euo pipefail
export ZF_GH_NO_CACHE=1

usage() {
  echo "usage: $0 <engine-sha> <vecta-checkout> [--land|--engine-pin]" >&2
}

land=0
engine_pin=0
args=()
for arg in "$@"; do
  case "$arg" in
    --land) land=1 ;;
    --engine-pin) engine_pin=1 ;;
    *) args+=("$arg") ;;
  esac
done
if ((${#args[@]} != 2 || land + engine_pin > 1)); then usage; exit 2; fi

requested_engine_sha=${args[0]}
target_input=${args[1]}
[[ -d "$target_input" ]] || { echo "pin-vecta: Vecta checkout not found: $target_input" >&2; exit 2; }
target=$(cd -- "$target_input" && pwd -P)
repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
engine_repo=${ZF_LOCAL_CLONE:-$repo_root}
engine_repo=$(git -C "$engine_repo" rev-parse --show-toplevel 2>/dev/null) \
  || { echo "pin-vecta: engine checkout is not a git repository: ${ZF_LOCAL_CLONE:-$repo_root}" >&2; exit 2; }

if [[ "$requested_engine_sha" =~ ^[0-9a-f]{40}$ ]]; then
  engine_sha=$requested_engine_sha
elif [[ "$requested_engine_sha" =~ ^[0-9a-f]{7,39}$ ]]; then
  engine_sha=$(git -C "$engine_repo" rev-parse --verify -q "$requested_engine_sha^{commit}") \
    || { echo "pin-vecta: short engine SHA is not available in $engine_repo; pass a full SHA" >&2; exit 2; }
else
  echo 'pin-vecta: engine SHA must be a full SHA or a 7–39 digit prefix' >&2
  exit 2
fi

command -v jq >/dev/null || { echo 'pin-vecta: jq is required' >&2; exit 2; }
gh_bin=${GH:-gh}
command -v -- "$gh_bin" >/dev/null || { echo 'pin-vecta: gh is required to read zenoforge main CI runs' >&2; exit 2; }
command -v systemd-run >/dev/null || { echo 'pin-vecta: systemd-run is required for bounded engine commands' >&2; exit 2; }
command -v timeout >/dev/null || { echo 'pin-vecta: timeout is required for bounded engine commands' >&2; exit 2; }
command -v mktemp >/dev/null || { echo 'pin-vecta: mktemp is required for a fresh output directory' >&2; exit 2; }

main_ci_runs=$("$gh_bin" api --paginate --slurp \
  "repos/ZenoWangzy/zenoforge/actions/runs?head_sha=$engine_sha&branch=main&per_page=100") \
  || { echo "pin-vecta: refusing pin: could not read zenoforge main CI runs for $engine_sha" >&2; exit 1; }
if ! jq -e 'type == "array" and length > 0 and all(.[];
    type == "object" and (.workflow_runs | type == "array") and all(.workflow_runs[];
      type == "object" and (.name | type == "string") and (.head_sha | type == "string")
      and has("head_branch") and (.head_branch == null or (.head_branch | type == "string"))
      and (.status | type == "string") and has("conclusion")
      and (.conclusion == null or (.conclusion | type == "string"))))' \
    <<<"$main_ci_runs" >/dev/null 2>&1; then
  echo "pin-vecta: refusing pin: could not read zenoforge main CI runs for $engine_sha as valid JSON" >&2
  exit 1
fi

# Founder ruling zenoforge-pin-does-not-wait-ci-2026-11-05: a completed red engine-tests or cli-tests
# run never blocks the pin. The incident is filed by bell's zf_main_ci_scan (engine/mac-autopilot/zf-main-ci.sh),
# not here; this only logs one PIN-ON-RED line per red workflow.
red_runs=$(jq -r --arg sha "$engine_sha" '[.[] | .workflow_runs[]
  | select(.head_sha == $sha and .head_branch == "main" and .status == "completed" and .conclusion == "failure"
      and (.name == "engine-tests" or .name == "cli-tests"))]
  | group_by(.name)[] | max_by(.run_number // 0) | [.name, (.html_url // "unknown")] | @tsv' <<<"$main_ci_runs") \
  || { echo "pin-vecta: refusing pin: could not inspect zenoforge main CI runs for $engine_sha" >&2; exit 1; }
while IFS=$'\t' read -r red_workflow red_url; do
  [[ -n "$red_workflow" ]] || continue
  printf 'PIN-ON-RED sha=%s workflow=%s run=%s incident=zf_main_ci_scan\n' "$engine_sha" "$red_workflow" "$red_url"
done <<<"$red_runs"

git -C "$target" rev-parse --show-toplevel >/dev/null 2>&1 \
  || { echo "pin-vecta: not a git checkout: $target" >&2; exit 2; }
[[ -z "$(git -C "$target" status --porcelain)" ]] \
  || { echo "pin-vecta: source checkout has changes; commit or clear them before preparing a fresh worktree" >&2; exit 2; }

build_rel=.zenoforge/build.json
git -C "$target" fetch --no-tags origin +refs/heads/main:refs/remotes/origin/main
origin_main=$(git -C "$target" rev-parse --verify refs/remotes/origin/main^{commit}) \
  || { echo 'pin-vecta: origin/main is unavailable' >&2; exit 2; }
source_head=$(git -C "$target" rev-parse --verify HEAD^{commit})
source_branch=$(git -C "$target" symbolic-ref --quiet --short HEAD || true)
start_head=$source_head
if [[ "$source_branch" == main ]] && git -C "$target" merge-base --is-ancestor "$source_head" "$origin_main"; then
  start_head=$origin_main
fi
merge_base=$(git -C "$target" merge-base "$origin_main" "$start_head") \
  || { echo 'pin-vecta: source branch and origin/main have no merge base' >&2; exit 2; }

base_config=$(git -C "$target" show "$start_head:$build_rel") \
  || { echo "pin-vecta: $build_rel is absent at $start_head" >&2; exit 2; }
hook=$(jq -er '.hook | select(type == "string" and length > 0)' <<<"$base_config") \
  || { echo "pin-vecta: $build_rel has no build hook" >&2; exit 2; }
agent_home=${AGENT_HOME:-${ZF_HOME:-$HOME/.vecta-agent}}
old_engine_sha=$(printf '%s' "$base_config" | AGENT_HOME="$agent_home" bash "$repo_root/engine/engine-pin.sh" desired) \
  || { echo 'pin-vecta: current engine pin is unavailable' >&2; exit 2; }
overrides_rel="$(dirname -- "$hook")/overrides.tsv"
if [[ "$old_engine_sha" == "$engine_sha" ]]; then
  echo "pin-vecta: engine pin state already pins $engine_sha" >&2
  exit 1
fi

live_engine_sync=${ZF_ENGINE_SYNC:-$agent_home/engine-live/engine-sync.sh}
if [[ "$live_engine_sync" != */* ]]; then
  live_engine_sync=$(command -v -- "$live_engine_sync") \
    || { echo "pin-vecta: engine-sync command not found: ${ZF_ENGINE_SYNC:-engine-sync}" >&2; exit 2; }
fi
[[ -f "$live_engine_sync" ]] || { echo "pin-vecta: live engine-sync is missing: $live_engine_sync" >&2; exit 2; }

# Carry VectA overrides across the engine change (vendor-branch three-way merge):
# base = engine blob the row was made from, ours = pack copy, theirs = blob in the
# target engine. Everything is computed in a scratch dir first, so a refusal
# creates no worktree, branch or file.
pack_agent_rel=".zenoforge/build/pack/scripts/agent"
short_sha=${engine_sha:0:12}
merge_stage=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-merge.XXXXXXXX")
pin_worktree='' # set once this run creates its worktree; cleanup removes only that one
out_root=''     # set once this run creates its build output dir; every step log is already printed
cleanup() {
  rm -rf -- "$merge_stage"
  if [[ -n "$out_root" ]]; then
    # engine-sync leaves the built tree read-only, so a plain rm fails; 15 such dirs once filled a temp disk.
    chmod -R u+w -- "$out_root" 2>/dev/null || true
    rm -rf -- "$out_root"
  fi
  if [[ -n "$pin_worktree" ]]; then
    git -C "$target" worktree remove --force "$pin_worktree" >/dev/null 2>&1 || true
    git -C "$target" worktree prune
  fi
  return 0
}
trap cleanup EXIT
merged_rows="$merge_stage/rows.tsv" # path <TAB> new engine blob, rows that were merged
: > "$merged_rows"
merge_fail() { echo "pin-vecta: refusing pin: override $1: $2" >&2; exit 1; }
if table_text=$(git -C "$target" show "$start_head:$overrides_rel" 2>/dev/null); then
  while IFS=$'\t' read -r ov_path ov_base _; do
    [[ -n "$ov_path" && "$ov_path" != '#'* ]] || continue
    ov_new=$(git -C "$engine_repo" rev-parse --verify -q "$engine_sha:engine/$ov_path" 2>/dev/null) \
      || merge_fail "$ov_path" "the engine at $short_sha no longer has engine/$ov_path (deleted or moved); decide by hand, nothing was merged"
    [[ "$ov_base" != "$ov_new" ]] || continue
    n=$(wc -l < "$merged_rows"); n=${n//[[:space:]]/}
    git -C "$engine_repo" cat-file blob "$ov_base" > "$merge_stage/$n.base" 2>/dev/null \
      || merge_fail "$ov_path" "base blob $ov_base from $overrides_rel is unreadable in $engine_repo"
    git -C "$engine_repo" cat-file blob "$ov_new" > "$merge_stage/$n.theirs" 2>/dev/null \
      || merge_fail "$ov_path" "engine blob $ov_new is unreadable in $engine_repo"
    git -C "$target" show "$start_head:$pack_agent_rel/$ov_path" > "$merge_stage/$n.ours" 2>/dev/null \
      || merge_fail "$ov_path" "pack copy $pack_agent_rel/$ov_path is missing at $start_head"
    merge_rc=0
    git merge-file -p "$merge_stage/$n.ours" "$merge_stage/$n.base" "$merge_stage/$n.theirs" \
      > "$merge_stage/$n.merged" 2>/dev/null || merge_rc=$?
    if ((merge_rc == 0)); then :
    elif ((merge_rc < 128)); then
      merge_fail "$ov_path" "three-way merge conflicts ($merge_rc hunk(s)) between the pack copy and engine ${ov_new:0:12}; resolve the pack copy by hand, nothing was merged"
    else
      merge_fail "$ov_path" "three-way merge failed (git merge-file exit $merge_rc)"
    fi
    if [[ "$ov_path" == *.sh ]]; then
      bash -n "$merge_stage/$n.merged" 2>"$merge_stage/syntax.err" \
        || merge_fail "$ov_path" "merged result fails bash -n: $(head -1 "$merge_stage/syntax.err"); nothing was merged"
    fi
    printf '%s\t%s\t%s\t%s\n' "$ov_path" "$ov_new" "$n" "$ov_base" >> "$merged_rows"
  done <<<"$table_text"
fi

# Leaked worktrees from crashed runs: drop pin-vecta-* ones older than 6 h unless
# their lock names a live pid. Only pin-vecta-* directories under .worktrees are touched.
prune_stale_pin_worktrees() { # <target>
  local target=$1 line path='' reason='' now mtime pid live
  local max_age=21600
  now=$(date +%s)
  while IFS= read -r line; do
    case "$line" in
      worktree\ *) path=${line#worktree } ;;
      locked|locked\ *) reason=${line#locked}; reason=${reason# } ;;
      '')
        if [[ "$(dirname -- "$path")" == "$target/.worktrees" && "$(basename -- "$path")" == pin-vecta-* && -d "$path" ]]; then
          mtime=$(stat -c %Y -- "$path")
          pid=''
          [[ "$reason" =~ ^[0-9]+$ ]] && pid=$reason
          live=0
          [[ -n "$pid" && -d "/proc/$pid" ]] && live=1
          if ((now - mtime >= max_age && live == 0)); then
            git -C "$target" worktree remove --force --force "$path" >/dev/null 2>&1 || true
          fi
        fi
        path='' reason=''
        ;;
    esac
  done < <(git -C "$target" worktree list --porcelain; printf '\n')
  git -C "$target" worktree prune
}

stamp="$(date -u +%Y%m%dT%H%M%SZ)-$$-$RANDOM"
branch="chore/pin-vecta-$short_sha-$stamp"
worktree="$target/.worktrees/pin-vecta-$short_sha-$stamp"
prune_stale_pin_worktrees "$target"
mkdir -p -- "$target/.worktrees"
git -C "$target" worktree add -b "$branch" "$worktree" "$start_head"
pin_worktree=$worktree
[[ -f "$worktree/$hook" ]] || { echo "pin-vecta: build hook is missing at $start_head: $hook" >&2; exit 2; }

pin_tmp="$worktree/$build_rel.tmp.$$"
jq -c --arg engine "$engine_sha" '.engine = $engine' "$worktree/$build_rel" > "$pin_tmp"
mv -- "$pin_tmp" "$worktree/$build_rel"
git -C "$worktree" add -- "$build_rel"
while IFS=$'\t' read -r ov_path ov_new n ov_base; do
  cat -- "$merge_stage/$n.merged" > "$worktree/$pack_agent_rel/$ov_path"
  # ENVIRON, not -v: awk -v would interpret backslash escapes in the path.
  OV_P="$ov_path" OV_B="$ov_new" awk -F '\t' -v OFS='\t' \
    '$1 == ENVIRON["OV_P"] { $2 = ENVIRON["OV_B"]; hit = 1 } { print } END { exit !hit }' \
    "$worktree/$overrides_rel" > "$worktree/$overrides_rel.tmp.$$" \
    || { echo "pin-vecta: refusing pin: override $ov_path: no row to update in $overrides_rel" >&2; exit 1; }
  mv -- "$worktree/$overrides_rel.tmp.$$" "$worktree/$overrides_rel"
  git -C "$worktree" add -- "$pack_agent_rel/$ov_path" "$overrides_rel"
  printf 'pin-vecta: merged override %s base=%s -> engine=%s (clean three-way merge)\n' \
    "$ov_path" "${ov_base:0:12}" "${ov_new:0:12}"
done < "$merged_rows"
if git -C "$worktree" diff --cached --quiet; then
  echo 'pin-vecta: pin produced no change' >&2
  exit 1
fi

classify_delivery_paths() { # <target classifier> <changed path>...
  local classifier="$1" path_json classification
  shift
  [[ -f "$classifier" ]] \
    || { echo "pin-vecta: target branch delivery classifier is missing: $classifier" >&2; return 1; }
  (($# > 0)) \
    || { echo 'pin-vecta: target branch delivery classifier received no changed paths; refusing publication' >&2; return 1; }
  path_json=$(jq -cn --args '$ARGS.positional' -- "$@") \
    || { echo 'pin-vecta: could not encode changed paths for the target branch delivery classifier' >&2; return 1; }
  classification=$(node "$classifier" --classify-path-set - <<<"$path_json") \
    || { echo 'pin-vecta: target branch delivery classifier failed; refusing publication' >&2; return 1; }
  case "$classification" in
    eligible) printf 'land-direct-main\n' ;;
    not-eligible) printf 'PR\n' ;;
    *)
      echo "pin-vecta: target branch delivery classifier returned an unknown lane: $classification" >&2
      return 1
      ;;
  esac
}

staged_paths=()
while IFS= read -r -d '' path; do
  staged_paths+=("$path")
done < <(git -C "$worktree" diff --cached --name-only -z "$merge_base")
route=$(classify_delivery_paths "$worktree/scripts/branch-delivery-policy.mjs" "${staged_paths[@]}") \
  || exit 1
if [[ "$route" == land-direct-main ]]; then
  commit_subject="[skip ci] chore(engine): pin zenoforge $short_sha"
else
  commit_subject="chore(engine): pin zenoforge $short_sha"
fi
git -C "$worktree" commit -m "$commit_subject"
head_sha=$(git -C "$worktree" rev-parse HEAD)

# Use a unique root per invocation: engine-sync output dirs are immutable and a
# repeat build under the same id would otherwise silently reuse the prior tree.
out_root=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-vecta-out.XXXXXXXX")
printf 'pin-vecta: worktree=%s\npin-vecta: out=%s\npin-vecta: branch=%s head=%s\n' \
  "$worktree" "$out_root" "$branch" "$head_sha"

run_bounded_step() { # <step> <command> [args...]
  local step="$1" status=0
  shift
  if env \
    ZF_REPO_DIR="$worktree" ZF_CONFIG_ROOT="$worktree/.zenoforge" \
    VECTA_REPO_DIR="$worktree" ZF_TARGET_CHECKOUT="$worktree" VECTA_DIR="$worktree" \
    AGENT_HOME="$agent_home" ZF_LOCAL_CLONE="$engine_repo" ZF_PREFLIGHT_LIVE_REF="$head_sha" \
    systemd-run --user --scope -p TasksMax=300 -p MemoryMax=2G -- timeout 600 "$@" \
      >"$out_root/$step.log" 2>&1; then
    status=0
  else
    status=$?
  fi
  cat "$out_root/$step.log"
  return "$status"
}

build_status=0
run_bounded_step build "$live_engine_sync" --build "$engine_sha" "$head_sha" --out "$out_root" || build_status=$?

version_dirs=()
mapfile -t version_dirs < <(find "$out_root" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -print | LC_ALL=C sort)
version_dir="$out_root"
if ((${#version_dirs[@]} == 1)); then
  version_dir=${version_dirs[0]}
elif ((${#version_dirs[@]} > 1)); then
  echo "pin-vecta: build left ${#version_dirs[@]} version dirs; --check and --preflight will run against the fresh root and the pin will not be published" >&2
fi

check_status=0
run_bounded_step check "$live_engine_sync" --check "$version_dir" || check_status=$?

intended_file="$worktree/.zenoforge/build/intended-changes.tsv"
preflight_args=(--preflight "$version_dir")
[[ ! -f "$intended_file" ]] || preflight_args+=("$intended_file")
candidate_engine_sync="$version_dir/engine/engine-sync.sh"
preflight_runner=("$live_engine_sync" "${preflight_args[@]}")
if [[ -f "$candidate_engine_sync" ]]; then
  preflight_runner=(bash "$candidate_engine_sync" "${preflight_args[@]}")
fi
preflight_status=0
run_bounded_step preflight "${preflight_runner[@]}" || preflight_status=$?

vecta_gate_status=0
vecta_gate_test="$worktree/.zenoforge/build/pack/scripts/zenoforge-pack/merge-lane-vecta-gate.test.sh"
if [[ -f "$vecta_gate_test" ]]; then
  (cd -- "$worktree" && run_bounded_step vecta-gate bash "$vecta_gate_test") || vecta_gate_status=$?
else
  echo "pin-vecta: skipping VectA merge-lane gate; test missing: $vecta_gate_test"
fi

print_override_diagnostics() {
  local table="$worktree/$overrides_rel" live_dir pack_map mismatch_file path expected actual orig pack_path diff_file lines_file pack_file shared_count changed_count
  [[ -f "$table" ]] || return 0
  live_dir=$(readlink -e -- "$agent_home/engine-live" 2>/dev/null || true)
  pack_map=''
  [[ -z "$live_dir" ]] || pack_map="$(dirname -- "$live_dir")/PACK-FILES"
  mismatch_file="$out_root/override-paths.$$.tmp"
  awk '/^override changed: / { sub(/^override changed: /, ""); sub(/;.*/, ""); print }' \
    "$out_root/build.log" | LC_ALL=C sort -u > "$mismatch_file"
  echo 'pin-vecta: override blob mismatch details:' >&2
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    expected=$(awk -F '\t' -v wanted="$path" '$1 == wanted { print $2; exit }' "$table")
    actual=$(git -C "$engine_repo" rev-parse --verify -q "$engine_sha:engine/$path" 2>/dev/null || true)
    [[ -n "$actual" && "$expected" == "$actual" ]] && continue
    printf '  %s expected=%s actual=%s\n' "$path" "${expected:-missing}" "${actual:-missing}" >&2
    orig=''
    if [[ -r "$pack_map" ]]; then
      orig=$(awk -F '\t' -v wanted="$path" '$2 == wanted { print $1; exit }' "$pack_map")
    fi
    pack_path=''
    if [[ -n "$orig" ]]; then pack_path=".zenoforge/build/pack/$orig"; fi
    pack_file="$out_root/pack-copy.$$.tmp"
    if [[ -z "$pack_path" ]] || ! git -C "$worktree" show "$head_sha:$pack_path" > "$pack_file" 2>/dev/null; then
      pack_path=".zenoforge/build/pack/scripts/agent/$path"
      if ! git -C "$worktree" show "$head_sha:$pack_path" > "$pack_file" 2>/dev/null; then
        printf '    pack copy shares changed lines: unknown (no PACK-FILES mapping or pack source)\n' >&2
        continue
      fi
    fi
    diff_file="$out_root/override-diff.$$.tmp"
    lines_file="$out_root/override-lines.$$.tmp"
    if ! git -C "$engine_repo" diff --no-ext-diff --unified=0 "$old_engine_sha" "$engine_sha" -- "engine/$path" > "$diff_file" 2>/dev/null; then
      printf '    pack copy shares changed lines: unknown (engine diff unavailable)\n' >&2
      continue
    fi
    grep -E '^[+-]' "$diff_file" | grep -Ev '^(\+\+\+|---)' > "$lines_file" || true
    shared_count=0
    changed_count=0
    while IFS= read -r line; do
      changed_count=$((changed_count + 1))
      line=${line:1}
      if grep -Fqx -- "$line" "$pack_file"; then shared_count=$((shared_count + 1)); fi
    done < "$lines_file"
    if ((changed_count == 0)); then
      printf '    pack copy shares changed lines: unknown (no textual diff)\n' >&2
    elif ((shared_count > 0)); then
      printf '    pack copy shares changed lines: yes (%s/%s lines; %s)\n' \
        "$shared_count" "$changed_count" "$pack_path" >&2
    else
      printf '    pack copy shares changed lines: no (0/%s lines; %s)\n' \
        "$changed_count" "$pack_path" >&2
    fi
  done < "$mismatch_file"
}

print_intended_rows() {
  local source=${1:-"$out_root/preflight.log"} line detail path reason new_hash scope
  while IFS= read -r line; do
    [[ "$line" == 'resolved-config-check: CHANGED '* ]] || continue
    detail=${line#resolved-config-check: CHANGED }
    path=${detail%%: live *}
    [[ "$path" != "$detail" && -n "$path" ]] || continue
    # The last field is the first 12 hex of the new resolved file's sha256. A content row survives main moving; an engine SHA row does not.
    new_hash=${detail##* }
    scope=$engine_sha
    [[ "$new_hash" =~ ^[0-9a-f]{12}$ ]] && scope="sha256:$new_hash"
    reason="engine pin $short_sha changes resolved config"
    echo "pin-vecta: add this row to $intended_file and rerun:" >&2
    printf '%s\t%s\t%s\n' "$path" "$reason" "$scope" >&2
  done < "$source"
}

merged_engine_pr() {
  local commit=$1 origin_main=$2 pulls
  git -C "$engine_repo" merge-base --is-ancestor "$commit" "$origin_main" || return 1
  pulls=$("$gh_bin" api "repos/ZenoWangzy/zenoforge/commits/$commit/pulls" 2>/dev/null) || return 1
  jq -er '[.[] | select(.state == "closed" and (.merged_at | type == "string" and length > 0) and .base.ref == "main")][0].number // empty' <<<"$pulls"
}

engine_intended_rows() {
  local source=$1 rows=$2 origin_main line detail path commit pr hash count=0
  grep -q '^resolved-config-check: CHANGED ' "$source" || return 1
  git -C "$engine_repo" fetch --no-tags origin +refs/heads/main:refs/remotes/origin/main >/dev/null 2>&1 || return 1
  origin_main=$(git -C "$engine_repo" rev-parse --verify refs/remotes/origin/main^{commit}) || return 1
  : > "$rows"
  while IFS= read -r line; do
    [[ "$line" == 'resolved-config-check: CHANGED '* ]] || continue
    detail=${line#resolved-config-check: CHANGED }
    path=${detail%%: live *}
    [[ "$path" != "$detail" && "$path" != /* && "$path" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
    case "/$path/" in */../*) return 1 ;; esac
    if git -C "$worktree" cat-file -e "$head_sha:.zenoforge/$path" 2>/dev/null \
      || git -C "$worktree" cat-file -e "$head_sha:.zenoforge/build/pack/scripts/agent/$path" 2>/dev/null; then
      return 1
    fi
    [[ -r "$version_dir/PACK-FILES" ]] || return 1
    if awk -F '\t' -v p="$path" '$2 == p { found = 1 } END { exit !found }' "$version_dir/PACK-FILES"; then
      return 1
    fi
    [[ -f "$version_dir/engine/$path" ]] || return 1
    git -C "$engine_repo" cat-file -e "$engine_sha:engine/$path" 2>/dev/null || return 1
    commit=$(git -C "$engine_repo" log -1 --first-parent --format=%H "$old_engine_sha..$engine_sha" -- "engine/$path" 2>/dev/null) || return 1
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || return 1
    pr=$(merged_engine_pr "$commit" "$origin_main") || return 1
    hash=$(sha256sum -- "$version_dir/engine/$path" | awk '{ print $1 }') || return 1
    printf '%s\tengine pin %s carries #%s\tsha256:%s\n' "$path" "$engine_sha" "$pr" "$hash" >> "$rows"
    count=$((count + 1))
  done < "$source"
  ((count > 0))
}

record_engine_intended_rows() {
  local source=$1 rows=$2 backup="$out_root/intended-changes.before.$$" candidate="$out_root/intended-changes.candidate.$$"
  local had_intended=0 retry_status=0 auto_route path
  local -a retry_runner auto_paths
  engine_intended_rows "$source" "$rows" || return 1
  if [[ -e "$intended_file" ]]; then
    cp -- "$intended_file" "$backup" || return 1
    had_intended=1
    cp -- "$intended_file" "$candidate" || return 1
  else
    : > "$candidate"
  fi
  if [[ -s "$candidate" && -n "$(tail -c 1 "$candidate")" ]]; then
    printf '\n' >> "$candidate" || return 1
  fi
  cat -- "$rows" >> "$candidate" || return 1
  if ! cp -- "$candidate" "$intended_file"; then
    if ((had_intended)); then cp -- "$backup" "$intended_file"; else rm -f -- "$intended_file"; fi
    return 1
  fi
  retry_runner=("$live_engine_sync" --preflight "$version_dir" "$intended_file")
  if [[ -f "$candidate_engine_sync" ]]; then
    retry_runner=(bash "$candidate_engine_sync" --preflight "$version_dir" "$intended_file")
  fi
  run_bounded_step preflight "${retry_runner[@]}" || retry_status=$?
  if ((retry_status != 0)); then
    if ((had_intended)); then cp -- "$backup" "$intended_file"; else rm -f -- "$intended_file"; fi
    preflight_status=$retry_status
    return 1
  fi
  if ! git -C "$worktree" add -- "$intended_file"; then
    git -C "$worktree" restore --staged -- "$intended_file" >/dev/null 2>&1 || true
    if ((had_intended)); then cp -- "$backup" "$intended_file"; else rm -f -- "$intended_file"; fi
    preflight_status=1
    return 1
  fi
  auto_paths=()
  while IFS= read -r -d '' path; do
    auto_paths+=("$path")
  done < <(git -C "$worktree" diff --cached --name-only -z "$merge_base")
  auto_route=$(classify_delivery_paths "$worktree/scripts/branch-delivery-policy.mjs" "${auto_paths[@]}") || {
    git -C "$worktree" restore --staged -- "$intended_file" >/dev/null 2>&1 || true
    if ((had_intended)); then cp -- "$backup" "$intended_file"; else rm -f -- "$intended_file"; fi
    preflight_status=1
    return 1
  }
  route=$auto_route
  if [[ "$route" == land-direct-main ]]; then
    commit_subject="[skip ci] chore(engine): pin zenoforge $short_sha"
  else
    commit_subject="chore(engine): pin zenoforge $short_sha"
  fi
  if ! git -C "$worktree" commit --amend -m "$commit_subject"; then
    git -C "$worktree" restore --staged -- "$intended_file" >/dev/null 2>&1 || true
    if ((had_intended)); then cp -- "$backup" "$intended_file"; else rm -f -- "$intended_file"; fi
    preflight_status=1
    return 1
  fi
  head_sha=$(git -C "$worktree" rev-parse HEAD) || return 1
  preflight_status=0
  echo 'pin-vecta: recorded verified engine changes in the pin commit:'
  sed 's/^/  /' "$rows"
}

if ((build_status != 0)) && { grep -q 'override guard failed\|override changed:' "$out_root/build.log"; }; then
  print_override_diagnostics
fi
if ((preflight_status != 0)); then
  original_preflight_log="$out_root/preflight-original.log"
  auto_rows="$out_root/intended-changes.auto.tsv"
  cp -- "$out_root/preflight.log" "$original_preflight_log"
  if ! record_engine_intended_rows "$original_preflight_log" "$auto_rows"; then
    print_intended_rows "$original_preflight_log"
  fi
fi

if ((build_status != 0 || check_status != 0 || preflight_status != 0 || vecta_gate_status != 0)); then
  printf 'pin-vecta: refusing publication build_status=%s check_status=%s preflight_status=%s vecta_gate_status=%s\n' \
    "$build_status" "$check_status" "$preflight_status" "$vecta_gate_status" >&2
  exit 1
fi

if [[ "$(git -C "$worktree" rev-parse HEAD)" != "$head_sha" ]] \
  || [[ -n "$(git -C "$worktree" status --porcelain)" ]]; then
  echo 'pin-vecta: prepared worktree changed after publish preflight; refusing publication' >&2
  exit 1
fi

# Reclassify the committed diff. A hook that adds paths must not keep the
# precomputed route or its skip-ci commit subject.
committed_paths=()
while IFS= read -r -d '' path; do
  committed_paths+=("$path")
done < <(git -C "$worktree" diff --name-only -z "$merge_base" HEAD)
final_route=$(classify_delivery_paths "$worktree/scripts/branch-delivery-policy.mjs" "${committed_paths[@]}") \
  || exit 1
committed_subject=$(git -C "$worktree" show -s --format=%s HEAD)
if [[ "$final_route" != "$route" ]] \
  || { [[ "$route" == land-direct-main && "$committed_subject" != '[skip ci]'* ]]; } \
  || { [[ "$route" == PR && "$committed_subject" == '[skip ci]'* ]]; }; then
  echo 'pin-vecta: committed diff no longer matches the prepared delivery route; refusing publication' >&2
  exit 1
fi

printf 'pin-vecta: prepared route=%s branch=%s head=%s\n' "$route" "$branch" "$head_sha"
if ((land)) && [[ "$route" == land-direct-main ]]; then engine_pin=1; fi
if ((engine_pin)); then
  pin_config_root="$agent_home/engine-pin-configs"
  pin_config_dir="$pin_config_root/$engine_sha"
  if [[ ! -d "$pin_config_dir" ]]; then
    mkdir -p -- "$pin_config_root"
    pin_config_stage="$pin_config_root/.${engine_sha}.$$"
    mkdir -p -- "$pin_config_stage"
    cp -a -- "$worktree/.zenoforge/." "$pin_config_stage/"
    mv -T -- "$pin_config_stage" "$pin_config_dir"
  fi
  AGENT_HOME="$agent_home" bash "$repo_root/engine/engine-pin.sh" write "$engine_sha"
  printf 'pin-vecta: result=pin-state-updated sha=%s location=engine-pin\n' "$engine_sha"
  exit 0
fi
if ((land == 0)); then
  echo 'pin-vecta: stopped before applying pin state or the selected PR route (pass --engine-pin or --land)'
  printf 'pin-vecta: result=prepared route=%s landed=no\n' "$route"
  exit 0
fi

# Both lanes resolve the repo and branch from the working directory.
cd -- "$worktree"
if [[ "$route" == land-direct-main ]]; then
  lander=${ZF_LAND_DIRECT_MAIN:-$agent_home/engine-live/land-direct-main.sh}
  [[ -f "$lander" ]] || { echo "pin-vecta: land-direct-main is missing: $lander" >&2; exit 2; }
  land_rc=0
  run_bounded_step land bash "$lander" || land_rc=$?
  if ((land_rc != 0)); then
    # The lander can push and then fail later (post-land dispatch), so say so instead of guessing.
    printf 'pin-vecta: result=land-failed route=land-direct-main landed=unknown (lander exit %s; check origin/main before retrying)\n' "$land_rc"
    exit "$land_rc"
  fi
  printf 'pin-vecta: result=landed route=land-direct-main landed=yes\n'
else
  delivery_preflight="$worktree/scripts/branch-delivery-preflight.mjs"
  [[ -f "$delivery_preflight" ]] \
    || { echo "pin-vecta: branch delivery preflight is missing: $delivery_preflight" >&2; exit 2; }
  run_bounded_step delivery node "$delivery_preflight" --mode push --publish-topic
  gh_bin=${GH:-gh}
  pr_title="chore(engine): pin zenoforge $short_sha"
  pr_body="Pin the engine to $engine_sha. The build, check, and publish preflight passed before selecting the PR route."
  if ! pr_url=$("$gh_bin" pr create --base main --head "$branch" --title "$pr_title" --body "$pr_body"); then
    # gh pr create runs over GraphQL, which can be rate-limited after the branch is pushed; REST opens the same PR.
    echo 'pin-vecta: gh pr create failed; opening the PR through the REST pulls API' >&2
    pr_url=$("$gh_bin" api -X POST repos/ZenoWangzy/vecta/pulls -f title="$pr_title" -f head="$branch" -f base=main -f body="$pr_body" \
      | jq -er .html_url) || { echo 'pin-vecta: REST PR create failed too' >&2; exit 1; }
  fi
  printf '%s\n' "$pr_url"
  printf 'pin-vecta: result=pr-open route=PR landed=no pr=%s (NOT landed: the pin is live only after this PR merges)\n' "$pr_url"
  # Exit 0 means landed. A PR is not landed, and zf-auto-pin records exit 0 as pinned, so fail closed with 75.
  exit 75
fi
