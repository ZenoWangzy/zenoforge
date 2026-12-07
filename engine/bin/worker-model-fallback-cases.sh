#!/usr/bin/env bash
FAKE_CAPACITY_MODEL=gpt-6-luna run_case capacity 0 success capacity 8 8 luna gpt-6-luna
[[ $(cat "$CASE_DIR/models") == $'gpt-6-luna\ngpt-6.1-terra' ]] || fail 'luna capacity did not switch to terra'
[[ $(grep -Fxc 'model-fallback gpt-6-luna -> gpt-6.1-terra (capacity)' "$CASE_DIR/stderr.log") == 1 ]] || fail 'luna capacity switch was not logged once'
[[ $(wc -l < "$CASE_DIR/briefs") == 2 && $(sort -u "$CASE_DIR/briefs") == 'same brief for both backends' ]] || fail 'fallback changed the brief'
[[ $(wc -l < "$CASE_DIR/schemas") == 2 && $(sort -u "$CASE_DIR/schemas") == "$test_root/capacity/schema.json" ]] || fail 'fallback changed the schema'
[[ ! -e $CASE_DIR/failover && $(cat "$CASE_DIR/backend") == luna ]] || fail 'model fallback switched backend'
[[ $(wc -l < "${CASE_DIR%/*}/rounds.log") == 1 ]] || fail 'one worker invocation recorded more than one round'
grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z test-capacity gpt-6.1-terra rc=0$' "${CASE_DIR%/*}/rounds.log" || fail 'round log has wrong timestamp, key, model or rc'
FAKE_RESULT_LUNA=capacity_running run_case capacity-running 0 success sequence 60 8 luna gpt-6-luna
[[ $(cat "$CASE_DIR/models") == $'gpt-6-luna\ngpt-6.1-terra' && -f $CASE_DIR/capacity-terminated ]] || fail 'capacity error did not stop the running model'
FAKE_RESULT_LUNA=capacity_slow_stop run_case capacity-slow-stop 0 success sequence 60 15 luna gpt-6-luna
[[ -f $CASE_DIR/slow-stop-finished && ! -e $CASE_DIR/overlap ]] || fail 'next model started before the prior attempt stopped'

run_case terra-capacity 0 success capacity 8 8 luna gpt-6.1-terra
[[ $(cat "$CASE_DIR/models") == $'gpt-6.1-terra\ngpt-6-luna' ]] || fail 'terra capacity did not switch to an allowed model'
[[ $(grep -Fxc 'model-fallback gpt-6.1-terra -> gpt-6-luna (capacity)' "$CASE_DIR/stderr.log") == 1 ]] || fail 'terra capacity switch was not logged once'

FAKE_RESULT_LUNA=capacity_once FAKE_RESULT_TERRA=capacity_once \
  run_case capacity-wrap 0 success sequence 8 30 luna gpt-6-luna
[[ $(cat "$CASE_DIR/models") == $'gpt-6-luna\ngpt-6.1-terra\ngpt-6.1-terra' ]] || fail 'model fallback exhaustion did not get one fresh session on the current model'
[[ $(grep -c '^model-fallback ' "$CASE_DIR/stderr.log") == 1 ]] || fail 'a model switch was lost or logged twice'
assert_file_contains "$CASE_DIR/failover" 'reason=model fallback exhausted after capacity'

FAKE_RESULT_LUNA=capacity_once FAKE_RESULT_TERRA=model_not_found \
  run_case unsupported-cache 75 success sequence 8 30 luna gpt-6-luna cache-first
[[ $(cat "$CASE_DIR/models") == $'gpt-6-luna\ngpt-6.1-terra\ngpt-6.1-terra' ]] || fail 'unsupported model was not skipped before one fresh Luna session'
assert_file_contains "${CASE_DIR%/*}/model-not-found.cache" 'gpt-6.1-terra'
assert_file_contains "$CASE_DIR/failover" 'rc=75 reason=luna failed twice:'
FAKE_RESULT_LUNA=capacity_always run_case unsupported-cache 75 success sequence 8 30 luna gpt-6-luna cache-second
[[ $(cat "$CASE_DIR/models") == $'gpt-6-luna\ngpt-6-luna' ]] || fail 'cached unsupported model was retried or the fresh Luna session was skipped'
assert_file_contains "$CASE_DIR/failover" 'rc=75 reason=luna failed twice:'
FAKE_RESULT_TERRA=unsupported run_case unsupported-cache 0 success sequence 8 8 luna gpt-6.1-terra cache-initial
[[ $(cat "$CASE_DIR/models") == gpt-6-luna ]] || fail 'cached unsupported starting model was retried or a forbidden model was selected'

FAKE_RESULT_LUNA=unsupported run_case unsupported-text 0 success sequence 8 8 luna gpt-6-luna
[[ $(cat "$CASE_DIR/models") == $'gpt-6-luna\ngpt-6.1-terra' ]] || fail 'stderr unsupported text did not fall back'
[[ ! -e ${CASE_DIR%/*}/model-not-found.cache ]] || fail 'stderr unsupported text was cached as model-not-found'
FAKE_RESULT_TERRA=model_404 run_case model-404-cache 0 success sequence 8 8 luna gpt-6.1-terra
[[ $(cat "$CASE_DIR/models") == $'gpt-6.1-terra\ngpt-6-luna' ]] || fail 'a provider 404 for the model did not fall back'
assert_file_contains "${CASE_DIR%/*}/model-not-found.cache" 'gpt-6.1-terra'
FAKE_RESULT_TERRA=model_404_turn_failed run_case model-404-turn-failed 0 success sequence 8 8 luna gpt-6.1-terra
[[ $(cat "$CASE_DIR/models") == $'gpt-6.1-terra\ngpt-6-luna' ]] || fail 'a turn.failed 404 did not fall back'
[[ ! -e ${CASE_DIR%/*}/model-not-found.cache ]] || fail 'a turn.failed 404 populated the model cache'

FAKE_RESULT_LUNA=unsupported FAKE_RESULT_TERRA=unsupported \
  run_case all-unsupported 75 success sequence 8 30 luna gpt-6-luna
[[ $(cat "$CASE_DIR/models") == $'gpt-6-luna\ngpt-6.1-terra\ngpt-6.1-terra' ]] || fail 'unsupported model exhaustion did not get one fresh session'
FAKE_RESULT_LUNA=overload run_case overload 0 success sequence 8 30 luna gpt-6-luna
[[ $(cat "$CASE_DIR/models") == $'gpt-6-luna\ngpt-6.1-terra' ]] || fail 'overload did not switch models'
assert_file_contains "$CASE_DIR/stderr.log" 'model-fallback gpt-6-luna -> gpt-6.1-terra (overload)'
run_case capacity-success 0 success capacity_success 8 8 luna gpt-6.1-terra
[[ $(cat "$CASE_DIR/models") == gpt-6.1-terra ]] || fail 'capacity text on rc=0 triggered fallback'
run_case ordinary-failure 1 success fail 8 8 luna gpt-6.1-terra
[[ $(cat "$CASE_DIR/models") == gpt-6.1-terra ]] || fail 'ordinary failure triggered a retry'
! grep -q '^model-fallback ' "$CASE_DIR/stderr.log" || fail 'ordinary failure logged a model switch'
[[ ! -e $CASE_DIR/failover ]] || fail 'ordinary failure opened the retry path'
FAKE_RESULT_LUNA=unsupported_feature run_case unsupported-feature 1 success sequence 8 8 luna gpt-6-luna
[[ $(cat "$CASE_DIR/models") == gpt-6-luna && ! -e ${CASE_DIR%/*}/model-not-found.cache ]] || fail 'an unrelated unsupported feature was treated as an unsupported model'
FAKE_RESULT_LUNA=command_output_error run_case command-output-error 1 success sequence 8 8 luna gpt-6-luna
assert_file_contains "$CASE_DIR/events.jsonl" '"type":"item.completed"'
assert_file_contains "$CASE_DIR/events.jsonl" 'model gpt-6-luna not supported'
[[ $(cat "$CASE_DIR/models") == gpt-6-luna ]] || fail 'command output containing an error event triggered model fallback'
[[ ! -e ${CASE_DIR%/*}/model-not-found.cache ]] || fail 'command output containing an error event populated the model cache'
! grep -q '^model-fallback ' "$CASE_DIR/stderr.log" || fail 'command output containing an error event logged model fallback'
run_case capacity-health 75 success capacity_fatal 8 30 luna gpt-6.1-terra
[[ $(cat "$CASE_DIR/models") == $'gpt-6.1-terra\ngpt-6-luna\ngpt-6-luna' ]] || fail 'failed model fallback did not use one fresh Luna session'
[[ $(cat "$CASE_DIR/backend") == luna ]] || fail 'Luna model failure selected ZCode'
assert_file_contains "$CASE_DIR/failover" 'rc=75 reason=luna failed twice:'
assert_file_contains "$CASE_DIR/stderr.log" 'model-fallback gpt-6.1-terra -> gpt-6-luna (capacity)'

FAKE_RESULT_LUNA=retry_stall run_case retry-stall 75 success sequence 2 30 luna gpt-6-luna
[[ $(cat "$CASE_DIR/models") == $'gpt-6-luna\ngpt-6-luna' && -f $CASE_DIR/retry-terminated ]] || fail 'a stalled model retry did not get one fresh Luna session'
assert_file_contains "$CASE_DIR/failover" 'rc=75 reason=luna failed twice:'
FAKE_RESULT_LUNA=retry_progress run_case retry-progress 0 success sequence 2 12 luna gpt-6-luna
[[ $(cat "$CASE_DIR/models") == gpt-6-luna ]] || fail 'progress events did not keep a retrying model alive'
run_case quiet-hang 75 success hang 2 12 luna gpt-6-luna
[[ $(cat "$CASE_DIR/models") == $'gpt-6-luna\ngpt-6-luna' && $(cat "$CASE_DIR/backend") == luna ]] || fail 'a no-progress stall did not get one fresh Luna session'
assert_file_contains "$CASE_DIR/failover" 'rc=75 reason=luna failed twice:'
printf 'PASS model capacity, overload, unsupported cache, retry stalls and Luna-only failover\n'
