#!/usr/bin/env bash
set -euo pipefail

if (($# != 5)); then
  printf 'usage: zf-pin-dry.sh <engine-repo> <engine-sha> <pr-number> <target-checkout> <live-engine-dir>\n' >&2
  exit 2
fi
engine_repo=$(git -C "$1" rev-parse --show-toplevel)
engine_sha=$2
pr=$3
target=$(git -C "$4" rev-parse --show-toplevel)
live=$(cd -- "$5" && pwd -P)
[[ "$engine_sha" =~ ^[0-9a-f]{40}$ && "$pr" =~ ^[1-9][0-9]*$ ]] || exit 2
git -C "$engine_repo" cat-file -e "$engine_sha^{commit}"
[[ -f "$live/engine-sync.sh" && -f "$live/land-direct-main.sh" ]] || {
  printf 'zf-pin-dry: live engine sync or lander is missing\n' >&2
  exit 1
}

scratch=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-dry.XXXXXXXX")
cleanup() {
  chmod -R u+w -- "$scratch" 2>/dev/null || :
  rm -r -- "$scratch"
}
trap cleanup EXIT
mkdir -p "$scratch/code" "$scratch/agent"
git -C "$engine_repo" archive "$engine_sha" engine tools/pin-vecta.sh | tar -x -C "$scratch/code"
real_main=$(git -C "$engine_repo" rev-parse --verify 'origin/main^{commit}')
real_gh=$(command -v -- "${GH:-gh}")
git clone -q --shared --no-checkout "$engine_repo" "$scratch/engine"
git clone -q --bare --shared "$scratch/engine" "$scratch/engine-origin.git"
git --git-dir="$scratch/engine-origin.git" update-ref refs/heads/main "$engine_sha"
git -C "$scratch/engine" remote set-url origin "$scratch/engine-origin.git"
target_url=$(git -C "$target" remote get-url origin)
case "$target_url" in /*|*://*|*:*) ;; *) target_url="$target/$target_url" ;; esac
git clone -q --shared --no-checkout "$target" "$scratch/target"
git -C "$scratch/target" remote add pin-source "$target_url"
while IFS= read -r -d '' setting; do
  name=${setting%%$'\n'*}
  value=${setting#*$'\n'}
  case "${name,,}" in
    credential.*|http.*|url.*|core.sshcommand|core.gitproxy|core.askpass)
      git -C "$scratch/target" config --local --add "$name" "$value" ;;
    remote.origin.proxy|remote.origin.proxyauthmethod|remote.origin.uploadpack)
      git -C "$scratch/target" config --local --add "$name" "$value"
      git -C "$scratch/target" config --local --add "remote.pin-source.${name#remote.origin.}" "$value" ;;
  esac
done < <(git -C "$target" config --local --includes --null --list)
git -C "$scratch/target" remote set-url origin "$target_url"
git -C "$target" --git-dir="$scratch/target/.git" --work-tree="$target" fetch -q --no-tags origin +refs/heads/main:refs/remotes/origin/main
git -C "$scratch/target" checkout -q -B main refs/remotes/origin/main
git_name=$(git -C "$target" config --get user.name || true)
git_email=$(git -C "$target" config --get user.email || true)
[[ -z "$git_name" ]] || git -C "$scratch/target" config --local user.name "$git_name"
[[ -z "$git_email" ]] || git -C "$scratch/target" config --local user.email "$git_email"
base=$(git -C "$scratch/target" rev-parse HEAD)
git clone -q --bare --shared "$scratch/target" "$scratch/origin.git"
git -C "$scratch/target" remote set-url origin "$scratch/origin.git"
ln -s "$live" "$scratch/agent/engine-live"
mv "$scratch/target" "$scratch/agent/target"
ln -s "$scratch/agent/target" "$scratch/target"
ln -s "$scratch/agent/target" "$scratch/agent/checkout"

cat > "$scratch/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == api && "${2:-}" =~ ^repos/ZenoWangzy/zenoforge/commits/([0-9a-f]{40})/pulls$ ]]; then
  commit=${BASH_REMATCH[1]}
  if git -C "$ZF_PIN_DRY_REAL_ENGINE" merge-base --is-ancestor "$commit" "$ZF_PIN_DRY_HEAD" \
    && ! git -C "$ZF_PIN_DRY_REAL_ENGINE" merge-base --is-ancestor "$commit" "$ZF_PIN_DRY_MAIN"; then
    printf '[{"state":"closed","merged_at":"dry-run","base":{"ref":"main"},"number":%s}]\n' "$ZF_PIN_DRY_PR"
    exit 0
  fi
fi
exec "$ZF_PIN_DRY_REAL_GH" "$@"
SH
chmod +x "$scratch/gh"
if ! AGENT_HOME="$scratch/agent" ZF_ENGINE_SYNC="$live/engine-sync.sh" ZF_LOCAL_CLONE="$scratch/engine" \
    ZF_STATE_HOME="$scratch/agent/state" GH="$scratch/gh" ZF_PIN_DRY_REAL_GH="$real_gh" ZF_PIN_DRY_REAL_ENGINE="$engine_repo" \
    ZF_PIN_DRY_HEAD="$engine_sha" ZF_PIN_DRY_MAIN="$real_main" ZF_PIN_DRY_PR="$pr" \
    bash "$scratch/code/tools/pin-vecta.sh" "$engine_sha" "$scratch/target" --engine-pin > "$scratch/pin.log" 2>&1; then
  printf 'zf-pin-dry: candidate pin preparation failed:\n' >&2
  cat "$scratch/pin.log" >&2
  exit 1
fi
snapshot="$scratch/agent/state/engine-pin-configs/$engine_sha"
[[ "$(cat "$scratch/agent/state/engine-pin")" == "$engine_sha" && -d "$snapshot" ]] || {
  printf 'zf-pin-dry: candidate pin did not write its temporary host-state snapshot\n' >&2
  exit 1
}
cp -a -- "$snapshot/." "$scratch/target/.zenoforge/"
git -C "$scratch/target" add .zenoforge
git -C "$scratch/target" diff --cached --quiet && {
  printf 'zf-pin-dry: candidate pin has no changed files\n' >&2
  exit 1
}
git -C "$scratch/target" commit -q -m "[skip ci] chore(engine): pin zenoforge $engine_sha"
pin_sha=$(git -C "$scratch/target" rev-parse HEAD)
files=$(git -C "$scratch/target" diff-tree --no-commit-id --name-only --no-renames -r "$pin_sha" | paste -sd ' ' -)
[[ -n "$files" ]] || { printf 'zf-pin-dry: candidate pin has no changed files\n' >&2; exit 1; }
[[ -n "$files" ]] || { printf 'zf-pin-dry: candidate pin has no changed files\n' >&2; exit 1; }

status=0
for name in candidate live; do
  dir="$scratch/code/engine"
  [[ "$name" != live ]] || dir="$live"
  git -C "$scratch/target" worktree add -q -b "pin-dry-$name" "$scratch/$name" "$pin_sha"
  if ! (
    cd "$scratch/$name"
    env -u ZF_LAND_CODE_SNAPSHOT AGENT_HOME="$scratch/agent" ZF_ENGINE_DIR="$dir" ZF_EXECUTION_MODULE_DIR="$dir" \
      ZF_REPO_DIR="$scratch/$name" \
      ZF_CONFIG_ROOT="$scratch/$name/.zenoforge" VECTA_REPO_DIR="$scratch/$name" \
      ZF_LOCAL_CLONE="$scratch/engine" bash "$dir/land-direct-main.sh" --preflight-only
  ) > "$scratch/$name.log" 2>&1; then
    message=$(grep -im1 -E 'refus|error|fail' "$scratch/$name.log" || tail -1 "$scratch/$name.log")
    printf 'zf-pin-dry: %s lander refused pin file set: %s; %s\n' "$name" "$files" "$message" > "$scratch/$name.refusal"
    status=1
  fi
done
if ((status != 0)); then
  for name in live candidate; do
    [[ -f "$scratch/$name.refusal" ]] || continue
    cat "$scratch/$name.refusal" "$scratch/$name.log" >&2
  done
  exit "$status"
fi
if ! target_main=$(git -C "$target" --git-dir="$scratch/target/.git" --work-tree="$target" ls-remote --exit-code pin-source refs/heads/main) \
  || [[ "${target_main%%$'\t'*}" != "$base" ]]; then
  printf 'zf-pin-dry: target main changed during the pin dry run; retry with the current target\n' >&2
  exit 1
fi
printf 'zf-pin-dry: both landers accepted pin file set: %s\n' "$files"
