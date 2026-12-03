#!/usr/bin/env bash
# File-size ratchet for engine source: a file over CAP lines may shrink but not grow; a file not in the baseline must stay at or under CAP.
# Baseline: tools/size-baseline.txt, "<lines><TAB><path>" per file over the cap. Raising or adding a line there is the visible, deliberate exception.
# CAP 800: 26 of the 295 files in scope (about 9%) are over it, so most files never meet the ratchet; it targets the few
# large files that collide in merges. A lower cap would put 45+ files in the baseline for no extra protection.
set -uo pipefail
cd "$(dirname "$0")/.."
CAP=800 baseline=tools/size-baseline.txt
if (( $# > 1 )) || (( $# == 1 )) && [[ ${1:-} != --tighten ]]; then
  echo 'usage: bash tools/size-ratchet.sh [--tighten]' >&2
  exit 2
fi
tighten=${1:-}
declare -A base=() baseline_file=() now=() seen=()
declare -a fragments=()
while IFS=$'\t' read -r n path; do
  [[ -n ${path:-} && $n != \#* ]] || continue
  base[$path]=$n baseline_file[$path]=$baseline
done < "$baseline"
fail=0
while IFS= read -r -d '' fragment; do
  fragments+=("$fragment")
  while IFS=$'\t' read -r n path; do
    [[ -n ${path:-} && $n != \#* ]] || continue
    if [[ "$fragment" != "tools/size-baseline.d/$path.txt" ]]; then
      fail=1; echo "REFUSAL found=\"$fragment does not match baseline path $path\" alternative=\"use tools/size-baseline.d/$path.txt\" documented_in=docs/enforced-rules.md"; continue
    fi
    base[$path]=$n baseline_file[$path]=$fragment
  done < "$fragment"
done < <(find tools/size-baseline.d -type f -name '*.txt' -print0 2>/dev/null)
# Source = scripts under engine/ and tools/; tests, vendored code and fixtures are out of scope.
while read -r f; do
  [[ -f $f ]] || continue
  n=$(wc -l < "$f"); seen[$f]=1 now[$f]=$n
  b=${base[$f]:-}
  if [[ -z $b ]]; then
    (( n > CAP )) && { fail=1; echo "REFUSAL found=\"$f has $n lines, over the $CAP-line cap and not in the baseline\" alternative=\"split the file, or if the size is deliberate add '$n$(printf '\t')$f' to tools/size-baseline.d/$f.txt in this PR\" documented_in=docs/enforced-rules.md,docs/adr/0007-file-size-only-shrinks-above-cap.md"; }
  elif (( n > b )); then
    fail=1; echo "REFUSAL found=\"$f has $n lines, above its $b-line baseline\" alternative=\"move code out of it, or if the growth is deliberate add '$n$(printf '\t')$f' to tools/size-baseline.d/$f.txt in this PR\" documented_in=docs/enforced-rules.md,docs/adr/0007-file-size-only-shinks-above-cap.md"
  elif (( n <= CAP )); then
    echo "NOTE $f shrank to $n lines, at or under the $CAP-line cap: the post-merge ratchet bot will remove its baseline."
  elif (( n < b )); then
    echo "NOTE $f shrank to $n lines (baseline $b): the post-merge ratchet bot will lower its baseline."
  fi
done < <(git ls-files --cached --others --exclude-standard engine tools | grep -E '\.(sh|mjs|py|js|ts|cjs)$' | grep -vE '\.test\.|(^|/)test-[^/]*\.sh$|/vendor/|/fixtures?/')
for p in "${!base[@]}"; do [[ ${seen[$p]:-} == 1 ]] || echo "NOTE $p is in $baseline but no longer in scope: the post-merge ratchet bot will remove its line."; done

if [[ $tighten == --tighten ]]; then
  if (( fail )); then
    echo 'REFUSAL found="a count above baseline or outside the cap" alternative="remove the growth before tightening; deliberate exceptions stay in the PR" documented_in=docs/enforced-rules.md. Nothing tightened.' >&2
    exit 1
  fi
  baseline_tmp=$(mktemp "${baseline}.XXXXXX")
  for p in "${!base[@]}"; do
    [[ ${baseline_file[$p]} == "$baseline" ]] || continue
    n=${now[$p]:-0}
    if (( n > CAP )); then printf '%s\t%s\n' "$n" "$p"; fi
  done | LC_ALL=C sort -t$'\t' -k2 > "$baseline_tmp"
  mv "$baseline_tmp" "$baseline" || exit 1
  for fragment in "${fragments[@]}"; do
    p=${fragment#tools/size-baseline.d/}
    p=${p%.txt}
    n=${now[$p]:-0}
    fragment_tmp=$(mktemp "${fragment}.XXXXXX")
    if (( n > CAP )); then printf '%s\t%s\n' "$n" "$p" > "$fragment_tmp"; else : > "$fragment_tmp"; fi
    mv "$fragment_tmp" "$fragment" || exit 1
  done
  echo 'size-ratchet: baseline tightened'
  exit 0
fi
(( fail )) || echo "size-ratchet ok"
exit $fail
