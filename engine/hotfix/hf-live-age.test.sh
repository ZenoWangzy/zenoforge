#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
p=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
t="$TMPDIR/hf-live-age"
mkdir -p "$t/bin" "$t/state" "$t/agent"

cat > "$t/bin/gh" <<'SH'
#!/usr/bin/env bash
[[ -z ${GH_TOKEN+x} ]]
[[ $1 == pr && $2 == view ]]
case "$3" in
  900) printf '%s\n' '{"state":"CLOSED","mergedAt":"2026-01-01T01:00:00Z"}' ;;
  901) printf '%s\n' '{"state":"CLOSED","mergedAt":"2026-01-01T02:00:00Z"}' ;;
  902) printf '%s\n' '{"state":"CLOSED","mergedAt":"2026-01-01T03:00:00Z"}' ;;
  101|202) printf '%s\n' '{"state":"OPEN","mergedAt":null}' ;;
  303) printf '%s\n' '{"state":"CLOSED","mergedAt":null}' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$t/bin/gh"

ledger="$t/state/ledger.tsv"
row() { printf '%s\t%s\tengine\tfile.py\tbase\tfix\n' "$1" "$2" >> "$ledger"; }
events="$t/agent/hotfix-live.jsonl"
event() { jq -cn --argjson pr "$1" --arg at "$2" '{kind:"hotfix-live",pr:$pr,at:$at}' >> "$events"; }
event 900 2026-01-01T00:00:00Z
event 901 2026-01-01T00:00:00Z
event 902 2026-01-01T00:00:00Z
event 101 2026-01-01T06:30:00Z
row 2026-01-01T02:00:00Z pr202
row 2026-01-01T02:10:00Z pr202-on-main
row 2026-01-01T02:20:00Z pr202-stage
row 2026-01-01T01:00:00Z pr303
row 2026-01-01T01:10:00Z pr303-on-main

queue="$t/queue.tsv"
printf 'existing\n' > "$queue"
rc=0
output=$(PATH="$t/bin:$PATH" GH_TOKEN=fixture AGENT_HOME="$t/agent" ZF_HOTFIX_STATE="$t/state" HF_NOW=1767261600 \
  HF_LIVE_QUEUE_FILE="$queue" bash "$p/hf-live-age.sh") || rc=$?
[[ $rc == 1 ]]
[[ $output == *'warning=180 min'* && $output == *'escalation=360 min'* ]]
[[ $output == *'ALERT PR #101 age=210 min (3h30m); ledger_rows=1'* ]]
[[ $output != *'queue-first PR #101'* ]]
[[ $output == *'ALERT PR #202 age=480 min (8h00m); ledger_rows=3'* ]]
[[ $output == *'SUGGEST queue-first PR #202 age=480 min (8h00m); ledger_rows=3'* ]]
[[ $output == *'ALERT PR #303 age=540 min (9h00m); ledger_rows=2'* ]]
[[ $output == *'SUGGEST retire PR #303 age=540 min (9h00m); ledger_rows=2'* ]]
[[ $output != *'ALERT PR #900'* ]]
[[ $(cat "$queue") == existing ]]
printf 'hf-live-age.test.sh: historical p90, first alert, queue-first suggestion, and closed-PR retirement suggestion PASS\n'
