#!/usr/bin/env bash
set -euo pipefail

if (($# != 5)); then
  printf 'usage: zf-pin-dry.sh <engine-repo> <engine-sha> <pr-number> <target-checkout> <live-engine-dir>\n' >&2
  exit 2
fi
engine_repo=$(git -C "$1" rev-parse --show-toplevel)
engine_sha=$2
pr=$3
live=$(cd -- "$5" && pwd -P)
[[ "$engine_sha" =~ ^[0-9a-f]{40}$ && "$pr" =~ ^[1-9][0-9]*$ ]] || exit 2
git -C "$engine_repo" cat-file -e "$engine_sha^{commit}"
[[ -f "$live/engine-sync.sh" ]] || {
  printf 'zf-pin-dry: live engine sync is missing\n' >&2
  exit 1
}

scratch=$(mktemp -d "${TMPDIR:-/tmp}/zf-pin-dry.XXXXXXXX")
cleanup() {
  chmod -R u+w -- "$scratch" 2>/dev/null || :
  rm -r -- "$scratch"
}
trap cleanup EXIT
mkdir -p "$scratch/code" "$scratch/agent/state/engine-pin-configs"
ln -s "$live" "$scratch/agent/engine-live"
# pin-build preflight reads $AGENT_HOME/engine.env (#2336); without it every dry run refused with "Missing target configuration".
source_env=${AGENT_HOME:-$HOME/.vecta-agent}/engine.env
[[ ! -f "$source_env" ]] || ln -s "$source_env" "$scratch/agent/engine.env"
git -C "$engine_repo" archive "$engine_sha" engine tools/pin-vecta.sh | tar -x -C "$scratch/code"
real_main=$(git -C "$engine_repo" rev-parse --verify 'origin/main^{commit}')
real_gh=$(command -v -- "${GH:-gh}")
git clone -q --shared "$engine_repo" "$scratch/engine"
source_state=${ZF_PIN_DRY_SOURCE_STATE:-${ZF_STATE_HOME:-${ZF_HOME:-$HOME/.zenoforge}/state}}
source_pin_file=${ZF_ENGINE_PIN_FILE:-$source_state/engine-pin}
old_engine=$(cat -- "$source_pin_file" 2>/dev/null || true)
[[ "$old_engine" =~ ^[0-9a-f]{40}$ ]] || {
  printf 'zf-pin-dry: source host-state pin is missing\n' >&2
  exit 1
}
source_pin_root=${ZF_ENGINE_PIN_SOURCE_CONFIG_ROOT:-${ZF_ENGINE_PIN_CONFIG_ROOT:-$source_state/engine-pin-configs}}
source_snapshot=${ZF_ENGINE_PIN_SOURCE_CONFIG:-$source_pin_root/$old_engine}
[[ -d "$source_snapshot" ]] || {
  printf 'zf-pin-dry: source host-state snapshot is missing\n' >&2
  exit 1
}
cp -a -- "$source_snapshot/." "$scratch/agent/state/engine-pin-configs/$old_engine/"
printf '%s\n' "$old_engine" > "$scratch/agent/state/engine-pin"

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
    ZF_STATE_HOME="$scratch/agent/state" ZF_ENGINE_PIN_CONFIG_ROOT="$scratch/agent/state/engine-pin-configs" \
    ZF_ENGINE_PIN_SOURCE_CONFIG="$scratch/agent/state/engine-pin-configs/$old_engine" \
    GH="$scratch/gh" ZF_PIN_DRY_REAL_GH="$real_gh" ZF_PIN_DRY_REAL_ENGINE="$scratch/engine" \
    ZF_PIN_DRY_HEAD="$engine_sha" ZF_PIN_DRY_MAIN="$real_main" ZF_PIN_DRY_PR="$pr" \
    bash "$scratch/code/tools/pin-vecta.sh" "$engine_sha" "$scratch/agent/state/engine-pin-configs/$engine_sha" --engine-pin > "$scratch/pin.log" 2>&1; then
  printf 'zf-pin-dry: candidate pin preparation failed:\n' >&2
  cat "$scratch/pin.log" >&2
  exit 1
fi
snapshot="$scratch/agent/state/engine-pin-configs/$engine_sha"
[[ "$(cat "$scratch/agent/state/engine-pin")" == "$engine_sha" && -d "$snapshot" ]] || {
  printf 'zf-pin-dry: candidate pin did not write its temporary host-state snapshot\n' >&2
  exit 1
}
files=$(find "$snapshot" -type f -printf '.zenoforge/%P\n' | LC_ALL=C sort | paste -sd ' ' -)
[[ -n "$files" ]] || { printf 'zf-pin-dry: candidate pin has no changed files\n' >&2; exit 1; }
prepared_sha=$(sed -n 's/^pin-vecta: prepared pin sha=\([0-9a-f]\{40\}\) head=\([0-9a-f]\{40\}\)$/\1/p' "$scratch/pin.log" | tail -1)
prepared_head=$(sed -n 's/^pin-vecta: prepared pin sha=\([0-9a-f]\{40\}\) head=\([0-9a-f]\{40\}\)$/\2/p' "$scratch/pin.log" | tail -1)
[[ "$prepared_sha" == "$engine_sha" && "$prepared_head" =~ ^[0-9a-f]{40}$ ]] || {
  printf 'zf-pin-dry: candidate pin did not report its prepared SHA and head\n' >&2
  exit 1
}
git -C "$scratch/engine" cat-file -e "$prepared_head^{commit}"
printf 'zf-pin-dry: prepared pin sha=%s head=%s\n' "$prepared_sha" "$prepared_head"
printf 'zf-pin-dry: prepared pin file set: %s\n' "$files"
