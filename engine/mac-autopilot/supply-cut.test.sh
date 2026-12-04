#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

engine_dir="$MAC_AUTOPILOT_ENV_ROOT/engine/mac-autopilot"
source "$engine_dir/scheduler.d/supply-cut.sh"

fail() { echo "supply-cut.test.sh: $*" >&2; exit 1; }
source_prompt="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/supply-cut.prompt.md"
grep -Fq 'For every proposal criterion a command can check, put an indented `Judge: <command>` line directly below it' "$source_prompt" \
  || fail 'ticket proposal output must add Judge below each checkable criterion'
grep -Fq 'Keep a criterion with no command check as a checklist row without `Judge`; do not refuse the proposal for it' "$source_prompt" \
  || fail 'ticket proposal output must keep criteria that have no command check'
fixture="$test_env_root/supply-cut"
runtime="$fixture/runtime"
repo="$fixture/repo"
engine_root="$fixture/engine"
worker_args="$fixture/worker-args"
jqf_calls="$fixture/jqf-calls"
optional_reads="$fixture/optional-reads"
mkdir -p "$runtime" "$repo" "$engine_root/engine/bin" "$engine_root/engine/mac-autopilot" "$fixture/scratch"
printf 'ticket cutter prompt\n' > "$engine_root/engine/mac-autopilot/supply-cut.prompt.md"
printf '{}\n' > "$engine_root/engine/mac-autopilot/supply-cut.schema.json"
printf '#!/usr/bin/env bash\nexit 0\n' > "$engine_root/engine/bin/worker"
cat > "$engine_root/engine/mac-autopilot/supply-cut-runner.sh" <<'RUNNER'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$WORKER_ARGS_FILE"
head -c 6291456 /dev/zero
RUNNER
chmod +x "$engine_root/engine/mac-autopilot/supply-cut-runner.sh"
chmod +x "$engine_root/engine/bin/worker"

jqf() { printf 'jq\n' >> "$jqf_calls"; jq "$@"; }
jqf_optional_file() {
  local file="$1"; shift
  printf 'optional\n' >> "$optional_reads"
  [[ -e "$file" ]] || return 64
  jqf "$@" "$file"
}
say() { printf '%s\n' "$*"; }
ROOT="$repo"
A="$runtime"
ENGINE_ROOT="$engine_root"
WORKER_SCRATCH_ROOT="$fixture/scratch"
WORKER_ARGS_FILE="$worker_args"
NOW_EPOCH=2000000000
export ROOT A ENGINE_ROOT WORKER_SCRATCH_ROOT WORKER_ARGS_FILE NOW_EPOCH

jq -cn '{schema:5,created_at:2000000000,rows:""}' > "$A/intake-candidates.json"
: > "$A/supply-cut.log"
started="$(supply_cut_schedule 0 1)"
[[ "$started" == *'supply-cut: started'* ]] || fail "empty queue did not start a worker: $started"
for _ in {1..40}; do [[ -s "$worker_args" ]] && break; sleep 0.05; done
[[ -s "$worker_args" ]] || fail 'stub worker did not record its arguments'
mapfile -t args < "$worker_args"
[[ "${args[0]}" == "$repo" && "${args[1]}" == "$runtime" \
  && "${args[2]}" == "$engine_root" ]] || fail 'runner received unexpected arguments'
for _ in {1..100}; do [[ "$(wc -c < "$A/supply-cut.log")" -eq 5242880 ]] && break; sleep 0.05; done
[[ "$(wc -c < "$A/supply-cut.log")" -eq 5242880 ]] || fail 'worker log was not capped at 5 MiB'

interval="$(supply_cut_schedule 0 1)"
[[ "$interval" == *'supply-cut: skipped (interval)'* ]] || fail "second call did not respect interval: $interval"
worker_calls_before_ready="$(wc -l < "$worker_args")"

NOW_EPOCH=$((NOW_EPOCH + 3600))
jq -cn --arg rows $'123\tdirect-main\tReady issue\t["ready-for-agent"]\t\t' \
  --argjson created_at "$NOW_EPOCH" '{schema:5,created_at:$created_at,rows:$rows}' \
  > "$A/intake-candidates.json"
ready="$(supply_cut_schedule 0 1)"
[[ "$ready" == *'supply-cut: skipped (eligible ready issue present)'* ]] \
  || fail "eligible ready issue did not suppress supply cut: $ready"
[[ "$(wc -l < "$worker_args")" -eq "$worker_calls_before_ready" ]] || fail 'ready issue started another worker'

jq -cn --argjson created_at "$NOW_EPOCH" '{schema:5,created_at:$created_at,rows:""}' \
  > "$A/intake-candidates.json"
full="$(supply_cut_schedule 1 1)"
[[ "$full" == *'supply-cut: skipped (no free slot)'* ]] || fail "full capacity started a worker: $full"
jqf_calls_before_setup="$(wc -l < "$jqf_calls")"
runner="$engine_root/engine/mac-autopilot/supply-cut-runner.sh"
mv "$runner" "$runner.saved"
no_setup="$(supply_cut_schedule 0 1)"
[[ "$no_setup" == *'supply-cut: skipped (engine runner or prompt unavailable)'* ]] \
  || fail "missing setup did not skip: $no_setup"
[[ "$(wc -l < "$jqf_calls")" == "$jqf_calls_before_setup" ]] || fail 'missing setup read the candidate cache'
mv "$runner.saved" "$runner"
jqf_calls_before_missing="$(wc -l < "$jqf_calls")"
optional_reads_before_missing="$(wc -l < "$optional_reads")"
mv "$A/intake-candidates.json" "$A/intake-candidates.saved"
missing="$(supply_cut_schedule 0 1)"
[[ "$missing" == *'supply-cut: skipped (candidate list unavailable or stale)'* ]] \
  || fail "missing candidate list did not skip: $missing"
[[ "$(wc -l < "$optional_reads")" -eq $((optional_reads_before_missing + 1)) ]] \
  || fail 'missing candidate list bypassed the optional file reader'
[[ "$(wc -l < "$jqf_calls")" -eq "$jqf_calls_before_missing" ]] || fail 'missing candidate list reached jqf'
source "$engine_dir/scheduler.d/aged-pr-reservations.sh"
NOW_EPOCH=$((NOW_EPOCH + 3600))
jq -cn --argjson created_at "$NOW_EPOCH" '{schema:5,created_at:$created_at,rows:""}' > "$A/intake-candidates.json"
export SUPPLY_PROBE_STARTED="$fixture/supply-started" SUPPLY_PROBE_RELEASE="$fixture/supply-release"
cat > "$runner" <<'RUNNER'
#!/usr/bin/env bash
printf x > "$SUPPLY_PROBE_STARTED"
for _ in {1..200}; do
  [[ -d "${SUPPLY_PROBE_RELEASE%/*}" && ! -e "$SUPPLY_PROBE_RELEASE" ]] || break
  read -r -t 0.05 <> <(:) || :
done
RUNNER
chmod +x "$runner"
aged_pr_admission_run supply_cut_schedule 0 1 >/dev/null
for _ in {1..100}; do [[ ! -e "$SUPPLY_PROBE_STARTED" ]] || break; read -r -t 0.05 <> <(:) || :; done
[[ -e "$SUPPLY_PROBE_STARTED" ]] || fail 'supply-cut worker did not start'
exec {probe_fd}>"$A/.aged-pr-admission.lock"
flock -x -n "$probe_fd" || fail 'detached supply-cut worker retained the admission lock'
exec {probe_fd}>&-
: > "$SUPPLY_PROBE_RELEASE"
