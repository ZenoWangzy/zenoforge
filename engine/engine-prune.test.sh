#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
cleanup_engine_prune_test() {
  [[ -z "${held_pid:-}" ]] || kill "$held_pid" 2>/dev/null || true
  [[ -z "${held_stage_pid:-}" ]] || kill "$held_stage_pid" 2>/dev/null || true
  chmod -R u+w -- "$test_env_root" 2>/dev/null || :
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_engine_prune_test EXIT
fail() { printf 'engine-prune.test.sh: %s\n' "$*" >&2; exit 1; }

home="$test_env_root/prune-host"
versions="$home/engine-versions"
configs="$test_env_root/prune-state/engine-pin-configs"
sha() { local s; printf -v s '%40s' ''; printf '%s' "${s// /$1}"; }
make_version() {
  mkdir -p "$versions/$1/engine"
  printf 'payload\n' > "$versions/$1/engine/file"
  printf 'zenoforge_sha=%s\n' "$(sha "$2")" > "$versions/$1/BUILD-INFO"
  touch -d "$3" "$versions/$1"
}
make_config() {
  mkdir -p "$configs/$(sha "$1")"
  printf '{}\n' > "$configs/$(sha "$1")/build.json"
  touch -d "$2" "$configs/$(sha "$1")"
}
make_version live a '2020-01-05'
make_version rollback b '2020-01-04'
make_version held c '2020-01-03'
make_version old-1 d '2020-01-01'
make_version old-2 e '2020-01-02'
for n in 1 2 3 4 5; do make_version "new-$n" f "2021-01-0$n"; done
mkdir -p "$versions/.pin-eval.keep" "$versions/.build.fresh"
for s in .build.old .build.held .pin-build.old .pin-artifact.old .pin-eval.old; do
  mkdir -p "$versions/$s"
  printf 'payload\n' > "$versions/$s/file"
  touch -d '2020-01-01' "$versions/$s"
done
(cd "$versions/.build.held" && exec sleep 300) &
held_stage_pid=$!
ln -s "engine-versions/live/engine" "$home/engine-live"
printf '{"old_id":"x","new_id":"y"}\n{"old_id":"rollback","new_id":"live","old_engine_target":"engine-versions/rollback/engine"}\n' \
  > "$versions/.swap-history.jsonl"
: > "$versions/.failed-zzz"
(cd "$versions/held/engine" && exec sleep 300) &
held_pid=$!
make_config a '2020-01-05'
make_config d '2020-01-01'
make_config e '2020-01-02'
for n in 1 2 3 4 5; do make_config "$n" "2021-01-0$n"; done

run_prune() { bash "$here/engine-prune.sh" --versions "$versions" --configs "$configs" --link "$home/engine-live" "$@"; }

before=$(find "$versions" "$configs" | sort)
out=$(run_prune --dry-run)
[[ "$(find "$versions" "$configs" | sort)" == "$before" ]] || fail 'dry-run removed something'
[[ "$out" == *'would-remove version old-1 '* && "$out" == *'would-remove version old-2 '* ]] || fail "dry-run did not list the old versions: $out"
[[ "$out" == *'would-remove config '"$(sha d)"* && "$out" == *'would-remove config '"$(sha e)"* ]] || fail "dry-run did not list the old configs: $out"
for s in .build.old .pin-build.old .pin-artifact.old .pin-eval.old; do
  [[ "$out" == *"would-remove staging $s "* ]] || fail "dry-run did not list stale staging $s: $out"
done
[[ "$out" == *'engine-prune: dry-run candidates=8 bytes='* ]] || fail "dry-run summary missing: $out"

out=$(run_prune)
for kept in live rollback held new-1 new-2 new-3 new-4 new-5 .pin-eval.keep .build.fresh .build.held; do
  [[ -d "$versions/$kept" ]] || fail "removed protected version $kept"
done
for gone in old-1 old-2; do [[ ! -e "$versions/$gone" ]] || fail "kept old version $gone"; done
[[ -f "$versions/.swap-history.jsonl" && -e "$versions/.failed-zzz" ]] || fail 'removed a non-version file'
[[ -d "$configs/$(sha a)" ]] || fail 'removed the live pin config'
for n in 1 2 3 4 5; do [[ -d "$configs/$(sha "$n")" ]] || fail "removed newest config $n"; done
[[ ! -e "$configs/$(sha d)" && ! -e "$configs/$(sha e)" ]] || fail 'kept old configs'
for gone in .build.old .pin-build.old .pin-artifact.old .pin-eval.old; do [[ ! -e "$versions/$gone" ]] || fail "kept stale staging $gone"; done
[[ "$out" == *'engine-prune: candidates=8 bytes='* ]] || fail "summary missing: $out"
