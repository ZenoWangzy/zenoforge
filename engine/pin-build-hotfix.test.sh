#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
tmp="$test_env_root/pin-build-hotfix"
mkdir -p "$tmp"
cleanup_pin_build_hotfix_test() {
  chmod -R u+w -- "$tmp" 2>/dev/null || :
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_pin_build_hotfix_test EXIT

run_converge_cases() {
  local root="$tmp/reapplied" repo="$tmp/reapplied/repo" snapshot="$tmp/reapplied/snapshot"
  local home="$tmp/reapplied/home" state="$tmp/reapplied/state" base_sha src_sha engine_sha live landed_live conflict_sha rows_before info
  mkdir -p "$repo/engine/bin" "$repo/engine/lib" "$repo/.agents/skills/code-review" \
    "$repo/.agents/skills/web-advisor-provider" "$repo/tools" "$snapshot/build/pack/scripts/agent" \
    "$snapshot/skills/code-review" "$snapshot/skills/web-advisor-provider" \
    "$home/engine-versions/live/engine" "$home/checkout/scripts" "$state/src"
  cp "$here/pin-build.sh" "$repo/engine/pin-build.sh"
  cp "$here/bin/zf-live-hotfix" "$repo/engine/bin/zf-live-hotfix"
  cat > "$repo/engine/engine-sync.sh" <<'PIN_EVAL'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == --pin-eval && $# == 2 ]]
printf '%s\n' "$*" >> "$PIN_EVAL_LOG"
PIN_EVAL
  cat > "$repo/tools/sync-downstream-skills.sh" <<'SYNC_SKILLS'
#!/usr/bin/env bash
exit 0
SYNC_SKILLS
  printf 'echo base\n' > "$repo/engine/lib/a.sh"
  printf 'echo old\n' > "$home/engine-versions/live/engine/lib-a.sh"
  printf 'skill\n' > "$snapshot/skills/code-review/SKILL.md"
  printf 'skill\n' > "$snapshot/skills/web-advisor-provider/SKILL.md"
  printf 'process.exit(0)\n' > "$snapshot/skills/web-advisor-provider/ask.cjs"
  printf 'echo base\n' > "$root/base.sh"
  printf 'echo fix\n' > "$root/fix.sh"
  base_sha=$(sha256sum < "$root/base.sh" | cut -c1-64)
  src_sha=$(sha256sum < "$root/fix.sh" | cut -c1-64)
  cp "$root/fix.sh" "$state/src/$src_sha"
  printf '2026-12-13T02:26:00Z\tk3618\t%s\tlib/a.sh\t%s\t%s\n' \
    "$home/engine-versions/live/engine" "$base_sha" "$src_sha" > "$state/ledger.tsv"
  chmod +x "$repo/engine/engine-sync.sh" "$repo/engine/pin-build.sh" "$repo/tools/sync-downstream-skills.sh"
  git -C "$repo" init -q --initial-branch=main
  git -C "$repo" config user.name 'pin build hotfix fixture'
  git -C "$repo" config user.email 'pin-build-hotfix@example.invalid'
  git -C "$repo" add -A
  git -C "$repo" commit -qm 'candidate with base file'
  engine_sha=$(git -C "$repo" rev-parse HEAD)
  printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$engine_sha" > "$snapshot/build.json"
  printf 'echo old\n' > "$home/engine-versions/live/engine/old.sh"
  ln -s engine-versions/live/engine "$home/engine-live"
  : > "$root/pin-eval.calls"
  if ! run_converge "$root" "$repo" "$snapshot" "$home" "$engine_sha" "$state"; then
    cat "$root/converge.out" >&2
    echo 'FAIL: reapply candidate hotfix converge failed' >&2
    return 1
  fi
  live=$(readlink -e "$home/engine-live")
  [[ "$live" == "$home/engine-versions/$(basename "$(dirname "$live")")/engine" ]] \
    || { echo 'FAIL: converge did not select a version directory' >&2; return 1; }
  [[ "$(cat "$live/lib/a.sh")" == 'echo fix' ]] \
    || { echo 'FAIL: converged candidate did not reapply the ledger fix' >&2; return 1; }
  [[ "$(stat -c %a "$live/lib/a.sh")" == 444 ]] \
    || { echo 'FAIL: reapply did not keep the candidate file mode' >&2; return 1; }
  [[ "$(cat "$root/pin-eval.calls")" == "--pin-eval $(dirname "$live")" ]] \
    || { echo 'FAIL: fake pin-eval did not run before convergence' >&2; return 1; }

  rows_before=$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')
  printf 'echo main\n' > "$repo/engine/lib/a.sh"
  git -C "$repo" add engine/lib/a.sh
  git -C "$repo" commit -qm 'candidate conflicts with the outstanding hotfix'
  conflict_sha=$(git -C "$repo" rev-parse HEAD)
  engine_sha="$conflict_sha"
  printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$conflict_sha" > "$snapshot/build.json"
  if run_converge "$root" "$repo" "$snapshot" "$home" "$engine_sha" "$state"; then
    echo 'FAIL: conflicting candidate hotfix converge succeeded' >&2
    return 1
  fi
  [[ "$(readlink -e "$home/engine-live")" == "$live" ]] \
    || { echo 'FAIL: conflict changed engine-live' >&2; return 1; }
  grep -Fq 'k3618 lib/a.sh' "$root/converge.out" \
    || { echo 'FAIL: conflict refusal omitted the hotfix key and path' >&2; return 1; }
  [[ "$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')" == "$rows_before" ]] \
    || { echo 'FAIL: conflict changed the ledger' >&2; return 1; }
  for info in "$home"/engine-versions/*/BUILD-INFO; do
    [[ -f "$info" ]] || continue
    if grep -Fqx "zenoforge_sha=$conflict_sha" "$info"; then
      echo 'FAIL: conflict left a candidate version directory behind' >&2
      return 1
    fi
  done

  printf 'echo fix\n' > "$repo/engine/lib/a.sh"
  git -C "$repo" add engine/lib/a.sh
  git -C "$repo" commit -qm 'candidate already contains the hotfix'
  engine_sha=$(git -C "$repo" rev-parse HEAD)
  printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$engine_sha" > "$snapshot/build.json"
  if ! run_converge "$root" "$repo" "$snapshot" "$home" "$engine_sha" "$state"; then
    cat "$root/converge.out" >&2
    echo 'FAIL: landed candidate hotfix converge failed' >&2
    return 1
  fi
  landed_live=$(readlink -e "$home/engine-live")
  [[ "$(cat "$landed_live/lib/a.sh")" == 'echo fix' ]] \
    || { echo 'FAIL: landed candidate changed the hotfix file' >&2; return 1; }
  [[ "$(tail -n 1 "$state/ledger.tsv" | awk -F '\t' '{print $5 ":" $6}')" == "$src_sha:$src_sha" ]] \
    || { echo 'FAIL: landed candidate did not retire the ledger row' >&2; return 1; }

  printf 'echo later\n' > "$repo/engine/lib/a.sh"
  git -C "$repo" add engine/lib/a.sh
  git -C "$repo" commit -qm 'upstream edits the file after the fix landed'
  engine_sha=$(git -C "$repo" rev-parse HEAD)
  printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$engine_sha" > "$snapshot/build.json"
  if ! run_converge "$root" "$repo" "$snapshot" "$home" "$engine_sha" "$state"; then
    cat "$root/converge.out" >&2
    echo 'FAIL: a retired hotfix refused a later upstream edit of its file' >&2
    return 1
  fi
  [[ "$(cat "$(readlink -e "$home/engine-live")/lib/a.sh")" == 'echo later' ]] \
    || { echo 'FAIL: a retired hotfix changed a later upstream file' >&2; return 1; }

  if ! run_converge "$root" "$repo" "$snapshot" "$home" "$engine_sha" "$tmp/reapplied/no-ledger"; then
    cat "$root/converge.out" >&2
    echo 'FAIL: converge without a ledger did not complete' >&2
    return 1
  fi
  live=$(readlink -e "$home/engine-live")
  [[ "$(cat "$live/lib/a.sh")" == 'echo later' ]] \
    || { echo 'FAIL: converge without a ledger changed candidate content' >&2; return 1; }
  [[ ! -e "$tmp/reapplied/no-ledger" ]] \
    || { echo 'FAIL: converge without a ledger created hotfix state' >&2; return 1; }
}

run_converge() {
  local root="$1" repo="$2" snapshot="$3" home="$4" engine_sha="$5" hotfix_state="$6"
  if HOME="$root/home-env" ZF_HOTFIX_STATE="$hotfix_state" AGENT_HOME="$home" \
    ZF_BUILD_ENGINE="$engine_sha" ZF_CONFIG_ROOT="$snapshot" ZF_PIN_SNAPSHOT="$snapshot" \
    ZF_LOCAL_CLONE="$repo" ZF_REVIEW_SKILL=code-review PIN_EVAL_LOG="$root/pin-eval.calls" \
    bash "$repo/engine/pin-build.sh" --converge "$snapshot" "$home" > "$root/converge.out" 2>&1; then
    return 0
  fi
  return 1
}

run_converge_cases
printf 'pin-build-hotfix.test.sh: reapplied, conflict, landed, later upstream edit, and missing-ledger candidates PASS\n'
