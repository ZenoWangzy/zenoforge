#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fail() { echo "land-pr.test.sh: $*" >&2; exit 1; }
f="$test_env_root/land"; mkdir -p "$f/bin"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
git init -q -b main "$f/repo"
echo base > "$f/repo/file"
git -C "$f/repo" add file
git -C "$f/repo" commit -q -m base
before="$(git -C "$f/repo" rev-parse HEAD)"
cat > "$f/bin/gh" <<'SH'
#!/usr/bin/env bash
echo gh-called >> "$GH_CALLS"
exit 99
SH
chmod +x "$f/bin/gh"
export GH_CALLS="$f/gh.calls" PATH="$f/bin:$PATH"
bash "$script_dir/land-pr.sh" "$f/repo" 7 "$before" title "$f/report.md" "$before"
[[ "$(head -1 "$f/report.md")" == 'FAILED not eligible for the direct-main lane; PR remains open for merge lane' ]] || fail 'retired lane did not report refusal'
[[ "$(git -C "$f/repo" rev-parse HEAD)" == "$before" ]] || fail 'retired lane changed the target checkout'
[[ ! -e "$f/gh.calls" ]] || fail 'retired lane changed PR state'
echo 'land-pr.test.sh: PASS'
