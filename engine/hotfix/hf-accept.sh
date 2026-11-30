#!/usr/bin/env bash
set -uo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$here/../config.sh"
[[ ${HF_SKIP_ACCEPT:-} == 1 ]] && { echo 'hf-accept: skipped (HF_SKIP_ACCEPT=1; the next install runs it)'; exit 0; }
config=$(zf_config_file hotfix.json) || config=
if [[ -n $config ]]; then
  data=$(zf_config_choices hotfix.json "$config" acceptance.person acceptance.target acceptance.target_env) || { echo 'hf-accept: invalid hotfix.json' >&2; exit 1; }
fi
# The engine's shipped default hotfix.json carries other seams' keys: without an acceptance key the legacy
# acceptance path stays reachable. A config-root or pack file still selects the seam as before.
if [[ -n $config && $config == "${ZF_ENGINE_DIR%/}/hotfix.json" ]]; then
  jq -e . <<<"$data" >/dev/null 2>&1 || { echo 'hf-accept: invalid hotfix.json' >&2; exit 1; }
  jq -e 'type == "object" and has("acceptance")' <<<"$data" >/dev/null 2>&1 || config=
fi
if [[ -n $config ]]; then
  # The command is an argument vector, never evaluated as shell code.
  if ! jq -e '.acceptance | (.command | type == "array" and length > 0 and all(.[]; type == "string" and length > 0 and (contains("\n") | not))) and (.person | type == "string" and length > 0) and (.target | type == "string" and length > 0) and ((.target_env // "") | type == "string" and (length == 0 or test("^[A-Za-z_][A-Za-z0-9_]*$"))) and ((.repo_env // "") | type == "string" and (length == 0 or test("^[A-Za-z_][A-Za-z0-9_]*$")))' <<<"$data" >/dev/null; then
    echo 'hf-accept: configure acceptance command, person and target in hotfix.json' >&2; exit 1
  fi
  mapfile -t command < <(jq -r '.acceptance.command[]' <<<"$data")
  person=$(jq -r '.acceptance.person' <<<"$data")
  target=$(jq -r '.acceptance.target' <<<"$data")
  target_env=$(jq -r '.acceptance.target_env // ""' <<<"$data")
  repo_env=$(jq -r '.acceptance.repo_env // ""' <<<"$data")
  repo=$ZF_REPO_DIR
  [[ -z $repo_env ]] || repo=${!repo_env:-$repo}
  if [[ -n $target_env ]] && ! jq -e '.acceptance.target? != null' "$AGENT_HOME/hotfix.json" >/dev/null 2>&1; then
    target=${!target_env:-$target}
  fi
else
  # The legacy pack uses VECTA_REPO_DIR, defaulting to the live checkout.
  repo=${VECTA_REPO_DIR:-$AGENT_HOME/checkout}
fi
log=${HF_ACCEPT_LOG:-$AGENT_HOME/logs/hf-accept-$(date -u +%Y%m%dT%H%M%SZ).log}
resolved_repo=$repo
if physical_repo=$(cd -- "$repo" 2>/dev/null && pwd -P); then resolved_repo=$physical_repo; fi
live_checkout=
if physical_checkout=$(cd -- "$AGENT_HOME/checkout" 2>/dev/null && pwd -P); then live_checkout=$physical_checkout; fi
if ! harness_head=$(git -C "$repo" rev-parse HEAD 2>/dev/null); then harness_head=; fi
printf 'harness_path=%s\nharness_head=%s\n' "$resolved_repo" "$harness_head" > "$log"
record_attempt() {
  local rc=$1 set_name=${2:-${HF_ACCEPT_SET:-full}}
  jq -cn --arg at "$(date -u +%FT%TZ)" --argjson rc "$rc" --arg set "$set_name" --arg log "$log" \
    --arg harness_path "$resolved_repo" --arg harness_head "$harness_head" \
    '{at:$at,rc:$rc,set:$set,log:$log,harness_path:$harness_path,harness_head:$harness_head}' \
    >> "$AGENT_HOME/hf-demo-accept.jsonl"
}
refuse_acceptance() {
  local message=$1
  echo "hf-accept: $message" >&2
  printf 'hf-accept: %s\n' "$message" >> "$log"
  record_attempt 3 "${HF_ACCEPT_SET:-full}-refused"
  exit 3
}
resolved_vecta_repo=
if [[ -n ${VECTA_REPO_DIR:-} ]] && physical_vecta_repo=$(cd -- "$VECTA_REPO_DIR" 2>/dev/null && pwd -P); then resolved_vecta_repo=$physical_vecta_repo; fi
if [[ ${HF_ACCEPT_SET:-full} == demo && -n $live_checkout && ( $resolved_repo == "$live_checkout" || $resolved_vecta_repo == "$live_checkout" ) ]]; then
  refuse_acceptance "refusing demo acceptance from the live checkout: $live_checkout"
fi
if [[ ${HF_ACCEPT_SET:-full} == demo && -z ${HF_HARNESS_SHA:-} ]]; then
  refuse_acceptance 'refusing demo acceptance without HF_HARNESS_SHA'
fi
if [[ -n ${HF_HARNESS_SHA+x} && ( -z $harness_head || $harness_head != "$HF_HARNESS_SHA" ) ]]; then
  refuse_acceptance "refusing harness SHA mismatch at $resolved_repo (expected '$HF_HARNESS_SHA', found '${harness_head:-unavailable}')"
fi
if [[ -z $config ]]; then
  if legacy=$(pack_file hotfix/hf-accept.sh); then
    # A pinned legacy run must use the same repository whose HEAD was checked.
    if [[ -n ${HF_HARNESS_SHA+x} ]]; then export VECTA_REPO_DIR=$repo; fi
    exec bash "$legacy" "$@"
  fi
  echo 'hf-accept: configure acceptance in hotfix.json' >&2; exit 1
fi
(cd "$repo" && "${command[@]}" --target "$target") >> "$log" 2>&1
rc=$?
tail -n 1 "$log"; echo "hf-accept: rc=$rc (0 accept, 1 regression, 2 hold) log=$log"
record_attempt "$rc"
if ((rc == 0)) && [[ -n ${HF_ISSUE:-} ]]; then
  pr=${HF_PR:-null}; [[ $pr =~ ^[0-9]+$ ]] || pr=null; at=$(date -u +%FT%TZ)
  for issue in $HF_ISSUE; do
    [[ $issue =~ ^[0-9]+$ ]] || continue
    jq -cn --argjson issue "$issue" --argjson pr "$pr" --arg sha "${HF_SHA:-}" --arg at "$at" --arg person "$person" \
      --arg harness_path "$resolved_repo" --arg harness_head "$harness_head" \
      '{kind:"hotfix-live",issue:$issue,pr:$pr,sha:$sha,at:$at,accepted_by:$person,harness_path:$harness_path,harness_head:$harness_head}' \
      >> "$AGENT_HOME/hotfix-live.jsonl"
  done
fi
exit "$rc"
