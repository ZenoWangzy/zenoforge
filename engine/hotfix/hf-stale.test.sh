#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../test-env.sh"
p=$(cd "$(dirname "$0")" && pwd); t=$(mktemp -d); trap 'rm -rf -- "$test_env_root"' EXIT
cat > "$t/gh" <<'STUB'
#!/usr/bin/env bash
[[ -z ${GH_TOKEN+x} ]]; printf '%s\n' "$PRS"
STUB
chmod +x "$t/gh"; export PATH="$t:$PATH" GH_TOKEN=secret HF_NOW=1793300000 WORKER_SCRATCH_ROOT=$t HF_PROBE_OFF=1
fresh=$(date -u -d @1793299700 +%FT%TZ); old=$(date -u -d @1793290000 +%FT%TZ)
fixture=$t/fixture; configured_home=$t/deployment-home; probe_log=$t/probe.log
mkdir -p "$fixture/engine/hotfix" "$fixture/engine/lib.d" "$HOME/.zenoforge"
cp "$p/hf-stale.sh" "$fixture/engine/hotfix/"
cp "$p/../config.sh" "$fixture/engine/config.sh"
cp "$p/../lib.d/"{transport.sh,issue-rest.sh,gh-budget.sh,gh-tick-cache.sh,gh-graphql-fallback.sh} "$fixture/engine/lib.d/"
cp "$p/../git-fetch-measure.sh" "$fixture/engine/git-fetch-measure.sh"
printf 'export ZF_HOME=%q\n' "$configured_home" > "$fixture/engine/deploy.env"
printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture/engine/hotfix/hf-worker-stuck.sh"
printf '#!/usr/bin/env bash\nprintf probe >> "$PROBE_LOG"\nprintf "probe complete\\n"\n' > "$fixture/engine/hotfix/hf-infra-probe.sh"
chmod +x "$fixture/engine/hotfix/"*.sh
PRS="[{\"number\":1,\"title\":\"a\",\"updatedAt\":\"$fresh\",\"isDraft\":false}]" "$fixture/engine/hotfix/hf-stale.sh"
rc=0; out=$(PRS="[{\"number\":2,\"title\":\"b\",\"updatedAt\":\"$old\",\"isDraft\":false}]" "$fixture/engine/hotfix/hf-stale.sh") || rc=$?
[[ $rc == 1 && $out == *'#2 idle 166 min: b'* ]]

legacy_stamp=$HOME/.zenoforge/hf-infra-probe.stamp
touch -d '5 minutes ago' "$legacy_stamp"
legacy_mtime=$(stat -c %Y "$legacy_stamp")
run_fixture() {
  env -u AGENT_HOME -u HF_PROBE_OFF PRS='[]' PROBE_LOG="$probe_log" HF_PROBE_MIN=30 \
    "$fixture/engine/hotfix/hf-stale.sh" >/dev/null
}
run_fixture
configured_stamp=$configured_home/hf-infra-probe.stamp
[[ -f $configured_stamp && $(stat -c %Y "$configured_stamp") == "$legacy_mtime" ]]
[[ ! -e $legacy_stamp && ! -e $probe_log ]]
touch -d '31 minutes ago' "$configured_stamp"
aged_mtime=$(stat -c %Y "$configured_stamp")
run_fixture
[[ $(wc -c < "$probe_log") == 5 ]]
refreshed_mtime=$(stat -c %Y "$configured_stamp")
(( refreshed_mtime > aged_mtime ))
run_fixture
[[ $(wc -c < "$probe_log") == 5 ]]
