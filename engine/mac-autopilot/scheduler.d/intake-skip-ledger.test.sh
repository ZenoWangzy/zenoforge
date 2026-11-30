#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
trap 'rm -rf -- "$test_env_root"' EXIT

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
A="$test_env_root/intake-skip-ledger"
mkdir -p "$A"
source "$script_dir/intake-steps.sh"

intake_skip_ledger_load
intake_skip_ledger_record 104 intake-capacity ready-buffer-full slot-free 100
intake_skip_ledger_record 105 intake-capacity ready-buffer-full slot-free 200
intake_skip_ledger_save

ledger="$A/intake-skip-ledger.jsonl"
jq -s -e 'length == 2 and any(.[]; .issue == 104 and .gate == "intake-capacity" and .reason == "ready-buffer-full" and .next_check == "slot-free") and any(.[]; .issue == 105 and .gate == "intake-capacity" and .reason == "ready-buffer-full" and .next_check == "slot-free")' "$ledger" >/dev/null

rows=$'105\tpr\tnewer\t[]\t-\t2026-11-30T00:00:00Z\t200\n201\tpr\tfresh\t[]\t-\t2026-11-30T00:00:00Z\t50\n104\tpr\tolder\t[]\t-\t2026-11-30T00:00:00Z\t100'
ordered="$(intake_skip_ledger_reorder_rows "$rows")"
[[ "$(cut -f1 <<<"$ordered" | paste -sd, -)" == '104,105,201' ]]

intake_skip_ledger_remove 104
intake_skip_ledger_save
ordered="$(intake_skip_ledger_reorder_rows "$rows")"
[[ "$(cut -f1 <<<"$ordered" | paste -sd, -)" == '105,201,104' ]]

intake_skip_ledger_record 104 intake-capacity ready-buffer-full slot-free 100
intake_skip_ledger_save
candidate_file="$A/candidates.tsv"
printf '%s\n' "$(head -n 1 <<<"$rows")" > "$candidate_file"
intake_skip_ledger_reorder_file "$candidate_file"
jq -s -e 'length == 2 and any(.[]; .issue == 104)' "$ledger" >/dev/null
intake_skip_ledger_reconcile_file "$candidate_file"
jq -s -e 'length == 1 and .[0].issue == 105' "$ledger" >/dev/null
