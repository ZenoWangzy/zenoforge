#!/usr/bin/env bash
# Selection and apply logic of memory-check.py, on a temp dir with a stub worker. Never touches real memory.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
mc="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/memory-check.py"
fx="$test_env_root/mc"; mem="$fx/projects/p1/memory"; state="$fx/state"
mkdir -p "$mem" "$state"
fail() { printf 'memory-check.test.sh: %s\n' "$*" >&2; exit 1; }
note() { printf -- '---\nname: %s\ndescription: d %s\n---\n\nbody %s\n\n**Why:** because %s 「quote」\n' "$1" "$1" "$2" "$1" > "$mem/$1.md"; }

prompt_worker="$fx/prompt-worker"
fixture_home="$fx/home"
fixture_repo="$fx/repository"
live_policy="$fx/policy.json"
home_policy="$fixture_home/.agent-state/founder-policy.json"
repository_policy="$fixture_repo/.zenoforge/supervisor/founder-policy.json"
cat > "$prompt_worker" <<'W'
#!/usr/bin/env bash
cp "$3" "$MC_PROMPT_CAPTURE"
printf '%s\n' "$WORKER_BACKEND" > "$MC_BACKEND_CAPTURE"
W
chmod +x "$prompt_worker"
prompt_work="$fx/prompt-work"
mkdir -p "$prompt_work/notes" "$prompt_work/new"
cat > "$fx/run-prompt.py" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('mc', sys.argv[1]); mc = importlib.util.module_from_spec(spec); spec.loader.exec_module(mc)
rc, detail = mc.run_worker(sys.argv[2], 'prompt-test')
assert rc == 0, detail
PY
run_prompt() {
  HOME="$fixture_home" MC_WORKER="$prompt_worker" MC_REPOS="$fixture_repo" MC_PROMPT_CAPTURE="$1" MC_BACKEND_CAPTURE="$1.backend" python3 "$fx/run-prompt.py" "$mc" "$prompt_work"
}
MC_POLICY_FILE="$live_policy" run_prompt "$fx/configured.prompt"
[[ $(cat "$fx/configured.prompt.backend") == luna ]] || fail 'memory maintenance did not use Luna'
grep -qF "Live policy authority: \"$live_policy\"." "$fx/configured.prompt" || fail "configured live policy source missing from prompt"
grep -qE '^ROI: skip[[:space:]]*$' "$fx/configured.prompt" || fail "prompt lacks ROI: skip, so the worker refuses without a pending ROI event"
env -u MC_POLICY_FILE HOME="$fixture_home" MC_WORKER="$prompt_worker" MC_REPOS="$fixture_repo" MC_PROMPT_CAPTURE="$fx/unconfigured.prompt" MC_BACKEND_CAPTURE="$fx/unconfigured.prompt.backend" python3 "$fx/run-prompt.py" "$mc" "$prompt_work"
[[ $(cat "$fx/unconfigured.prompt.backend") == luna ]] || fail 'memory maintenance did not use Luna without a live policy source'
grep -qF 'Live policy source unavailable for this run.' "$fx/unconfigured.prompt" || fail "unset live policy source not identified"
grep -qF 'Leave policy-dependent claims unverified' "$fx/unconfigured.prompt" || fail "unset policy source must leave dependent claims unverified"
grep -qF 'do not treat a repository copy as authoritative' "$fx/unconfigured.prompt" || fail "unset policy source must reject repository copies as authority"
for prompt in "$fx/configured.prompt" "$fx/unconfigured.prompt"; do
  ! grep -qF "${home_policy#"$fixture_home"/}" "$prompt" || fail "prompt contains a home policy fallback"
  ! grep -qF "${repository_policy#"$fixture_repo"/}" "$prompt" || fail "prompt contains a repository policy fallback"
done

missing_rc=0
env -u MC_NEW_DIR -u MC_REPOS python3 "$mc" > "$fx/missing.out" 2> "$fx/missing.err" || missing_rc=$?
missing_error="$(cat "$fx/missing.err")"
[[ "$missing_rc" != 0 && "$missing_error" == *MC_NEW_DIR* && "$missing_error" == *MC_REPOS* ]] || fail "missing paths must fail closed and name both variables: rc=$missing_rc stderr=$missing_error"

# --- selection: oldest-checked pool of 2n, citing notes first inside it
sel=$(MC_MEMORY_GLOB="$fx/none" python3 - "$mc" "$mem" <<'PY'
import importlib.util, sys, os
spec = importlib.util.spec_from_file_location('mc', sys.argv[1]); mc = importlib.util.module_from_spec(spec); spec.loader.exec_module(mc)
d = sys.argv[2]
for n, body in dict(a='plain words', b='see ~/x/y.sh', c='flag --force', d='calls foo()', e='plain').items():
    open(f'{d}/{n}.md', 'w').write(body)
p = lambda n: f'{d}/{n}.md'
ck = {p('a'): 0, p('d'): 1, p('b'): 5, p('c'): 9, p('e'): 100}
print(' '.join(os.path.basename(x) for x in mc.select([p(n) for n in 'abcde'], ck, 2)))
print(' '.join(os.path.basename(x) for x in mc.select([p(n) for n in 'abcde'], ck, 1)))
PY
)
[[ "$(sed -n 1p <<<"$sel")" == "d.md b.md" ]] || fail "selection n=2: $sel"
[[ "$(sed -n 2p <<<"$sel")" == "d.md" ]] || fail "selection n=1: $sel"
rm -f "$mem"/*.md

# --- apply: stub worker proposes edits in the shapes the first real run produced
w() { cat > "$mem/$1.md"; }   # note body from stdin
w tok <<'N'
---
name: tok
description: Run the old tool before saying live
---

Run `~/.old/bin/tool <sha>` before saying a merge is live.
Second line stays.

**Why:** a merge was named live too early 「先查再说」
**How to apply:** run the tool first.
N
w a2a-product <<'N'
---
name: a2a-product
description: pre-release A2A diff is release-blocking
---

Diff the A2A surface before each release.

**Why:** a release shipped without the A2A diff.
**How to apply:** run the pre-release A2A diff; a hit blocks the release.
N
w quoteonly <<'N'
---
name: quoteonly
description: founder said so
---

Founder: 「不要再删」 keep it.
N
w gone <<'N'
---
name: gone
description: plain stale fact
---

The helper lives at ~/nowhere/helper.sh.
N
w a2a-design <<'N'
---
name: a2a-design
description: never delete the A2A core; Hermes parity is a release blocker
---

Never delete the A2A core.
Hermes parity blocks the release.
N
w demo <<'N'
---
name: demo
description: demo script rules
---

Eight scripted scenes.
Gate rule: follow the live policy file.

**Why:** founder demo.
N
w bridge <<'N'
---
name: bridge
description: sample bridge service
---

The bridge uses port 9224.

**Why:** the bridge broke once.
**How to apply:** restart sample-bridge.service when the bridge hangs.
N
w auth <<'N'
---
name: auth
description: release is authorized
---

Line one has /path/one/alpha here.
Line two has /path/two/beta here.
Line three has /path/three/gamma here.
Line four has /path/four/delta here.

**Why:** founder authorized.
N
w ratio <<'N'
---
name: ratio
description: ratio shape
---

Gate rule: demo_loop decides.
N
w added <<'N'
---
name: added
description: added shape
---

One line.
N
w peer <<'N'
---
name: peer
description: peer writes this
---

Peer path /old/peer/file.sh here.
N
printf -- '- [tok](tok.md) — d\n- [gone](gone.md) — d gone\n- [a2a-product](a2a-product.md) — d\n- [gonee](gonee.md) — keep, only the exact filename gone.md goes\n' > "$mem/MEMORY.md"
stub="$fx/worker"
cat > "$stub" <<'S'
#!/usr/bin/env bash
# worker <key> <cwd> <prompt-file>
key=$1; cwd=$2; n="$cwd/notes/p1"
[[ -f $3 ]] || exit 2
[[ -z ${MC_CALL_LOG:-} ]] || printf '%s\n' "${STUB_RC:-0}" >> "$MC_CALL_LOG"
[[ ${STUB_RC:-0} != hang ]] || { echo $$ > "$HANG_PID"; exec sleep 60; }   # a worker stuck at its gate
[[ ${STUB_RC:-0} != 75-empty ]] || exit 75
[[ ${STUB_RC:-0} != 75 ]] || { printf '%s\n' 'worker: queued at the capacity gate for 1800s: no backend process started (codex.pid absent; see gate-wait)' >&2; exit 75; }
[[ ${STUB_RC:-0} == 0 ]] || { rm -f "$n/tok.md"; exit "$STUB_RC"; }
sed -i 's#~/.old/bin/tool#~/.new/bin/tool#' "$n/tok.md"                      # small token fix: applied
rm -f "$n/a2a-product.md" "$n/quoteonly.md" "$n/gone.md"                    # first two refused, last deleted
sed -i 's/^description: .*/description: A2A core stays/; s/^Never delete the A2A core\./Prefer keeping the A2A core./' "$n/a2a-design.md"
sed -i 's/^Gate rule: follow the live policy file\./Gate rule: .zenoforge\/supervisor\/founder-policy.json says confirm each scene first, then record a receipt./' "$n/demo.md"
echo 'See .zenoforge/supervisor/founder-policy.json in the repo.' >> "$n/demo.md"
sed -i 's/^\*\*How to apply:\*\* restart sample-bridge.service/**How to apply:** restart example-bridge.service/' "$n/bridge.md"
sed -i 's#/path/\([a-z]*\)/\([a-z]*\)#/path/\1/\2x#' "$n/auth.md"             # 4 lines, each close: over the 3-line cap
sed -i 's/^Gate rule: demo_loop decides\./Hold every scene until the founder types yes./' "$n/ratio.md"
echo 'A pointer line.' >> "$n/added.md"
sed -i 's#/old/peer/file.sh#/new/peer/file.sh#' "$n/peer.md"; sleep 0.05; echo peer >> "$MC_REAL_PEER"   # a peer session writes the real note meanwhile
printf -- '---\nname: good-way\ndescription: a thing that worked\n---\n\nrule\n' > "$cwd/new/good-way.md"
printf -- 'no frontmatter\n' > "$cwd/new/bad.md"
printf -- 'x\n' > "$cwd/new/third.md"
printf '{"note":"p1/tok.md","action":"changed","evidence":"grep tool showed new path"}\n' > "$cwd/report.jsonl"
S
chmod +x "$stub"
export MC_MEMORY_GLOB="$fx/projects/*/memory" MC_STATE="$state" MC_WORKER="$stub" MC_NEW_DIR="$mem" MC_REPOS="$fx" MC_BATCH=20 MC_KEEP=2 MC_REAL_PEER="$mem/peer.md"
export WORKER_SCRATCH_ROOT="$fx/ws"
hold_home="$fx/launcher-holds"; hold_worker="$fx/hold-worker"
mkdir -p "$hold_home"
cat > "$hold_worker" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$WORKER_BACKEND" >> "$MC_HOLD_CALLS"
S
chmod +x "$hold_worker"
run_hold_worker() {
  HOME="$fixture_home" AGENT_HOME="$hold_home" MC_MEMORY_GLOB="$fx/projects/*/memory" MC_STATE="$1" \
    MC_WORKER="$hold_worker" MC_NEW_DIR="$mem" MC_REPOS="$fx" MC_HOLD_CALLS="$2" \
    WORKER_SCRATCH_ROOT="$fx/hold-worker-scratch" python3 "$mc" > "$3" 2>&1
}
hold_until=$(( $(date +%s) + 3600 ))
printf '%s\n' "$hold_until" > "$hold_home/codex-exhausted-until"
held_rc=0; run_hold_worker "$fx/held-state" "$fx/held-calls" "$fx/held.out" || held_rc=$?
[[ $held_rc == 0 ]] || fail "Luna hold must skip successfully: rc=$held_rc output=$(cat "$fx/held.out")"
[[ ! -e "$fx/held-calls" ]] || fail "Luna hold started a worker: $(cat "$fx/held-calls")"
[[ $(wc -l < "$fx/held.out") == 1 ]] && grep -qF 'memory-check: Luna held: codex quota hold active; worker not started' "$fx/held.out" || fail "Luna hold needs one log line naming the hold: $(cat "$fx/held.out")"
rm -f "$hold_home/codex-exhausted-until"
printf '%s\n' "$hold_until" > "$hold_home/zcode-exhausted-until"
free_luna_rc=0; run_hold_worker "$fx/free-luna-state" "$fx/free-luna-calls" "$fx/free-luna.out" || free_luna_rc=$?
[[ $free_luna_rc == 0 && $(cat "$fx/free-luna-calls") == luna ]] || fail "free Luna backend did not start the worker: rc=$free_luna_rc calls=$(cat "$fx/free-luna-calls" 2>/dev/null || true)"
rm -f "$hold_home/zcode-exhausted-until"
mkdir -p "$state/backups"; touch "$state/backups/memory-20200101T000000Z.tar.gz" "$state/backups/memory-20200102T000000Z.tar.gz"
mkdir "$fx/before"; cp "$mem"/*.md "$fx/before/"

queued_rc=0
MC_STATE="$fx/queue-state" STUB_RC=75 MC_CALL_LOG="$fx/queue-worker-calls.log" WORKER_SCRATCH_ROOT="$fx/queue-workers" python3 "$mc" > "$fx/queued.out" 2>&1 || queued_rc=$?
[[ $queued_rc == 0 ]] || fail "capacity-gate skip must exit successfully: rc=$queued_rc output=$(cat "$fx/queued.out")"
[[ ! -e "$fx/queue-state/checked.json" ]] || fail 'a queued run must not mark notes checked'
queue_log=$(cat "$fx/queue-state"/????-??-??.md)
grep -qF 'worker: rc=75 backend=unknown' <<<"$queue_log" || fail "capacity-gate skip must flush the run head: $queue_log"
grep -qF 'skipped: `all` — worker: queued at the capacity gate for 1800s: no backend process started (codex.pid absent; see gate-wait)' <<<"$queue_log" || fail "capacity-gate skip must log the worker note: $queue_log"
[[ -f "$fx/queue-worker-calls.log" ]] || fail 'capacity-gate run did not call the worker'
queue_worker_calls=$(cat "$fx/queue-worker-calls.log")
[[ "$queue_worker_calls" == 75 ]] || fail "capacity-gate run must call the worker once: $queue_worker_calls"

empty_queued_rc=0
MC_STATE="$fx/empty-queue-state" STUB_RC=75-empty WORKER_SCRATCH_ROOT="$fx/empty-queue-workers" python3 "$mc" > "$fx/empty-queued.out" 2>&1 || empty_queued_rc=$?
[[ $empty_queued_rc == 0 ]] || fail "empty capacity-gate skip must exit successfully: rc=$empty_queued_rc output=$(cat "$fx/empty-queued.out")"
empty_queue_log=$(cat "$fx/empty-queue-state"/????-??-??.md)
grep -qF 'skipped: `all` — queued at the capacity gate' <<<"$empty_queue_log" || fail "empty capacity-gate output needs a log reason: $empty_queue_log"

# worker failure: nothing applied, nonzero rc
worker_failure_rc=0
STUB_RC=1 python3 "$mc" || worker_failure_rc=$?
[[ $worker_failure_rc == 1 ]] || fail "failed worker must return rc=1: got $worker_failure_rc"
grep -q '.new/bin' "$mem/tok.md" && fail "failed worker changed a note"
[[ ! -e "$state/checked.json" ]] || fail "failed worker marked notes checked"

# timeout: the worker is killed and the zc and luna scopes of its sanitized key are stopped through systemctl
printf '#!/usr/bin/env bash\necho "$*" >> "%s"\n' "$fx/systemctl.log" > "$fx/systemctl"; chmod +x "$fx/systemctl"
STUB_RC=hang HANG_PID="$fx/hang.pid" MC_TIMEOUT=1 MC_SYSTEMCTL="$fx/systemctl" python3 "$mc" && fail "timeout must give nonzero rc"
! kill -0 "$(cat "$fx/hang.pid")" 2>/dev/null || fail "timed-out worker still running"
grep -Eq '^--user stop luna-zc-memcheck-[0-9]{8}T[0-9]{6}-\*\.scope$' "$fx/systemctl.log" && grep -Eq '^--user stop luna-memcheck-[0-9]{8}T[0-9]{6}-\*\.scope$' "$fx/systemctl.log" || fail "scopes not stopped: $(cat "$fx/systemctl.log")"
grep -q 'rc=124' "$state"/????-??-??.md || fail "timeout not logged as rc=124"
grep -q '.new/bin' "$mem/tok.md" && fail "timed-out worker changed a note"
rm -f "$fx/systemctl.log"
MC_SYSTEMCTL="$fx/systemctl" python3 - "$mc" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('mc', sys.argv[1]); mc = importlib.util.module_from_spec(spec); spec.loader.exec_module(mc)
mc.stop_scopes('a b.c/d')
PY
grep -qFx -- '--user stop luna-zc-a-b-c-d-*.scope' "$fx/systemctl.log" && grep -qFx -- '--user stop luna-a-b-c-d-*.scope' "$fx/systemctl.log" || fail "key not sanitized like bin/zc: $(cat "$fx/systemctl.log")"

python3 "$mc" > "$fx/out" 2>&1 || { cat "$fx/out" >&2; fail "run failed"; }
log=$(cat "$state"/????-??-??.md); prop=$(cat "$state"/proposals/????-??-??.md)
unchanged() { cmp -s "$mem/$1.md" "$fx/before/$1.md" || fail "$1.md must stay unchanged: $2"; }
# applied: the small token fix only, and its diff is in the log
grep -q '~/.new/bin/tool' "$mem/tok.md" && grep -q '「先查再说」' "$mem/tok.md" || fail "token fix not applied"
for want in 'changed: `p1/tok.md` — grep tool showed new path' '-Run `~/.old/bin/tool <sha>`' '+Run `~/.new/bin/tool <sha>`'; do grep -qF -- "$want" <<<"$log" || fail "log missing: $want"; done
# 1 deletion: refused for Why/How and for a founder quote, allowed for a plain note
unchanged a2a-product "delete with Why/How"; unchanged quoteonly "delete with founder quote"
grep -q '](a2a-product.md)' "$mem/MEMORY.md" || fail "refused delete lost its index line"
grep -qF 'delete refused, file stays: note has a Why or How to apply block' <<<"$log" || fail "log: Why/How delete refusal"
grep -qF 'delete refused, file stays: note has a founder quote' <<<"$log" || fail "log: quote delete refusal"
[[ ! -e "$mem/gone.md" ]] || fail "plain note not deleted"
grep -q '](gone.md)' "$mem/MEMORY.md" && fail "gone.md line left in MEMORY.md"
grep -q '](gonee.md)' "$mem/MEMORY.md" || fail "gonee.md line removed by non-exact match"
# 2 rewrites: refused and proposed, note unchanged
unchanged a2a-design "softened never-delete and description"; unchanged demo "stale gate rule plus pointer line"
unchanged bridge "How to apply rewritten"; unchanged added "added line"; unchanged auth "4 changed lines"; unchanged ratio "dissimilar line"
for want in '## p1/a2a-design.md' 'refused: description, Why or How to apply block changed' '+description: A2A core stays' \
  '## p1/demo.md' '+See .zenoforge/supervisor/founder-policy.json in the repo.' '## p1/added.md' 'refused: lines added or removed' '## p1/bridge.md' '+**How to apply:** restart example-bridge.service' \
  '## p1/auth.md' 'refused: 4 lines changed, limit 3' '## p1/ratio.md' 'refused: changed line too different'; do
  grep -qF -- "$want" <<<"$prop" || fail "proposals missing: $want"
done
grep -qF 'skipped: `p1/bridge.md` — rewrite refused, proposed' <<<"$log" || fail "log: refused rewrite"
# peer write wins
[[ "$(tail -n1 "$mem/peer.md")" == peer ]] && ! grep -q '/new/peer' "$mem/peer.md" || fail "peer write overwritten"
grep -qF 'skipped: `p1/peer.md` — mtime changed' <<<"$log" || fail "log: mtime skip"
# new notes
[[ -f "$mem/good-way.md" ]] && grep -q '](good-way.md) — a thing that worked' "$mem/MEMORY.md" || fail "new note or its index line missing"
[[ ! -e "$mem/bad.md" && ! -e "$mem/third.md" ]] || fail "bad or third new note installed"
grep -qF 'skipped: `new/bad.md`' <<<"$log" && grep -qF 'skipped: `new/third.md` — more than 2' <<<"$log" || fail "log: new note limits"
ls -A "$mem" | grep -q '^\.' && fail "temp file left in memory dir"
python3 -c "import json,sys; c=json.load(open(sys.argv[1])); assert sys.argv[2] in c and sys.argv[3] not in c" "$state/checked.json" "$mem/tok.md" "$mem/peer.md" || fail "checked.json should hold tok.md and not skipped peer.md"
[[ $(ls "$state/backups" | wc -l) == 2 ]] || fail "backups not pruned to MC_KEEP=2: $(ls "$state/backups")"
tar -tzf "$(ls "$state"/backups/* | tail -1)" | grep -q 'p1/memory/tok.md' || fail "backup lacks notes"
[[ -z $(ls -A "$state/scratch") ]] || fail "scratch dir not cleaned"

# --- second run must not start while the lock is held
exec 9>"$state/lock"; flock -n 9
python3 "$mc" | grep -q 'holds the lock' || fail "locked run did not exit early"
echo "PASS memory-check"
