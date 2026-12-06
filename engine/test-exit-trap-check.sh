#!/usr/bin/env bash
# A test that sources test-env.sh must name $test_env_root in every EXIT trap, or its cleanup replaces test-env.sh's.
# Shared by exit-trap-lint.test.sh (whole tree) and merge-pr (one PR's suites). Prints each offending file.
set -euo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
pending_markers=()
pending_files=()
for file in "$@"; do
  grep -q 'test-env\.sh' "$file" || continue
  # A trap inside a ( ) subshell body cannot replace the parent's cleanup; naming the root there would delete it
  # mid-file (11-13 #1105: issue-pipeline.test.sh lost its test dir). Such lines end in "# subshell trap".
  if grep -E "trap +['\"].*EXIT" "$file" | grep -v test_env_root | grep -v '# subshell trap' >/dev/null; then
    proof_base="${EXIT_TRAP_BASE_REF:-}"
    proof_head="${EXIT_TRAP_HEAD_REF:-}"
    proof_path="$file"
    snapshot_root=''
    if [[ -z "$proof_base" && "$file" =~ ^(.*/)([0-9a-f]{40,64})/(engine/.*)$ ]]; then
      snapshot_root="${BASH_REMATCH[1]}"
      proof_head="${BASH_REMATCH[2]}"
      proof_path="${BASH_REMATCH[3]}"
      proof_base=origin/main
    fi
    if [[ -n "$proof_base" && -n "$proof_head" && "$proof_path" == engine/*.test.sh ]] \
      && node "$root/tools/comment-ratchet.mjs" --proof-file "$proof_base" "$proof_head" "$proof_path" >/dev/null 2>&1; then
      if [[ -n "$snapshot_root" && -f "$root/engine/mac-autopilot/scheduler.d/exit-trap-baseline.txt" ]] \
        && grep -qxF "$proof_path" "$root/engine/mac-autopilot/scheduler.d/exit-trap-baseline.txt"; then
        marker_hash="$(printf '%s' "$proof_path" | sha256sum)"
        marker="$snapshot_root.exit-trap-comment-only.$proof_head.${marker_hash%% *}"
        if [[ -f "$marker" ]]; then
          printf '%s\n' "$file"
        else
          duplicate=0
          for pending_marker in "${pending_markers[@]}"; do
            [[ "$pending_marker" == "$marker" ]] && duplicate=1
          done
          if (( duplicate == 0 )); then
            pending_markers+=("$marker")
            pending_files+=("$file")
          fi
        fi
      fi
      continue
    fi
    printf '%s\n' "$file"
  fi
done
for i in "${!pending_markers[@]}"; do
  if ! : > "${pending_markers[$i]}"; then printf '%s\n' "${pending_files[$i]}"; fi
done
exit 0
