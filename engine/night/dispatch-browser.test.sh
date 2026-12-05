#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
dispatch_setup="$(sed -n -e '/^if .*ZF_BROWSER_WRAPPER.*; then$/,/^fi$/p' -e '/^export ZF_AUTOMATION=/p' "$script_dir/dispatch.sh")"
default_home="$test_env_root/default-home"
override_home="$test_env_root/override-home"

caller_browser="/caller/bin/browser"
preserved_browser="$(env -u ZF_BROWSER_WRAPPER BROWSER="$caller_browser" HOME="$default_home" bash -c "$dispatch_setup; printf '%s' \"\$BROWSER\"")"
[[ "$preserved_browser" == "$caller_browser" ]] || {
  printf 'dispatch-browser.test.sh: caller browser was %s\n' "$preserved_browser" >&2
  exit 1
}

unset_browser="$(env -u ZF_BROWSER_WRAPPER -u BROWSER HOME="$default_home" bash -c "$dispatch_setup; if [[ -v BROWSER ]]; then printf 'set:%s' \"\$BROWSER\"; else printf 'unset'; fi")"
[[ "$unset_browser" == unset ]] || {
  printf 'dispatch-browser.test.sh: unset browser became %s\n' "$unset_browser" >&2
  exit 1
}

override_browser="$(env ZF_BROWSER_WRAPPER=other-wrapper HOME="$override_home" bash -c "$dispatch_setup; printf '%s' \"\$BROWSER\"")"
[[ "$override_browser" == "$override_home/.local/bin/other-wrapper" ]] || {
  printf 'dispatch-browser.test.sh: configured wrapper was %s\n' "$override_browser" >&2
  exit 1
}

printf '%s\n' 'dispatch-browser.test.sh: pass'
