#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$engine/coord/place.sh"

fail() { printf 'place.test.sh: %s\n' "$*" >&2; exit 1; }

[[ "$(coord_place_rank host-a issue-7)" == 467089508 ]] || fail 'rank does not use cksum(host + key)'
coord_place_staggered 0 0 || fail 'rank zero waited'
if coord_place_staggered 2 1; then fail 'rank two started before two visible ticks'; fi
coord_place_staggered 2 2 || fail 'rank two did not start after two visible ticks'

caps='{"os":"linux","arch":"x86_64","runner":"systemd","timers":"systemd","wsl":false,"cpus":8,"mem_mb":16384,"cli":{"codex":"ok","claude":"missing"}}'
coord_place_requirements_met "$caps" '{"labels":[{"name":"needs:os=linux"},{"name":"needs:mem>=16g"}]}' || fail 'matching platform and memory labels were rejected'
if coord_place_requirements_met "$caps" '{"labels":[{"name":"needs:cli=claude"}]}' ; then fail 'missing CLI capability was accepted'; fi
coord_place_requirements_met "$caps" '{"requires":{"os":["linux"],"cli":["codex"],"mem_mb":8192}}' || fail 'matching requires object was rejected'
if coord_place_requirements_met "$caps" '{"labels":[{"name":"needs:unknown=value"}]}' ; then fail 'unknown capability requirement was accepted'; fi
status='{"proto":1,"host":"host-a","instance":"instance-a","heartbeat_at":100,"draining":false,"caps":{"os":"linux","cli":{}},"quota":{"providers":{"codex":{"account":"acct-a","state":"cooling","until":200}}}}'
coord_place_status_valid "$status" host-a || fail 'valid capability and quota status was rejected'
if coord_place_status_valid "$(jq -c '.quota.providers.codex.state = "invalid"' <<<"$status")" host-a; then fail 'unknown quota state was accepted'; fi

source "$engine/coord-off.sh"
[[ "$(coord_place_candidate '{"number":7}' implement)" == eligible ]] || fail 'coordination-off placement was not eligible'

printf 'place.test.sh: PASS\n'
