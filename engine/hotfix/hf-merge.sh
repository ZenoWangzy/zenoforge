#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib.d/transport.sh"
unset GH_TOKEN
# --image-lane moves the gate to after the deploy (#4622): no pre-merge acceptance
# record, and the merged SHA is handed to hf-release.sh immediately, detached --
# an image-lane PR must never sit merged-but-undeployed while the owner waits
# for green main CI. Without the flag the container-patch fallback keeps its
# pre-merge acceptance bar unchanged.
image_lane=0
if [[ $# == 1 && $1 =~ ^[0-9]+$ ]]; then
  pr=$1
elif [[ $# == 3 && $1 == --image-lane && $2 =~ ^[0-9]+$ && $3 =~ ^[0-9]+$ ]]; then
  image_lane=1 pr=$2 anchor=$3
else
  echo 'usage: hf-merge.sh <pr-number> | hf-merge.sh --image-lane <pr-number> <anchor-issue>' >&2
  exit 2
fi
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$here/../config.sh" # deploy.env: a clean environment still sees the deployment's unit prefix
coord_source_if_enabled
source "$here/../land-admit.sh"
# Same setting lib.sh resolves; this script runs without sourcing it.
UNIT_PREFIX_TRANSIENT="${ZF_UNIT_PREFIX:-zf}"
info=$(gh pr view "$pr" --json title,labels,state,headRefOid,body,statusCheckRollup,url)
jq -e '.state == "OPEN" and any(.labels[]; .name == "hotfix")' <<<"$info" >/dev/null || { echo 'hf-merge: open PR with hotfix label required' >&2; exit 1; }
head_sha=$(jq -r '.headRefOid // empty' <<<"$info")
[[ "$head_sha" =~ ^[0-9a-f]{40,64}$ ]] || { echo 'hf-merge: cannot read current PR head SHA' >&2; exit 1; }
if [[ "$image_lane" != 1 ]]; then
  PR_BODY=$(jq -r '.body // ""' <<<"$info") PR_HEAD_SHA="$head_sha" \
    PR_NUMBER="$pr" PR_CHANGED_FILES="$(gh pr view "$pr" --json files -q '.files[].path')" node "$here/validate-acceptance.mjs"
fi

# The aggregate gate is the merge bar. --latest-checks is the shared reader:
# per check name on the current head it drops SKIPPED rows (#4687) and keeps
# the newest run, so an older success cannot hide a newer failure (#4632).
checks=$(node "$here/../ci/pr-required-aggregate.mjs" --latest-checks \
  <<<"$(jq -c '{headRefOid, statusCheckRollup}' <<<"$info")") \
  || { echo 'hf-merge: cannot select current required check results' >&2; exit 1; }

# Required PR checks are the source of truth for both lanes. The container-patch
# lane's acceptance is validated above from the current PR body (validate-acceptance.mjs);
# the image lane proves acceptance after the deploy.
required_checks_file="$(zf_config_file mac-autopilot/required-pr-checks.json)" \
  || { echo 'hf-merge: required checks configuration is unavailable' >&2; exit 1; }
while IFS= read -r check; do
  conclusion=$(jq -r --arg name "$check" \
    '[.statusCheckRollup[]? | select(.name == $name)] | last | .conclusion // empty' <<<"$checks")
  [[ "$conclusion" == SUCCESS ]] || {
    echo "hf-merge: required check '$check' has not passed on the current head" >&2
    exit 1
  }
done < <(jq -r '.required[]' "$required_checks_file")

title=$(jq -r '.title' <<<"$info")
repo=$(jq -r '.url // ""' <<<"$info" | sed -nE 's#^https://[^/]+/([^/]+/[^/]+)/pull/[0-9]+$#\1#p')
if coord_lane_run merge "${ZF_COORD_MERGE_LANE_WAIT_SECONDS:-${MERGE_LOCK_WAIT_SECONDS:-4200}}" \
    land_merge_pr "$pr" "$head_sha" --repo "$repo" --subject "$title [hotfix] (#$pr)"; then
  :
else
  merge_lane_status=$?
  echo "hf-merge: merge lane operation failed status=$merge_lane_status" >&2
  exit "$merge_lane_status"
fi

if [[ "$image_lane" == 1 ]]; then
  gate_wait="${HF_RELEASE_GATE_WAIT_SECONDS:-7200}"
  systemd-run --user --unit "${UNIT_PREFIX_TRANSIENT}-hf-release-$pr" --collect --slice="${ZF_RELEASE_SLICE:-zf-release.slice}" \
    -E PATH -E https_proxy -E HTTPS_PROXY -E http_proxy -E HTTP_PROXY -E no_proxy -E NO_PROXY -E ALL_PROXY -E NODE_USE_ENV_PROXY \
    -p WorkingDirectory="$PWD" -p "RuntimeMaxSec=$((gate_wait + 900))" \
    "$here/hf-release.sh" "$pr" "$anchor" || {
      echo "hf-merge: #$pr merged but hf-release could not start; a merged image-lane PR must not stay undeployed -- rerun now:" >&2
      echo "  engine/hotfix/hf-release.sh $pr $anchor" >&2
      exit 1
    }
  echo "hf-merge: #$pr merged; hf-release.sh $pr $anchor waits for green main CI in unit ${UNIT_PREFIX_TRANSIENT}-hf-release-$pr"
fi
