#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/journal-diagnostic"
mkdir -p "$fixture/bin"
export JOURNAL_DIAGNOSTIC_UNIT=zenoforge-agent.service
export JOURNAL_DIAGNOSTIC_FULL_FIXTURE="$here/fixtures/journal-diagnostic-full.ndjson"
export JOURNAL_DIAGNOSTIC_UNIT_FIXTURE="$here/fixtures/journal-diagnostic-unit.ndjson"
export JOURNAL_DIAGNOSTIC_CALLS="$fixture/calls.log"

cat > "$fixture/bin/journalctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$JOURNAL_DIAGNOSTIC_CALLS"
if [[ " $* " == *" -u $JOURNAL_DIAGNOSTIC_UNIT "* ]]; then
  cat "$JOURNAL_DIAGNOSTIC_UNIT_FIXTURE"
else
  cat "$JOURNAL_DIAGNOSTIC_FULL_FIXTURE"
fi
SH
chmod +x "$fixture/bin/journalctl"
export PATH="$fixture/bin:$PATH"

jq -s -e \
  'any(.[]; ._PID == "7314" and .MESSAGE == "final rejection: upstream unavailable"
    and ._SYSTEMD_UNIT == null and ._SYSTEMD_USER_UNIT == null)' \
  "$JOURNAL_DIAGNOSTIC_FULL_FIXTURE" >/dev/null || {
  printf '%s\n' 'journal diagnostic full fixture must contain the untagged process line' >&2
  exit 1
}
jq -s -e \
  'all(.[]; .MESSAGE != "final rejection: upstream unavailable")' \
  "$JOURNAL_DIAGNOSTIC_UNIT_FIXTURE" >/dev/null || {
  printf '%s\n' 'journal diagnostic unit fixture must omit the untagged process line' >&2
  exit 1
}

result="$(python3 "$here/journal-diagnostic.py" --unit "$JOURNAL_DIAGNOSTIC_UNIT" \
  --pid 7314 --since 1790000100 --until 1790000103)"
jq -e --arg unit "$JOURNAL_DIAGNOSTIC_UNIT" \
  '.unit == $unit and .pid == 7314 and (.evidence | length) == 2' <<< "$result" >/dev/null || {
  printf 'journal diagnostic did not return both PID-correlated rows: %s\n' "$result" >&2
  exit 1
}
jq -e 'any(.evidence[]; .timestamp_us == 1790000101000000 and .pid == 7314
  and .systemd_unit == null and .missing_from_unit_filter
  and (.timestamp | type == "string")
  and .message == "final rejection: upstream unavailable")' <<< "$result" >/dev/null || {
  printf 'journal diagnostic did not report the untagged full-journal line: %s\n' "$result" >&2
  exit 1
}
jq -e 'any(.evidence[]; .timestamp_us == 1790000100000000 and .pid == 7314
  and .systemd_unit == "zenoforge-agent.service" and (.missing_from_unit_filter | not))' \
  <<< "$result" >/dev/null || {
  printf 'journal diagnostic did not preserve the unit-tagged comparison row: %s\n' "$result" >&2
  exit 1
}
jq -e 'all(.evidence[]; .pid == 7314 and .timestamp_us >= 1790000100000000
  and .timestamp_us <= 1790000103000000)' <<< "$result" >/dev/null || {
  printf 'journal diagnostic returned evidence outside the requested PID/time window: %s\n' "$result" >&2
  exit 1
}
grep -Fq -- '-u zenoforge-agent.service' "$JOURNAL_DIAGNOSTIC_CALLS" || {
  printf '%s\n' 'journal diagnostic did not collect the unit-filtered comparison' >&2
  exit 1
}
grep -Fq -- '--since @1790000100 --until @1790000103' "$JOURNAL_DIAGNOSTIC_CALLS" || {
  printf '%s\n' 'journal diagnostic did not bound both journal reads by time' >&2
  exit 1
}
grep -Fq -- '_PID=7314' "$JOURNAL_DIAGNOSTIC_CALLS" || {
  printf '%s\n' 'journal diagnostic did not query rows for the process PID' >&2
  exit 1
}
