#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

root="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
repo="$test_env_root/repo"
checker="$root/engine/check-commit-messages.sh"
mkdir -p "$repo/packages/fruit/src" "$repo/packages/vegetable/src" "$repo/packages/area-a/src"
git -C "$repo" init -q -b main
git -C "$repo" config user.name fixture
git -C "$repo" config user.email fixture@example.invalid
printf 'export const fruit = 1;\n' > "$repo/packages/fruit/src/index.ts"
printf 'export const vegetable = 1;\n' > "$repo/packages/vegetable/src/index.ts"
printf 'const pool = new AgentPool();\n' > "$repo/packages/area-a/src/hermes-route.ts"
git -C "$repo" add .
git -C "$repo" commit -qm base
base_sha="$(git -C "$repo" rev-parse HEAD)"

printf 'export const fruit = 2;\n' > "$repo/packages/fruit/src/index.ts"
git -C "$repo" commit -qam fruit
fruit_sha="$(git -C "$repo" rev-parse HEAD)"
(cd "$repo" && bash "$checker" "$base_sha..$fruit_sha")

printf 'export const vegetable = 2;\n' > "$repo/packages/vegetable/src/index.ts"
git -C "$repo" commit -qam vegetable
vegetable_sha="$(git -C "$repo" rev-parse HEAD)"
(cd "$repo" && bash "$checker" "$base_sha..$vegetable_sha")
echo 'ok - separate commits may touch different single package roots in one range'

printf 'export const fruitExtra = 1;\n' > "$repo/packages/fruit/src/extra.ts"
printf 'export const vegetableExtra = 1;\n' > "$repo/packages/vegetable/src/extra.ts"
git -C "$repo" add .
git -C "$repo" commit -qm two-roots
two_roots_sha="$(git -C "$repo" rev-parse HEAD)"
if (cd "$repo" && bash "$checker" "$vegetable_sha..$two_roots_sha") > "$test_env_root/two-roots.out" 2>&1; then
  echo 'not ok - one commit touching two package roots was accepted' >&2
  exit 1
fi
grep -Fq 'multiple package roots: packages/fruit, packages/vegetable' "$test_env_root/two-roots.out"

printf 'const pool = undefined;\n' > "$repo/packages/area-a/src/hermes-route.ts"
areas=(a b c d e)
for ((i = 1; i <= 123; i++)); do
  area="$(( (i - 1) % 5 ))"
  area_name="area-${areas[$area]}"
  mkdir -p "$repo/packages/$area_name/src"
  printf 'export const fixture%s = %s;\n' "$i" "$i" > "$repo/packages/$area_name/src/fixture-$i.ts"
done
git -C "$repo" add .
git -C "$repo" commit -qm recorded-multi-package-overwrite
incident_sha="$(git -C "$repo" rev-parse HEAD)"
changed_count="$(git -C "$repo" diff-tree --no-commit-id --name-only -r --no-renames "$incident_sha" | wc -l | tr -d '[:space:]')"
[[ "$changed_count" == 124 ]] || { printf 'not ok - incident fixture changed %s paths, expected 124\n' "$changed_count" >&2; exit 1; }
if (cd "$repo" && bash "$checker" "$two_roots_sha..$incident_sha") > "$test_env_root/incident.out" 2>&1; then
  echo 'not ok - recorded 124-file overwrite across five package roots was accepted' >&2
  exit 1
fi
for area_name in area-a area-b area-c area-d area-e; do
  grep -Fq "packages/$area_name" "$test_env_root/incident.out"
done
echo 'ok - recorded 124-file AgentPool overwrite across five package roots is refused'
