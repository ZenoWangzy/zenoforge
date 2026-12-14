#!/usr/bin/env bash
# Ruling zenoforge_direct_live_2026_11_12: an ordinary engine change goes from edit to main in one command, no PR.
# Run it in a clone sitting on origin/main with the edit uncommitted:
#   bash tools/quick-land.sh [--test '<cmd>']... [--prior-art '<URL or: no external prior art: reason>'] '<commit subject>' ['<commit trailer>']
# shortcut: a --test is one plain command split on spaces (no shell operators); wrap pipes in a script.
# shortcut: merge-pr.sh's static scans, scheduler prelude, review-family and revert checks do not run here; pass them as --test.
# CI runs on the push to main (a red main opens an incident) and zf-auto-pin publishes the merged SHA.
set -euo pipefail

QUICK_LAND_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$QUICK_LAND_DIR/merge-pr.sh"
land_script_dir="$QUICK_LAND_DIR/../engine"
source "$land_script_dir/land-direct-main-policy.sh"

quick_land_engine_artifact_preflight() {
  local base="$1" head_ref="$2" scope repo head_sha home live_engine_link live_artifact output
  if land_engine_pin_sensitive_range "$PWD" "$base" "$head_ref"; then
    scope=0
  else
    scope=$?
  fi
  case "$scope" in
    0) ;;
    1) return 0 ;;
    *) printf 'quick-land: could not select engine artifact paths for %s\n' "$head_ref" >&2; return 1 ;;
  esac
  repo="$(git rev-parse --show-toplevel)" || { echo 'quick-land: cannot determine engine repository'; return 1; }
  head_sha="$(git -C "$repo" rev-parse --verify "$head_ref^{commit}")" || { echo "quick-land: cannot resolve candidate SHA $head_ref"; return 1; }
  home="${AGENT_HOME:-${ZF_HOME:-$HOME/.vecta-agent}}"
  live_engine_link="${ZF_ENGINE_LIVE:-$home/engine-live}"
  if ! live_artifact="$(land_engine_live_artifact "$live_engine_link")"; then
    printf 'quick-land: selected sha=%s refused: live engine artifact is unavailable\n' "$head_sha" >&2
    return 1
  fi
  if ! output="$(bash "$QUICK_LAND_DIR/zf-pin-dry.sh" "$repo" "$head_sha" "$live_artifact" 2>&1)"; then
    printf '%s\n' "$output" >&2
    return 1
  fi
  printf '%s\n' "$output" >&2
}

# Main moves while the suites run (2026-11-20: four runs of about 20 min each were lost to commits on other files).
# Commits that arrived meanwhile and share no file with this change or with the suites it ran are replayed under it,
# as a merge queue does; a shared file or a conflict keeps the refusal. The suites ran on the earlier base: main CI
# covers a semantic clash.
quick_land_push() {
  # Main moved while the suites ran (2026-11-20: four 20-minute lands lost). A main commit on a file of this change refuses;
  # one on a suite this land ran replays and runs only those suites again (985 and the paused-tick fix lost 20-40 min runs
  # to suite-only overlap); the rest of the green result stands, as in a merge queue.
  local base left=3 theirs cmd word rerun push_status
  while true; do
    if push_status="$(git push --porcelain origin HEAD:main)"; then return 0; fi
    case "$push_status" in
      *'(fetch first)'*|*'(non-fast-forward)'*) ;;
      *)
        if [[ -n "$push_status" ]]; then printf '%s\n' "$push_status" >&2; fi
        return 1
        ;;
    esac
    (( left-- > 0 )) || return 1
    base="$(git rev-parse HEAD~1)"
    git fetch -q origin main || return 1
    theirs="$(git diff --name-only "$base" origin/main | sort -u)"
    [[ -z "$(comm -12 <(git diff --name-only "$base" HEAD | sort -u) <(printf '%s\n' "$theirs"))" ]] || return 1
    git rebase -q origin/main 2>/dev/null || { git rebase --abort 2>/dev/null; return 1; }
    quick_land_public_text_check origin/main HEAD || return 1
    quick_land_engine_artifact_preflight origin/main HEAD || return 1
    rerun=()
    for cmd in "$@"; do
      for word in $cmd; do [[ $word == *.test.* ]] && grep -qxF -- "$word" <<<"$theirs" && { rerun+=("$cmd"); break; }; done
    done
    if (( ${#rerun[@]} )); then
      quick_land_run_tests "${rerun[@]}" || { echo "quick-land: a suite main changed is red on the replayed tree" >&2; return 1; }
    fi
    echo "quick-land: main advanced; replayed onto $(git rev-parse --short origin/main), ${#rerun[@]} changed suite(s) rerun" >&2
  done
}

quick_land_refusal() { # <number of --test> <prior-art text> [test commands] → staged diff; prints why it is not quick-landable; prints nothing when it is
  local tests="$1" prior="${2:-}" paths path code=0 hit
  paths="$(git diff --cached --name-only)"
  [[ -n "$paths" ]] || { echo 'nothing to land'; return 0; }
  while IFS= read -r path; do
    [[ "$path" =~ $MERGE_PR_GATE_RE && " ${3:-} " != *engine/merge-pr-helper.test.sh* ]] && { echo "gate file $path needs --test 'bash engine/merge-pr-helper.test.sh'"; return 0; }
    case "$path" in
      engine/vendor/*) echo "vendored file: $path"; return 0 ;;
      *.md) ;;
      *) code=1 ;;
    esac
    if [[ "$path" != *.md && "$path" != engine/prompts/* && -f .github/workflows/engine-tests.yml ]] && land_engine_pin_sensitive_path "$path"; then
      echo "engine code $path cannot go direct to main: open a PR and land it with bash tools/merge-pr.sh <pr>"; return 0
    fi
  done <<<"$paths"
  hit="$(git diff --cached --name-only --diff-filter=DR --no-renames | grep -E '^engine/.*\.test\.(sh|py|mjs)$' | head -1 || true)"
  [[ -z "$hit" ]] || { echo "deletes or renames away test suite: $hit"; return 0; }
  if ((code && !tests)); then echo 'code change needs at least one --test'; return 0; fi
  # Same acceptance as merge_pr_prior_art_ok: a source URL or a "no external prior art: <reason>" line.
  if ((code)) && ! grep -Eiq 'https?://[^[:space:])>]+|^no external prior art:[[:space:]]*[^[:space:]]' <<<"$prior"; then
    echo 'code change needs --prior-art "<source URL>" or "no external prior art: <reason>"'
  fi
}

# Checks that need the new commit: the rule lane, size ratchet and shortcut ratchet.
# 11-19: 47bc387 landed with only intake-refill-flush.test.sh while the focused selection also named intake-existing-walk and
# intake-missing-state; both went red on main. Every focused test must be a --test, except scheduler suites and their
# partition files (scheduler.test.sh and scheduler-gates.test.sh): main CI runs all partitions.
quick_land_missing_focused() { # <test commands> -> prints each focused test path of origin/main..HEAD the commands do not name
  local path
  while IFS= read -r path; do
    [[ "$path" == engine/* || "$path" == tools/* ]] || continue
    case "${path##*/}" in scheduler.test.sh|scheduler-gates.test.sh|scheduler-part-*.test.sh|scheduler-gates-part-*.test.sh) continue ;; esac
    [[ " ${1:-} " == *" $path "* ]] || printf '%s\n' "$path"
  done < <(${QUICK_LAND_FOCUSED:-node engine/focused-test-paths.mjs} --range origin/main HEAD 2>/dev/null)
}

quick_land_commit_refusal() { # [test commands]
  local out missing
  # A selection error (a changed script with no mapped test) is a refusal, not an empty selection.
  ${QUICK_LAND_FOCUSED:-node engine/focused-test-paths.mjs} --range origin/main HEAD >/dev/null 2>&1 \
    || { echo "focused-test-paths failed for origin/main..HEAD (run it to see why; a new script needs a RELATED_TESTS row)"; return 0; }
  missing="$(quick_land_missing_focused "${1:-}")"
  [[ -z "$missing" ]] || { echo "focused tests missing from --test: $(paste -sd' ' <<<"$missing")"; return 0; }
  out="$(land_prompt_byte_budget_check "$PWD" origin/main HEAD 2>&1)" || { echo "$out"; return 0; }
  [[ -f engine/rule-lane.sh ]] || { echo 'engine/rule-lane.sh is missing'; return 0; }
  bash engine/rule-lane.sh origin/main HEAD >/dev/null 2>&1 || { echo 'rule-lane refused the change'; return 0; }
  out="$(quick_land_engine_artifact_preflight origin/main HEAD 2>&1)" || { echo "$out"; return 0; }
  [[ -z "$out" ]] || printf '%s\n' "$out" >&2
  # Main CI checks every engine *.test.sh for the bootstrap before any suite runs; the focused suites do not
  # (2026-11-20: a new test file without it turned main red for 46 minutes).
  local -a suites; mapfile -t suites < <(git diff --name-only --diff-filter=AM origin/main HEAD -- ':(glob)engine/**/*.test.sh')
  (( ${#suites[@]} == 0 )) || bash "$QUICK_LAND_DIR/../engine/test-bootstrap-check.sh" "${suites[@]}" >/dev/null 2>&1 \
    || { echo "a changed test file lacks the bootstrap (set -euo pipefail, then source test-env.sh): ${suites[*]}"; return 0; }
  out="$({ bash tools/size-ratchet.sh 2>&1 || true; } | awk 'FILENAME == ARGV[1] { own[$0] = 1; next } /^REFUSAL found="/ { for (path in own) if (index($0, "found=\"" path " ")) { print; next } }' <(git diff --name-only origin/main HEAD) -)"
  [[ -z "$out" ]] || echo "size-ratchet: $out"
  out="$({ bash tools/shortcut-ratchet.sh 2>&1 || true; } | awk '
    NR == FNR { own[$0] = 1; next }
    /^REFUSAL found=/ { print; next }
    /^NOTE / {
      note = substr($0, 6)
      marker = " has no shortcut comments left "
      at = index(note, marker)
      if (at) {
        path = substr(note, 1, at - 1)
        if (path in own) print
      }
    }
  ' <(git diff --name-only origin/main HEAD) -)"
  [[ -z "$out" ]] || echo "shortcut-ratchet: $out"
  [[ ! -f tools/comment-ratchet.mjs ]] || out="$(node tools/comment-ratchet.mjs --changed origin/main 2>&1)" || echo "comment-ratchet: $out" # fixture repos without the tool skip it
  [[ ! -f tools/suppression-ratchet.mjs ]] || out="$(node tools/suppression-ratchet.mjs --changed origin/main 2>&1)" || echo "suppression-ratchet: $out"
  [[ ! -f tools/gh-transport-ratchet.mjs ]] || out="$(node tools/gh-transport-ratchet.mjs 2>&1)" || echo "gh-transport-ratchet: $out"
  quick_land_public_text_check origin/main HEAD || return 0
}

quick_land_public_text_check() {
  local guard="$QUICK_LAND_DIR/../engine/public-text-guard.mjs" output
  [[ -f "$guard" ]] || { printf '%s\n' 'public-text-guard: missing guard'; return 1; }
  if output="$(node "$guard" --base "$1" --head "$2" 2>&1)"; then
    printf '%s\n' "$output" >&2
  else
    printf '%s\n' "$output"
    return 1
  fi
}

quick_land_record_selection() {
  local selector="$QUICK_LAND_DIR/../engine/focused-selection-misses.mjs" common_dir sha changed_paths selected receipt_dir
  [[ -f "$selector" ]] || return 0
  common_dir="$(git rev-parse --git-common-dir)" || return 1
  case "$common_dir" in /*) ;; *) common_dir="$PWD/$common_dir" ;; esac
  sha="$(git rev-parse HEAD)" || return 1
  changed_paths="$(git diff --name-only --no-renames origin/main HEAD)" || return 1
  if [[ -n ${QUICK_LAND_FOCUSED:-} ]]; then
    selected="$($QUICK_LAND_FOCUSED --range origin/main HEAD)" || return 1
  else
    selected="$(node "$QUICK_LAND_DIR/../engine/focused-test-paths.mjs" --range origin/main HEAD)" || return 1
  fi
  receipt_dir="$common_dir/zf-test-receipts"
  mkdir -p "$receipt_dir" || return 1
  node "$selector" --record --sha "$sha" --changed-paths "$changed_paths" --selected-tests "$selected" \
    > "$receipt_dir/$sha.focused-selection.json"
}

quick_land_run_tests() { # test commands...; stops at the first red, the receipt keeps every rc
  local cmd words rc=0
  quick_land_record_selection || { echo 'quick-land: focused selection record failed' >&2; return 1; }
  for cmd in "$@"; do
    read -r -a words <<<"$cmd"
    bash "$QUICK_LAND_DIR/test-receipt.sh" "${words[@]}" || rc=$?
    ((rc == 0)) || { echo "quick-land: test failed rc=$rc: $cmd" >&2; return 1; }
  done
}

quick_land_main() {
  local subject trailer reason branch prior='' attempt=0
  local -a tests=() rest=()
  while (($#)); do
    case "$1" in
      --test) [[ -n "${2:-}" ]] || { echo 'quick-land: --test needs a command' >&2; return 2; }; tests+=("$2"); shift 2 ;;
      --prior-art) [[ -n "${2:-}" ]] || { echo 'quick-land: --prior-art needs a text' >&2; return 2; }; prior="$2"; shift 2 ;;
      *) rest+=("$1"); shift ;;
    esac
  done
  subject="${rest[0]:-}" trailer="${rest[1]:-}"
  [[ -n "$subject" ]] || { echo "usage: quick-land.sh [--test '<cmd>']... [--prior-art '<text>'] '<commit subject>' ['<commit trailer>']" >&2; return 2; }
  git fetch -q origin main
  if [[ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]]; then
    echo 'quick-land: HEAD is not origin/main; other commits would land too' >&2
    return 1
  fi
  git add -A
  reason="$(quick_land_refusal "${#tests[@]}" "$prior" "${tests[*]-}")"
  if [[ -n "$reason" ]]; then
    echo "quick-land: use the normal PR path: $reason" >&2
    return 1
  fi
  branch="quick/$(git rev-parse --short HEAD)-$(date +%s)"
  while git show-ref --verify --quiet "refs/heads/$branch"; do
    attempt=$((attempt + 1))
    branch="quick/$(git rev-parse --short HEAD)-$(date +%s)-$attempt"
  done
  git switch -q -c "$branch"
  git commit -qm "$subject" ${prior:+-m $'## prior-art\n'"$prior"} ${trailer:+-m "$trailer"}
  # From here a refusal keeps the committed branch for inspection or a PR; only a landed change returns to origin/main.
  reason="$(quick_land_commit_refusal "${tests[*]-}")"
  if [[ -n "$reason" ]]; then
    echo "quick-land: use the normal PR path: $reason (branch $branch kept)" >&2
    return 1
  fi
  quick_land_run_tests ${tests[@]+"${tests[@]}"} || { echo "quick-land: not landed, branch $branch kept at $(git rev-parse --short HEAD)" >&2; return 1; }
  # shellcheck disable=SC2048,SC2086 # words on purpose: each test path becomes one argument
  quick_land_push ${tests[@]+"${tests[@]}"} || { echo "quick-land: push to main failed; branch $branch kept" >&2; return 1; }
  git fetch -q origin main
  git switch -q --detach origin/main
  git branch -q -D "$branch"
  echo "quick-land: landed on main at $(git rev-parse --short HEAD)"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  quick_land_main "$@"
fi
