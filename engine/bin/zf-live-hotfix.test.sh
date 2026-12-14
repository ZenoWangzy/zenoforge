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

hotfix() {
  ZF_ENGINE_LIVE_LINK="$link" ZF_HOTFIX_STATE="$state" bash "$here/zf-live-hotfix" "$@"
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
[[ "$(cat "$root/engine-versions/v6/engine/lib/a.sh")" == 'echo main' \
  && "$(wc -l < "$state/ledger.tsv" | tr -d '[:space:]')" == "$rows_before" ]] \
  || { echo 'FAIL: candidate hardlink refusal changed the file or ledger' >&2; exit 1; }

other="$tmp/factory/engine-versions/f1/engine"
mkdir -p "$other/lib"
printf 'echo base\n' > "$other/lib/a.sh"
ZF_HOTFIX_STATE="$state" bash "$here/zf-live-hotfix" reapply-to "$other" > "$tmp/other-home.out" 2> "$tmp/other-home.err" \
  || { echo 'FAIL: reapply-to refused on rows recorded for another engine-versions tree' >&2; exit 1; }
[[ "$(cat "$other/lib/a.sh")" == 'echo base' ]] \
  || { echo 'FAIL: reapply-to applied a hotfix recorded for another engine-versions tree' >&2; exit 1; }

mkdir -p "$root/engine-versions/v8/engine/lib"
printf 'echo main\n' > "$root/engine-versions/v8/engine/lib/a.sh"
printf '2026-12-13T20:38:51Z\tk4\t%s\tlib/a.sh\t%s\t%s\n' "$tmp/scratch/engine-versions/s1/engine" "$base_sha" "$fix_sha" >> "$state/ledger.tsv"
hotfix reapply-to "$root/engine-versions/v8/engine" > "$tmp/foreign.out"
[[ "$(cat "$root/engine-versions/v8/engine/lib/a.sh")" == 'echo fix' ]] \
  || { echo 'FAIL: a newer row for another engine-versions tree hid this tree'"'"'s row' >&2; exit 1; }

printf 'zf-live-hotfix.test.sh: install, reapply, landing, retirement, conflict, foreign rows, missing and empty ledgers, and install/candidate hardlink refusal PASS\n'
