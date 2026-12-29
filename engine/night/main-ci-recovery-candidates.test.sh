#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

export ZF_REPO=test/repo ZF_REPO_DIR="$test_env_root/target"
git init -q -b main "$ZF_REPO_DIR"
cd "$ZF_REPO_DIR"
git config user.name Test
git config user.email test@example.invalid
export GIT_AUTHOR_DATE=2026-01-02T00:00:00Z GIT_COMMITTER_DATE=2026-01-02T00:00:00Z
mkdir -p scripts engine
cat > scripts/branch-delivery-policy.mjs <<'JS'
export function evaluateDirectMainDevelopmentSystemPush({ changedPaths }) {
  return { allowed: changedPaths.every(path => path.startsWith("engine/")) };
}
JS
printf '[[ ! -e engine/broken ]]\n' > engine/example.test.sh
git add scripts engine
git commit -qm green
green=$(git rev-parse HEAD)
touch engine/first
git add engine
git commit -qm '[skip ci] add first file'
first=$(git rev-parse HEAD)
touch engine/broken
git add engine
git commit -qm '[skip ci] break suite'
last=$(git rev-parse HEAD)
export green first last

cat > "$test_env_bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  'api repos/test/repo/git/ref/heads/main'*) jq -cn '{object:{sha:env.last}}' ;;
  *'runs?branch=main&status='*) echo '{"workflow_runs":[]}' ;;
  *'runs?branch=main&per_page='*)
    jq -cn '{workflow_runs:[
      {id:2,head_sha:env.last,head_branch:"main",event:"push",conclusion:"failure",run_attempt:1},
      {id:1,head_sha:env.green,head_branch:"main",event:"push",conclusion:"success",run_attempt:1}]}'
    ;;
  'run view 2 '*'--json jobs') echo '{"jobs":[{"conclusion":"failure","databaseId":42}]}' ;;
  'run view 2 '*'--log-failed'*) echo '[pipeline suites] engine/example.test.sh' ;;
  *) exit 97 ;;
esac
GH
chmod +x "$test_env_bin/gh"
cat > "$test_env_root/network.mjs" <<'JS'
import { appendFileSync } from "node:fs";
globalThis.fetch = async (_, { body }) => {
  appendFileSync(process.env.REQUEST_FILE, body + "\n");
  return Response.json({ answers: { culprit: { choice: process.env.PICK_SHA, confidence: 1 } } });
};
JS
export REQUEST_FILE="$test_env_root/request.json" TYPESAFE_JUDGE_LOG="$test_env_root/history.jsonl"
export NODE_OPTIONS="--import=$(node -p 'require("node:url").pathToFileURL(process.argv[1]).href' "$test_env_root/network.mjs")"
jq -cn 'range(20) | {question_set:"main-red",mode:"shadow",agreement:true,event_id:tostring}' > "$TYPESAFE_JUDGE_LOG"

attribute() {
  local result
  result="$(TYPESAFE_API_KEY="$1" PICK_SHA="$2" bash "$MODEL_POLICY_TEST_ENGINE/night/main-ci-recovery.sh" attribute-red 2 1 "$last")"
  [[ "$result" == "culprit=$3 suite=engine/example.test.sh "* ]] || {
    printf 'expected culprit=%s, got %s\n' "$3" "$result" >&2
    exit 1
  }
}

unset TYPESAFE_ENV_FILE
attribute '' '' "$last"
attribute fixture "$first" "$first"
attribute fixture "$green" "$last"
jq -es 'length == 2 and all(.[]; .state.currentDecision == env.last and
  [.state.candidates[].sha] == [env.first,env.last])' "$REQUEST_FILE" >/dev/null
echo 'ok - main-red sends both candidates and accepts only a decision inside the failing window'
