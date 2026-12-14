#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
tmp="$test_env_root/zf-live-hotfix"
cleanup_zf_live_hotfix_test() {
  chmod -R u+w -- "$tmp" 2>/dev/null || :
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_zf_live_hotfix_test EXIT
root="$tmp/agent"
state="$tmp/state"
link="$root/engine-live"
mkdir -p "$root/engine-versions" "$root/engine-versions/v1/engine/lib" "$state/src"
printf 'echo base\n' > "$tmp/base.sh"
printf 'echo fix\n' > "$tmp/fix.sh"
printf 'echo main\n' > "$tmp/main.sh"
printf 'echo base\n' > "$root/engine-versions/v1/engine/lib/a.sh"
chmod 444 "$root/engine-versions/v1/engine/lib/a.sh"
chmod 555 "$root/engine-versions/v1/engine/lib"
ln -s engine-versions/v1/engine "$link"
base_sha=$(sha256sum < "$tmp/base.sh" | cut -c1-64)
fix_sha=$(sha256sum < "$tmp/fix.sh" | cut -c1-64)

hotfix_at() {
  local test_link="$1" test_state="$2"
  shift 2
  ZF_ENGINE_LIVE_LINK="$test_link" ZF_HOTFIX_STATE="$test_state" bash "$here/zf-live-hotfix" "$@"
}

hotfix() {
  hotfix_at "$link" "$state" "$@"
}

assert_ledger_copies() {
  local at key dir rel base fix extra digest
  while IFS=$'\t' read -r at key dir rel base fix extra; do
    [[ -n "$key" ]] || continue
    for digest in "$base" "$fix"; do
      [[ -f "$state/src/$digest" ]] \
        || { echo "FAIL: ledger row $key $rel is missing src/$digest" >&2; return 1; }
      [[ "$(sha256sum < "$state/src/$digest" | cut -c1-64)" == "$digest" ]] \
        || { echo "FAIL: ledger row $key $rel has an invalid src/$digest" >&2; return 1; }
    done
  done < "$state/ledger.tsv"
}

hotfix install k1 lib/a.sh "$tmp/fix.sh" "$tmp/base.sh" > "$tmp/install.out"
[[ "$(cat "$root/engine-versions/v1/engine/lib/a.sh")" == 'echo fix' ]] \
  || { echo 'FAIL: install did not put the fix in engine-live' >&2; exit 1; }
[[ "$(stat -c %a "$root/engine-versions/v1/engine/lib/a.sh")" == 444 ]] \
  || { echo 'FAIL: install did not preserve file mode' >&2; exit 1; }
[[ "$(stat -c %a "$root/engine-versions/v1/engine/lib")" == 555 ]] \
  || { echo 'FAIL: install did not restore directory mode' >&2; exit 1; }
[[ "$(sha256sum < "$state/src/$fix_sha" | cut -c1-64)" == "$fix_sha" ]] \
  || { echo 'FAIL: install did not retain the source copy' >&2; exit 1; }
[[ "$(awk -F '\t' 'NF != 6 { exit 1 } END { print NR }' "$state/ledger.tsv")" == 1 ]] \
  || { echo 'FAIL: install did not append the six-column ledger row' >&2; exit 1; }
assert_ledger_copies

retire_root="$tmp/retire-agent"
retire_state="$tmp/retire-state"
retire_base="$tmp/retire-base.sh"
retire_fix="$tmp/retire-fix.sh"
mkdir -p "$retire_root/engine-versions/v1/engine/lib" "$retire_root/engine-versions/v2/engine/lib" "$retire_state/src"
printf 'echo old\n' > "$retire_base"
printf 'echo new\n' > "$retire_fix"
retire_base_sha=$(sha256sum < "$retire_base" | cut -c1-64)
retire_fix_sha=$(sha256sum < "$retire_fix" | cut -c1-64)
cp "$retire_base" "$retire_state/src/$retire_base_sha"
cp "$retire_fix" "$retire_root/engine-versions/v2/engine/lib/retired.sh"
printf '2026-12-13T02:42:00Z\tk-retire\t%s\tlib/retired.sh\t%s\t%s\n' \
  "$retire_root/engine-versions/v1/engine" "$retire_base_sha" "$retire_fix_sha" > "$retire_state/ledger.tsv"
ZF_HOTFIX_STATE="$retire_state" bash "$here/zf-live-hotfix" reapply-to "$retire_root/engine-versions/v2/engine" > "$tmp/retire.out"
[[ -f "$retire_state/src/$retire_fix_sha" && "$(sha256sum < "$retire_state/src/$retire_fix_sha" | cut -c1-64)" == "$retire_fix_sha" ]] \
  || { echo 'FAIL: retirement row did not retain its fix copy' >&2; exit 1; }

touch -m -d '@1' -- "$state/src/$base_sha" "$state/src/$fix_sha"
hotfix install k1 lib/a.sh "$tmp/fix.sh" "$tmp/base.sh" > "$tmp/reinstall.out"
[[ "$(stat -c %Y "$state/src/$base_sha")" == 1 && "$(stat -c %Y "$state/src/$fix_sha")" == 1 ]] \
  || { echo 'FAIL: install rewrote existing content-addressed copies' >&2; exit 1; }
assert_ledger_copies

mkdir -p "$root/engine-versions/v2/engine/lib"
printf 'echo base\n' > "$root/engine-versions/v2/engine/lib/a.sh"
chmod 444 "$root/engine-versions/v2/engine/lib/a.sh"
chmod 555 "$root/engine-versions/v2/engine/lib"
ln -sfn engine-versions/v2/engine "$link"
hotfix reapply > "$tmp/reapply.out"
[[ "$(cat "$root/engine-versions/v2/engine/lib/a.sh")" == 'echo fix' ]] \
  || { echo 'FAIL: reapply did not install the latest ledger row' >&2; exit 1; }
[[ "$(stat -c %a "$root/engine-versions/v2/engine/lib/a.sh")" == 444 ]] \
  || { echo 'FAIL: reapply did not preserve file mode' >&2; exit 1; }
[[ "$(find "$state/bak" -type f | wc -l | tr -d '[:space:]')" == 2 ]] \
  || { echo 'FAIL: install and reapply did not keep their backups' >&2; exit 1; }

rows_before=$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')
hotfix reapply-to "$root/engine-versions/v2/engine" > "$tmp/again.out"
[[ "$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')" == "$rows_before" ]] \
  || { echo 'FAIL: a second reapply-to on a tree this tool patched wrote a retirement row' >&2; exit 1; }


mkdir -p "$root/engine-versions/v4/engine/lib"
printf 'echo main\n' > "$root/engine-versions/v4/engine/lib/a.sh"
chmod 444 "$root/engine-versions/v4/engine/lib/a.sh"
chmod 555 "$root/engine-versions/v4/engine/lib"
rows_before=$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')
if hotfix reapply-to "$root/engine-versions/v4/engine" > "$tmp/conflict.out" 2> "$tmp/conflict.err"; then
  echo 'FAIL: conflict was accepted during candidate reapply' >&2
  exit 1
fi
grep -Fq 'k1 lib/a.sh' "$tmp/conflict.err" \
  || { echo 'FAIL: conflict refusal omitted the key and path' >&2; exit 1; }
[[ "$(cat "$root/engine-versions/v4/engine/lib/a.sh")" == 'echo main' ]] \
  || { echo 'FAIL: conflict changed the candidate file' >&2; exit 1; }
[[ "$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')" == "$rows_before" ]] \
  || { echo 'FAIL: conflict changed the ledger' >&2; exit 1; }

mkdir -p "$root/engine-versions/v3/engine/lib"
printf 'echo fix\n' > "$root/engine-versions/v3/engine/lib/a.sh"
chmod 444 "$root/engine-versions/v3/engine/lib/a.sh"
chmod 555 "$root/engine-versions/v3/engine/lib"
hotfix reapply-to "$root/engine-versions/v3/engine" > "$tmp/landed.out"
[[ "$(tail -n 1 "$state/ledger.tsv" | awk -F '\t' '{print $5 ":" $6}')" == "$fix_sha:$fix_sha" ]] \
  || { echo 'FAIL: landed fix did not get a six-column retirement row' >&2; exit 1; }
mkdir -p "$root/engine-versions/v7/engine/lib"
printf 'echo later\n' > "$root/engine-versions/v7/engine/lib/a.sh"
hotfix reapply-to "$root/engine-versions/v7/engine" > "$tmp/retired.out" 2> "$tmp/retired.err" \
  || { echo 'FAIL: a retired row refused a later upstream change to its file' >&2; exit 1; }
[[ "$(cat "$root/engine-versions/v7/engine/lib/a.sh")" == 'echo later' ]] \
  || { echo 'FAIL: a retired row changed a later upstream file' >&2; exit 1; }
rows_before=$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')

ZF_HOTFIX_STATE="$tmp/no-ledger" bash "$here/zf-live-hotfix" reapply-to "$root/engine-versions/v4/engine"
[[ ! -e "$tmp/no-ledger" ]] \
  || { echo 'FAIL: empty ledger created hotfix state' >&2; exit 1; }
mkdir -p "$tmp/empty-ledger"
: > "$tmp/empty-ledger/ledger.tsv"
ZF_HOTFIX_STATE="$tmp/empty-ledger" bash "$here/zf-live-hotfix" reapply-to "$root/engine-versions/v4/engine"
[[ ! -s "$tmp/empty-ledger/ledger.tsv" && "$(cat "$root/engine-versions/v4/engine/lib/a.sh")" == 'echo main' ]] \
  || { echo 'FAIL: empty ledger changed the candidate or gained rows' >&2; exit 1; }

mkdir -p "$root/engine-versions/v5/engine/lib"
printf 'echo base\n' > "$root/engine-versions/v5/engine/lib/b.sh"
ln "$root/engine-versions/v5/engine/lib/b.sh" "$root/engine-versions/v5/engine/lib/b-linked.sh"
chmod 444 "$root/engine-versions/v5/engine/lib/b.sh"
chmod 555 "$root/engine-versions/v5/engine/lib"
ln -sfn engine-versions/v5/engine "$link"
if hotfix install k2 lib/b.sh "$tmp/fix.sh" "$tmp/base.sh" > "$tmp/hardlink.out" 2> "$tmp/hardlink.err"; then
  echo 'FAIL: install accepted a hard-linked file' >&2
  exit 1
fi
grep -Fq 'k2 lib/b.sh' "$tmp/hardlink.err" \
  || { echo 'FAIL: hardlink refusal omitted the key and path' >&2; exit 1; }
[[ "$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')" == "$rows_before" ]] \
  || { echo 'FAIL: hardlink refusal appended a ledger row' >&2; exit 1; }

mkdir -p "$root/engine-versions/v6/engine/lib"
printf 'echo main\n' > "$root/engine-versions/v6/engine/lib/a.sh"
ln "$root/engine-versions/v6/engine/lib/a.sh" "$root/engine-versions/v6/engine/lib/a-linked.sh"
chmod 444 "$root/engine-versions/v6/engine/lib/a.sh"
chmod 555 "$root/engine-versions/v6/engine/lib"
main_sha=$(sha256sum < "$tmp/main.sh" | cut -c1-64)
cp "$tmp/main.sh" "$state/src/$main_sha"
printf '2026-12-13T02:42:00Z\tk3\t%s\tlib/a.sh\t%s\t%s\n' \
  "$root/engine-versions/v4/engine" "$main_sha" "$fix_sha" >> "$state/ledger.tsv"
rows_before=$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')
if ZF_HOTFIX_STATE="$state" bash "$here/zf-live-hotfix" reapply-to "$root/engine-versions/v6/engine" \
  > "$tmp/candidate-hardlink.out" 2> "$tmp/candidate-hardlink.err"; then
  echo 'FAIL: candidate reapply accepted a hard-linked file' >&2
  exit 1
fi
grep -Fq 'k3 lib/a.sh' "$tmp/candidate-hardlink.err" \
  || { echo 'FAIL: candidate hardlink refusal omitted the key and path' >&2; exit 1; }
grep -Fq 'has hardlinks' "$tmp/candidate-hardlink.err" \
  || { echo 'FAIL: candidate hardlink refusal did not reach the hardlink guard' >&2; exit 1; }
[[ "$(cat "$root/engine-versions/v6/engine/lib/a.sh")" == 'echo main' \
  && "$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')" == "$rows_before" ]] \
  || { echo 'FAIL: candidate hardlink refusal changed the file or ledger' >&2; exit 1; }

mv "$state/src/$main_sha" "$tmp/legacy-base-held"
mkdir -p "$root/engine-versions/v7/engine/lib"
printf 'echo pinned\n' > "$root/engine-versions/v7/engine/lib/a.sh"
rows_before=$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')
if hotfix reapply-to "$root/engine-versions/v7/engine" > "$tmp/legacy-base.out" 2> "$tmp/legacy-base.err"; then
  echo 'FAIL: old_ledger_without_saved_base_refuses_merge accepted the pinned file' >&2
  exit 1
fi
grep -Fq 'k3 lib/a.sh: recorded base copy' "$tmp/legacy-base.err" \
  || { echo 'FAIL: old_ledger_without_saved_base_refuses_merge did not name the missing base copy' >&2; exit 1; }
[[ "$(cat "$root/engine-versions/v7/engine/lib/a.sh")" == 'echo pinned' \
  && "$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')" == "$rows_before" ]] \
  || { echo 'FAIL: old_ledger_without_saved_base_refuses_merge changed the file or ledger' >&2; exit 1; }
echo 'PASS: old_ledger_without_saved_base_refuses_merge'

other="$tmp/factory/engine-versions/f1/engine"
mkdir -p "$other/lib"
printf 'echo base\n' > "$other/lib/a.sh"
ZF_HOTFIX_STATE="$state" bash "$here/zf-live-hotfix" reapply-to "$other" > "$tmp/other-home.out" 2> "$tmp/other-home.err" \
  || { echo 'FAIL: reapply-to refused on rows recorded for another engine-versions tree' >&2; exit 1; }
[[ "$(cat "$other/lib/a.sh")" == 'echo base' ]] \
  || { echo 'FAIL: reapply-to applied a hotfix recorded for another engine-versions tree' >&2; exit 1; }

stack_root="$tmp/stack-agent"
stack_state="$tmp/stack-state"
stack_link="$stack_root/engine-live"
stack_base="$tmp/stack-base.sh"
stack_first="$tmp/stack-first.sh"
stack_fix="$tmp/stack-fix.sh"
mkdir -p "$stack_root/engine-versions/v1/engine/lib"
printf 'echo keep-a\necho middle-base\necho keep-c\n' > "$stack_base"
printf 'echo keep-a\necho middle-first\necho keep-c\n' > "$stack_first"
printf 'echo keep-a\necho middle-second\necho keep-c\n' > "$stack_fix"
cp "$stack_base" "$stack_root/engine-versions/v1/engine/lib/stack.sh"
ln -s engine-versions/v1/engine "$stack_link"
hotfix_at "$stack_link" "$stack_state" install k-stack-first lib/stack.sh "$stack_first" "$stack_base" > "$tmp/stack-first-install.out"
stack_base_sha=$(sha256sum < "$stack_base" | cut -c1-64)
stack_first_sha=$(sha256sum < "$stack_first" | cut -c1-64)
stack_fix_sha=$(sha256sum < "$stack_fix" | cut -c1-64)
stack_other_root="$tmp/stack-other-agent"
stack_other_base="$tmp/stack-other-base.sh"
mkdir -p "$stack_other_root/engine-versions/v1/engine/lib"
printf 'echo other-base\n' > "$stack_other_base"
cp "$stack_first" "$stack_other_root/engine-versions/v1/engine/lib/stack.sh"
stack_other_base_sha=$(sha256sum < "$stack_other_base" | cut -c1-64)
cp "$stack_other_base" "$stack_state/src/$stack_other_base_sha"
printf '2026-12-13T03:00:00Z\tk-stack-other\t%s\tlib/stack.sh\t%s\t%s\n' \
  "$stack_other_root/engine-versions/v1/engine" "$stack_other_base_sha" "$stack_first_sha" >> "$stack_state/ledger.tsv"
hotfix_at "$stack_link" "$stack_state" install k-stack-second lib/stack.sh "$stack_fix" "$stack_first" > "$tmp/stack-second-install.out"
[[ "$(tail -n 1 "$stack_state/ledger.tsv" | awk -F '\t' '{print $5}')" == "$stack_base_sha" ]] \
  || { echo 'FAIL: install_stacked_hotfix_follows_pin did not retain the chain root base' >&2; exit 1; }
[[ -f "$stack_state/src/$stack_base_sha" && "$(sha256sum < "$stack_state/src/$stack_base_sha" | cut -c1-64)" == "$stack_base_sha" ]] \
  || { echo 'FAIL: install_stacked_hotfix_follows_pin did not retain the base content' >&2; exit 1; }
[[ -f "$stack_state/src/$stack_first_sha" && "$(sha256sum < "$stack_state/src/$stack_first_sha" | cut -c1-64)" == "$stack_first_sha" ]] \
  || { echo 'FAIL: install_stacked_hotfix_follows_pin did not retain the stacked base content' >&2; exit 1; }
mkdir -p "$stack_root/engine-versions/v2/engine/lib"
cp "$stack_base" "$stack_root/engine-versions/v2/engine/lib/stack.sh"
hotfix_at "$stack_link" "$stack_state" reapply-to "$stack_root/engine-versions/v2/engine" > "$tmp/stack-reapply.out"
[[ "$(cat "$stack_root/engine-versions/v2/engine/lib/stack.sh")" == "$(cat "$stack_fix")" ]] \
  || { echo 'FAIL: install_stacked_hotfix_follows_pin did not reapply the stacked fix' >&2; exit 1; }
echo 'PASS: install_stacked_hotfix_follows_pin'

conflict_root="$tmp/conflict-agent"
conflict_state="$tmp/conflict-state"
conflict_link="$conflict_root/engine-live"
conflict_base="$tmp/conflict-base.sh"
conflict_fix="$tmp/conflict-fix.sh"
conflict_pin="$tmp/conflict-pin.sh"
mkdir -p "$conflict_root/engine-versions/v1/engine/lib"
printf 'echo keep-a\necho middle-base\necho keep-c\n' > "$conflict_base"
printf 'echo keep-a\necho middle-hotfix\necho keep-c\n' > "$conflict_fix"
printf 'echo keep-a\necho middle-upstream\necho keep-c\n' > "$conflict_pin"
cp "$conflict_base" "$conflict_root/engine-versions/v1/engine/lib/conflict.sh"
ln -s engine-versions/v1/engine "$conflict_link"
hotfix_at "$conflict_link" "$conflict_state" install k-conflict lib/conflict.sh "$conflict_fix" "$conflict_base" > "$tmp/conflict-install.out"
mkdir -p "$conflict_root/engine-versions/v2/engine/lib"
cp "$conflict_pin" "$conflict_root/engine-versions/v2/engine/lib/conflict.sh"
conflict_rows=$(wc -l < "$conflict_state/ledger.tsv" | tr -d '[:space:]')
if hotfix_at "$conflict_link" "$conflict_state" reapply-to "$conflict_root/engine-versions/v2/engine" > "$tmp/conflict-merge.out" 2> "$tmp/conflict-merge.err"; then
  echo 'FAIL: pin_conflict_refuses_hotfix_merge accepted the pinned file' >&2
  exit 1
fi
grep -Fq 'k-conflict lib/conflict.sh' "$tmp/conflict-merge.err" \
  || { echo 'FAIL: pin_conflict_refuses_hotfix_merge omitted the key and path' >&2; exit 1; }
grep -Fq 'three-way merge conflicts with the pinned file' "$tmp/conflict-merge.err" \
  || { echo 'FAIL: pin_conflict_refuses_hotfix_merge did not identify the merge conflict' >&2; exit 1; }
[[ "$(cat "$conflict_root/engine-versions/v2/engine/lib/conflict.sh")" == "$(cat "$conflict_pin")" \
  && "$(wc -l < "$conflict_state/ledger.tsv" | tr -d '[:space:]')" == "$conflict_rows" ]] \
  || { echo 'FAIL: pin_conflict_refuses_hotfix_merge changed the pinned file or ledger' >&2; exit 1; }
echo 'PASS: pin_conflict_refuses_hotfix_merge'

merge_root="$tmp/merge-agent"
merge_state="$tmp/merge-state"
merge_link="$merge_root/engine-live"
merge_base="$tmp/merge-base.sh"
merge_fix="$tmp/merge-fix.sh"
merge_pin="$tmp/merge-pin.sh"
merge_expected="$tmp/merge-expected.sh"
mkdir -p "$merge_root/engine-versions/v1/engine/lib"
printf 'echo top-a\necho section-b\necho middle-c\necho section-d\necho bottom-e\n' > "$merge_base"
printf 'echo top-a\necho section-b\necho middle-hotfix\necho section-d\necho bottom-e\n' > "$merge_fix"
printf 'echo top-upstream\necho section-b\necho middle-c\necho section-d\necho bottom-upstream\n' > "$merge_pin"
printf 'echo top-upstream\necho section-b\necho middle-hotfix\necho section-d\necho bottom-upstream\n' > "$merge_expected"
cp "$merge_base" "$merge_root/engine-versions/v1/engine/lib/merge.sh"
ln -s engine-versions/v1/engine "$merge_link"
hotfix_at "$merge_link" "$merge_state" install k-merge lib/merge.sh "$merge_fix" "$merge_base" > "$tmp/merge-install.out"
mkdir -p "$merge_root/engine-versions/v2/engine/lib"
cp "$merge_pin" "$merge_root/engine-versions/v2/engine/lib/merge.sh"
if hotfix_at "$merge_link" "$merge_state" reapply-to "$merge_root/engine-versions/v2/engine" > "$tmp/merge-reapply.out" 2> "$tmp/merge-reapply.err"; then
  :
else
  echo 'FAIL: pin_changes_other_lines_merge_hotfix refused the pinned file' >&2
  exit 1
fi
[[ "$(cat "$merge_root/engine-versions/v2/engine/lib/merge.sh")" == "$(cat "$merge_expected")" ]] \
  || { echo 'FAIL: pin_changes_other_lines_merge_hotfix did not install the merged file' >&2; exit 1; }
merge_pin_sha=$(sha256sum < "$merge_pin" | cut -c1-64)
merge_expected_sha=$(sha256sum < "$merge_expected" | cut -c1-64)
[[ "$(tail -n 1 "$merge_state/ledger.tsv" | awk -F '\t' '{print $5 ":" $6}')" == "$merge_pin_sha:$merge_expected_sha" ]] \
  || { echo 'FAIL: pin_changes_other_lines_merge_hotfix did not record the pinned base and merged fix' >&2; exit 1; }
echo 'PASS: pin_changes_other_lines_merge_hotfix'

mkdir -p "$root/engine-versions/v8/engine/lib"
printf 'echo main\n' > "$root/engine-versions/v8/engine/lib/a.sh"
printf '2026-12-13T20:38:51Z\tk4\t%s\tlib/a.sh\t%s\t%s\n' "$tmp/scratch/engine-versions/s1/engine" "$base_sha" "$fix_sha" >> "$state/ledger.tsv"
hotfix reapply-to "$root/engine-versions/v8/engine" > "$tmp/foreign.out"
[[ "$(cat "$root/engine-versions/v8/engine/lib/a.sh")" == 'echo fix' ]] \
  || { echo 'FAIL: a newer row for another engine-versions tree hid this tree'"'"'s row' >&2; exit 1; }

printf 'zf-live-hotfix.test.sh: install, reapply, stacked hotfixes, pin merges, retirement, conflicts, foreign rows, missing and empty ledgers, and hardlink refusal PASS\n'
