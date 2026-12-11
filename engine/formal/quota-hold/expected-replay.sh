# Sourced by verify-model.sh and verify.test.sh: the replay result lines the real code must print.
# hand-adopt-under-hold: ADOPTED is open finding F1 (#3476); spend-signal-in-record: ROWS=2 is open finding F2 (#3477); owner-recheck-under-latch: ALLOWED is open finding F3 (#3486). When the code is fixed they
# become REFUSED, ROWS=1 and HELD: change them here, in README.md and in verify-model.sh's EXPECTED_TLC in the same change.
EXPECTED_REPLAY="reserve-under-hold: HELD
reserve-after-expiry: GRANTED
refuse-writes-hold: FUTURE-MARKER-ALERTED
recovered-clears-hold: CLEARED
hand-adopt-under-hold: ADOPTED
owner-recheck-under-hold: HELD
reserve-under-latch: HELD
owner-recheck-under-latch: ALLOWED
circuit-latch-due: FINITE
spend-without-signal: ROWS=1
spend-signal-in-record: ROWS=2"
