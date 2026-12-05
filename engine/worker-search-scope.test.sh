#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
tmp="$test_env_root/worker-search-scope"
home="$tmp/home"
agent_root="$home/agent-root"
real="$tmp/real"
shim="$tmp/shim"
log="$tmp/argv"
rg_cmd=rg
mkdir -p "$agent_root" "$home/.zenoforge/bin" "$home/project" "$real" "$shim"
for tool in "$rg_cmd" find grep; do
  cat > "$real/$tool" <<'SH'
#!/bin/sh
printf '%s\0' "$0" "$@" > "$ZF_SEARCH_SCOPE_TEST_LOG"
SH
  chmod +x "$real/$tool"
  ln -s "$repo/engine/worker-search-scope/guard.py" "$shim/$tool"
done
touch "$tmp/file"
export HOME="$home" ZF_WORKER_SEARCH_AGENT_ROOT="$agent_root" PATH="$shim:$real:/usr/bin:/bin" ZF_SEARCH_SCOPE_TEST_LOG="$log"

fail() { echo "worker-search-scope.test.sh: $*" >&2; exit 1; }

refused() {
  local label=$1 tool=$2 output rc=0 kind
  shift 2
  kind=$tool
  [[ $tool != grep ]] || kind='recursive grep'
  : > "$log"
  output=$("$tool" "$@" 2>&1) || rc=$?
  printf '%s rc=%s\n' "$label" "$rc"
  [[ $rc == 2 ]] || fail "$label returned $rc"
  [[ $output == "zf-search-scope: refused $kind at a protected tree root; scope it to a named subdirectory or use git -C <repo> grep" ]] || fail "$label printed an unexpected refusal"
  [[ ! -s $log ]] || fail "$label invoked the real command"
}

allowed() {
  local label=$1 tool=$2 rc=0 index=1 item
  shift 2
  : > "$log"
  "$tool" "$@" > "$tmp/out" 2> "$tmp/err" || rc=$?
  printf '%s rc=%s\n' "$label" "$rc"
  [[ $rc == 0 && ! -s $tmp/err ]] || fail "$label returned $rc"
  mapfile -d '' -t received < "$log"
  [[ ${received[0]:-} == "$real/$tool" ]] || fail "$label did not resolve the real binary"
  [[ ${#received[@]} == $(($# + 1)) ]] || fail "$label changed the argument count"
  for item in "$@"; do
    [[ ${received[$index]} == "$item" ]] || fail "$label changed argument $index"
    index=$((index + 1))
  done
}

refused "$rg_cmd x \$HOME" "$rg_cmd" x "$HOME"
refused "$rg_cmd x configured agent root" "$rg_cmd" x "$agent_root"
refused 'find ~ -name y' find ~ -name y
printf '%s\0' "$HOME/.zenoforge" > "$tmp/find-roots"
refused 'find -files0-from protected root' find -files0-from "$tmp/find-roots" -name y
refused 'grep -r x ~/.zenoforge' grep -r x "$HOME/.zenoforge"
refused 'grep --dereference-recursive x ~/.zenoforge' grep --dereference-recursive x "$HOME/.zenoforge"
refused 'grep --dereference x ~/.zenoforge' grep --dereference x "$HOME/.zenoforge"
refused 'grep --der x ~/.zenoforge' grep --der x "$HOME/.zenoforge"
refused 'grep --recur x ~/.zenoforge' grep --recur x "$HOME/.zenoforge"
refused 'grep --dir=recurse x ~/.zenoforge' grep --dir=recurse x "$HOME/.zenoforge"
refused 'grep --dir recurse x ~/.zenoforge' grep --dir recurse x "$HOME/.zenoforge"
refused 'grep --di=recurse x ~/.zenoforge' grep --di=recurse x "$HOME/.zenoforge"
refused 'grep --di recurse x ~/.zenoforge' grep --di recurse x "$HOME/.zenoforge"
refused 'grep -R --color x ~/.zenoforge' grep -R --color x "$HOME/.zenoforge"
refused 'grep --color -R x ~/.zenoforge' grep --color -R x "$HOME/.zenoforge"
(
  cd -- "$HOME/.zenoforge"
  refused 'grep -r x implicit cwd' grep -r x
  refused "$rg_cmd -M 100 x implicit cwd" "$rg_cmd" -M 100 x
  refused "$rg_cmd -M100 x implicit cwd" "$rg_cmd" -M100 x
  refused "$rg_cmd --color always x implicit cwd" "$rg_cmd" --color always x
  refused "$rg_cmd --color=always x implicit cwd" "$rg_cmd" --color=always x
)
allowed "$rg_cmd x in clone" "$rg_cmd" x "$repo"
allowed "$rg_cmd x ~/.zenoforge/bin" "$rg_cmd" --fixed-strings x "$HOME/.zenoforge/bin"
(cd -- "$repo" && allowed 'find .' find .)
(cd -- "$tmp" && allowed 'grep x file' grep x file)
