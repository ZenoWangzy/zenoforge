# Daily performance mail localization

## Incident and root cause

The founder's daily performance mail was refused on November 28 and 29, 2026. Unmapped check names and ISO sample timestamps reached a report whose output contract permits Chinese text and the word GitHub, so the contract rejected the entire report. See issue #2071.

## Mechanism

The mail renderer substitutes a Chinese label for unknown checks while retaining their names in operational alerts. Sample times use the maintainer's configured timezone and the report's Chinese date format. The output contract remains the final gate.

## Guard

`engine/night/daily-perf-ascii.test.sh` builds the report from an unmapped English check and an ISO sample, then checks the real output contract. The focused test mapping selects this regression for changes to the report's renderers.
