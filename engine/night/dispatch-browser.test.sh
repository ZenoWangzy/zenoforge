#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
dispatch_setup="$(sed -n -e '/^BROWSER_WRAPPER_DEFAULT=/p' -e '/^export BROWSER=/p' "$script_dir/dispatch.sh")"
default_home="$test_env_root/default-home"
override_home="$test_env_root/override-home"

default_browser="$(env -u ZF_BROWSER_WRAPPER HOME="$default_home" bash -c "$dispatch_setup; printf '%s' \"\$BROWSER\"")"
[[ "$default_browser" == "$default_home/.local/bin/vecta-browser" ]] || {
  printf 'dispatch-browser.test.sh: default wrapper was %s\n' "$default_browser" >&2
  exit 1
}

override_browser="$(env ZF_BROWSER_WRAPPER=other-wrapper HOME="$override_home" bash -c "$dispatch_setup; printf '%s' \"\$BROWSER\"")"
[[ "$override_browser" == "$override_home/.local/bin/other-wrapper" ]] || {
  printf 'dispatch-browser.test.sh: configured wrapper was %s\n' "$override_browser" >&2
  exit 1
}

printf '%s\n' 'dispatch-browser.test.sh: pass'
