import assert from 'node:assert/strict';
import test from 'node:test';

import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  arraySubscriptFailures,
  entryCheckFailures,
  exactSecondFailures,
  formatLintRefusal,
  lessonLints,
  lessonLintRegistry,
  runLessonLintLifecycle,
  reLandCheckFailure,
  reLandPullRequest,
  parseRevertIncidentClasses,
  revertIncidentClassCheckFailure,
  revertIncidentClassResolved,
  revertIncidentGuardShas,
  runLessonLints,
  utcStampLint,
  utcStampFailures,
  validateLessonLintRegistry,
} from './lesson-lints.mjs';

function lintRepoFixture({ headFiles = {}, rankingRows = [], touchRanking = false } = {}) {
  const repo = mkdtempSync(path.join(os.tmpdir(), 'lesson-lints-'));
  const git = (...args) => execFileSync('git', ['-C', repo, ...args], { stdio: 'ignore' });
  const now = Date.now();
  const daysAgo = (days) => new Date(now - days * 24 * 60 * 60 * 1000).toISOString();
  const commitAt = (date, message) => execFileSync('git', ['-C', repo, 'commit', '-qm', message], {
    stdio: 'ignore',
    env: { ...process.env, GIT_AUTHOR_DATE: date, GIT_COMMITTER_DATE: date },
  });
  mkdirSync(path.join(repo, 'engine/lib.d'), { recursive: true });
  mkdirSync(path.join(repo, 'lessons'), { recursive: true });
  writeFileSync(path.join(repo, 'engine/lib.d/issue-state.sh'), 'old state writer\njq_arg_file() { :; }\n');
  writeFileSync(path.join(repo, 'engine/lesson-lints.mjs'), "classTag: 'exact-second-elapsed-grep'\n");
  mkdirSync(path.join(repo, 'engine'), { recursive: true });
  writeFileSync(path.join(repo, 'engine/jq-arg-safety.test.sh'), 'scan_files() { :; }\njq --slurpfile data file\n');
  const defaultSources = new Set(['engine/lib.d/issue-state.sh', 'engine/jq-arg-safety.test.sh']);
  for (const file of new Set(lessonLints.flatMap((lint) => Object.keys(lint.files)))) {
    if (defaultSources.has(file)) continue;
    const fixturePath = path.join(repo, file);
    mkdirSync(path.dirname(fixturePath), { recursive: true });
    writeFileSync(fixturePath, 'baseline fixture\n');
  }
  const rankingByLesson = new Map([
    { lesson_id: 'V936', incident_class_tag: 'state-single-writer', recurrence_count: 2 },
    { lesson_id: 'V975', incident_class_tag: 'large-json-never-on-argv', recurrence_count: 2 },
    ...rankingRows,
  ].map((row) => [row.lesson_id, row]));
  const ranking = { ranking: [...rankingByLesson.values()] };
  writeFileSync(path.join(repo, 'lessons/recurrence-ranking.json'), JSON.stringify(ranking));
  for (const file of Object.keys(headFiles)) {
    const fixturePath = path.join(repo, file);
    mkdirSync(path.dirname(fixturePath), { recursive: true });
    writeFileSync(fixturePath, 'baseline fixture\n');
  }
  git('init', '-q');
  git('config', 'user.name', 'Lesson lint test');
  git('config', 'user.email', 'lesson-lint-test@example.invalid');
  git('add', '.');
  commitAt(daysAgo(61), 'old lint');
  writeFileSync(path.join(repo, 'engine/lesson-lints.mjs'), "classTag: 'exact-second-elapsed-grep'\nlesson: 'V936'\n");
  git('add', '.');
  commitAt(daysAgo(10), 'young lint');
  const base = execFileSync('git', ['-C', repo, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
  writeFileSync(path.join(repo, 'engine/lib.d/issue-state.sh'), 'unguarded state writer\njq_arg_file() { :; }\nstamp=$(date +%Y-%m-%dT%H:%M:%SZ)\n');
  for (const [file, source] of Object.entries(headFiles)) {
    writeFileSync(path.join(repo, file), source);
  }
  if (touchRanking) {
    writeFileSync(path.join(repo, 'lessons/recurrence-ranking.json'), JSON.stringify({ ...ranking, fixture_head: true }));
  }
  git('add', '.');
  commitAt(new Date(now).toISOString(), 'head');
  return { repo, base, head: 'HEAD', cleanup: () => rmSync(repo, { recursive: true, force: true }) };
}

const runnerOwnedConfig = 'install -d -o "$runner_user" -g "$runner_user" -m 0700 "$runner_home/.config"';

const lessonLintFixtures = [
  {
    classTag: 'state-single-writer',
    sources: {
      'engine/lib.d/issue-state.sh': 'issue_transition_allowed() { :; }\nISSUE_TRANSITION_TABLE[open]=ready\n__issue_transition_lock_held=1\njq_arg_file() { :; }\n',
    },
  },
  {
    classTag: 'land-queue-serializes-nonproduct-landings',
    sources: {
      'engine/land-direct-main.sh': 'mem_mb >= 3072\nrequired_mb=3072\n',
      'engine/land-queue.sh': 'bash "${ZF_ENGINE_LIVE:-$QUEUE_ENGINE_DIR}/land-direct-main.sh" "$@"\n',
    },
  },
  {
    classTag: 'ci-runner-label-pool',
    sources: {
      'scripts/ops/provision-cihost-ci-runner.sh': ['runner_labels="${1:?}"', runnerOwnedConfig, ''].join('\n'),
    },
  },
  {
    classTag: 'large-json-never-on-argv',
    sources: {
      'engine/lib.d/issue-state.sh': 'jq_arg_file() { :; }\n',
      'engine/jq-arg-safety.test.sh': 'scan_files() { :; }\njq --slurpfile data file\n',
    },
  },
  {
    classTag: 'postsubmit-in-progress-masks-red',
    sources: {
      'engine/lib.d/ci-checks.sh': 'ci_main_completed_push_runs() { :; }\nstatus=completed&per_page=25&page=1\n',
    },
  },
  {
    classTag: 'commit-preflight-lone-negative',
    sources: {
      'scripts/branch-delivery-preflight.mjs': "option('--mode') ?? 'commit'\n['commit', 'push', 'release']\n",
    },
    touchRanking: true,
  },
  {
    classTag: 'worktree-stats-per-worktree-scans',
    sources: {
      'engine/worktree-lifecycle.sh': 'load_live_state() { :; }\nPROCESS_ARGS="$(ps -eo pid=,args=)"\nstats() {\n  load_live_state || return 1\n}\n',
    },
  },
  {
    classTag: 'worktree-reap-issue-query-failure',
    sources: {
      'engine/worktree-lifecycle.sh': 'load_rescue_issue_states() { :; }\nif ! load_rescue_issue_states; then\n  echo "rescue-ref sweep aborted"\n  phase=worktree-reap:rescue-issue-query\nfi\n',
    },
  },
  {
    classTag: 'write-guard-blocked-scratch-homes',
    sources: {
      'engine/write-guard.sh': '[[ -e "$agent_home/checkout" ]] || return 0\n',
    },
  },
  {
    classTag: 'github-egress-transient-fetch-retry',
    sources: {
      'engine/lib.d/transport.sh': 'git_fetch_bounded() { :; }\nZF_GIT_FETCH_TRANSIENT_RETRIES:-2\nhttp.lowSpeedTime=20\n',
    },
  },
  {
    classTag: 'hand-addendum-delivery-1011',
    sources: {
      'engine/land-queue.sh': 'hand_addendum_pending_for_report() { :; }\nqueue_hand_pending_addendum() { :; }\n.addenda.lock\n',
    },
  },
  {
    classTag: 'cihost-ci-rootless-anonymous-volume-age-bound',
    sources: {
      'engine/systemd/cihost-ci-rootless-volume-reclaim.sh': '24 hours ago\nlabel=com.docker.volume.anonymous\ndangling=true\n',
    },
  },
  {
    classTag: 'cihost-nexus-soft-deleted-blobs-fill-root',
    sources: {
      'scripts/ops/nexus-retention.py': 'blobstore.compact\nassetBlob.cleanup\n',
    },
  },
  {
    classTag: 'focused-test-filename-reference-miss',
    sources: {
      'engine/focused-test-paths.mjs': 'function filenameReferencedTests(files, filename) {\n  args.push(\'-F\', filename);\n}\n',
    },
  },
  {
    classTag: 'transient-github-reads-in-direct-main-landing',
    sources: {
      'engine/land-direct-main.sh': 'land_git_transport_retry() { :; }\n',
      'engine/land-queue.sh': '-E "http_proxy=$proxy_url"\nEnvironmentFile=$AGENT_HOME/env\n',
    },
  },
  {
    classTag: 'postsubmit-read-failed-landed-push',
    sources: {
      'engine/land-direct-main.sh': 'land_git_transport_retry land_git_network push\nlanding remains successful\n',
    },
  },
  {
    classTag: 'land-queue-network-and-worktree-recovery',
    sources: {
      'engine/land-queue.sh': 'QUEUE_SNAPSHOT_ERROR\ncould not recreate missing worktree from branch=\n',
    },
  },
  {
    classTag: 'failure-decisive-line-blind-rerun',
    sources: {
      'engine/lib.d/implement-gates.sh': 'implement_failure_class_key() { :; }\nblind_rerun_failure_paths() { :; }\n',
      'engine/lib.sh': 'last two implement failures share a stage\n',
    },
  },
  {
    classTag: 'cihost-units-landed-never-installed',
    sources: {
      'engine/land-direct-main.sh': 'cihost_sync_path() { :; }\nlanded but not installed on cihost\n',
    },
  },
  {
    classTag: 'hand-efficiency-regression-alarm',
    sources: {
      'engine/night/efficiency-regression.mjs': 'MIN_HISTORY_HOURS = 24\nfunction violates() { return false; }\n',
    },
  },
  {
    classTag: 'paused-implement-held-hands-redispatch',
    sources: {
      'engine/lib.d/holds.sh': 'scheduler_requeue_issue "$n" "hold owner $dead_owner is inactive"\nscheduler_requeue_issue "$n" "hold expired; $release_condition"\n',
      'engine/supervisor-holds.sh': 'scheduler_requeue_issue "$n" "supervisor hold $kind has no live owner"\n',
    },
  },
  {
    classTag: 'release-chain-gate-blames-preexisting-owner-content',
    sources: {
      'scripts/release/run-release.sh': 'record_preexisting_timing_miss() { :; }\nrecord_preexisting_e2e_failure() { :; }\n',
    },
  },
  {
    classTag: 'direct-main-dagger-prepush-suites',
    sources: {
      'engine/land-direct-main.sh': 'dispatch_pipeline_suites_after_landing "$main_sha"\nland_main_rebase_after_advance() { :; }\n',
    },
  },
  {
    classTag: 'worktree-reap-multi-commit-patch-equivalence',
    sources: {
      'engine/worktree-lifecycle.sh': 'main_patch_index_write_state\npatches_in_main\nmerged_pr_content_is_reachable\n',
    },
  },
  {
    classTag: 'repair-missing-open-disposition-reroute',
    sources: {
      'engine/mac-autopilot/scheduler.d/harvest-workers.sh': [
        'disposition_updated=',
        'missing_open_ids="$(jqf -c \'',
        '  .review_findings[-1] as $latest',
        '  | ($latest.all_findings // $latest.findings) as $findings',
        '  | if ($findings | type) != "array" or ($latest.dispositions | type) != "array" then',
        '      error("latest review record is missing findings or dispositions")',
        '    else',
        '      [$findings[]',
        '       | select(.status == "open")',
        '       | .id as $id',
        '       | select(any($latest.dispositions[]; .id == $id) | not)',
        '       | $id]',
        '      | unique',
        '      | sort',
        '    end',
        '\' <<<"$disposition_updated")"',
        'if [[ "$missing_open_ids" != \'[]\' ]]; then',
        '.stage=\\"repair-pending\\"',
        '.repair_hint=',
        '.author_dispositions_pending=true',
        '缺少 author disposition 的 open finding ID',
      ].join('\n'),
    },
  },
];

function runLintClassFixture(lint, sources, touchRanking = false) {
  const fixture = lintRepoFixture({
    headFiles: sources,
    rankingRows: [{
      lesson_id: lint.lesson,
      incident_class_tag: lint.classTag,
      recurrence_count: 2,
    }],
    touchRanking,
  });
  const lines = [];
  try {
    runLessonLints({ ...fixture, allShellFiles: false, log: (line) => lines.push(line) });
    const line = lines.find((entry) => entry.includes(`incident_class=${lint.classTag} `));
    assert.ok(line, `${lint.classTag} should be evaluated`);
    return line;
  } finally {
    fixture.cleanup();
  }
}

test('each registered lesson lint refuses a bad fixture and passes a good fixture', async (t) => {
  assert.deepEqual(
    lessonLintFixtures.map(({ classTag }) => classTag).sort(),
    lessonLints.map(({ classTag }) => classTag).sort(),
  );
  for (const lint of lessonLints) {
    const fixture = lessonLintFixtures.find(({ classTag }) => classTag === lint.classTag);
    const badSources = Object.fromEntries(Object.keys(fixture.sources).map((file) => [file, 'bad fixture\n']));
    await t.test(lint.classTag, () => {
      const expectedRefusal = lint.mode === 'observe' ? /verdict=would-fail\b/ : /verdict=fail\b/;
      assert.match(runLintClassFixture(lint, badSources, fixture.touchRanking), expectedRefusal);
      assert.match(runLintClassFixture(lint, fixture.sources, fixture.touchRanking), /verdict=pass\b/);
    });
  }
});

test('V7986 lesson lint identifies the VectA source', () => {
  const lint = lessonLints.find(({ classTag }) => classTag === 'repair-missing-open-disposition-reroute');
  assert.equal(lint.lesson, 'V7986');
  assert.equal(lint.source, 'vecta#7986');
  assert.equal(lint.mode, 'observe');
});

test('V915 accepts a target-configured runner pool and rejects a missing pool source or unsafe config ownership', () => {
  const lint = lessonLints.find(({ lesson }) => lesson === 'V915');
  const script = 'scripts/ops/provision-cihost-ci-runner.sh';
  const customPool = [
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n');
  const assertRefused = (source) => assert.match(
    runLintClassFixture(lint, { [script]: source }),
    /verdict=fail\b/,
  );

  assert.equal(lint.mode, 'enforce');
  assert.match(runLintClassFixture(lint, { [script]: customPool }), /verdict=pass\b/);
  assertRefused(runnerOwnedConfig);
  assert.match(runLintClassFixture(lint, {
    [script]: [
      "cat <<'TEXT'",
      'provisioning notes',
      'TEXT',
      'runner_labels="${CI_RUNNER_LABELS:?}"',
      runnerOwnedConfig,
    ].join('\n'),
  }), /verdict=pass\b/);
  assertRefused([
    "cat <<'TEXT'",
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    'TEXT',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'cat <<FIRST <<SECOND',
    'provisioning notes',
    'FIRST',
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    'SECOND',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'cat <<123',
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    '123',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    "cat <<'END!'",
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    'END!',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    "printf '%s\\n' 'runner_labels=\"${CI_RUNNER_LABELS:?}\"'",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "printf '%s\\n' 'install -d -o \"$runner_user\" -g \"$runner_user\" -m 0700 \"$runner_home/.config\"'",
  ].join('\n'));
  assertRefused(['runner_labels="fixture-ci,fixture-containers"', runnerOwnedConfig].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "runner_labels='fixture-ci,fixture-containers'",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "declare runner_labels='fixture-ci,fixture-containers'",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "runner_labels+='fixture-ci,fixture-containers'",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "runner_labels=('fixture-ci,fixture-containers')",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "printf -v runner_labels '%s' 'fixture-ci,fixture-containers'",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "read -r runner_labels <<< 'fixture-ci,fixture-containers'",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "read -r 'runner_labels' <<< 'fixture-ci,fixture-containers'",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "IFS= read -r runner_labels <<< 'fixture-ci,fixture-containers'",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "read -N 10 runner_labels <<< 'fixture-ci'",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "read -p 'Runner labels: ' runner_labels <<< 'fixture-ci'",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'CI_RUNNER_LABELS="fixture-ci,fixture-containers"',
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    ":; CI_RUNNER_LABELS='fixture-ci,fixture-containers'",
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    "if true; then CI_RUNNER_LABELS='fixture-ci,fixture-containers'; fi",
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    "set_pool() { CI_RUNNER_LABELS='fixture-ci,fixture-containers'; }",
    'set_pool',
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    "case \"$target\" in ci) CI_RUNNER_LABELS='fixture-ci,fixture-containers';; esac",
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    "for CI_RUNNER_LABELS in 'fixture-ci,fixture-containers'; do :; done",
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    "CI_RUNNER_LABELS[0]='fixture-ci,fixture-containers'",
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    "runner_labels[0]='fixture-ci,fixture-containers'",
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'configure() {',
    '  local CI_RUNNER_LABELS="fixture-ci,fixture-containers"',
    '  runner_labels="${CI_RUNNER_LABELS:?}"',
    '}',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    "declare CI_RUNNER_LABELS='fixture-ci,fixture-containers'",
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    "printf -v CI_RUNNER_LABELS '%s' 'fixture-ci,fixture-containers'",
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    "read -r CI_RUNNER_LABELS <<< 'fixture-ci,fixture-containers'",
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    'install -d -o root -g "$runner_user" -m 0700 "$runner_home/.config"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    'mkdir -p "$runner_home/.config"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
    'chown root "$runner_home/.config"',
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
    'chown root "$runner_home"/.config',
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    'config_path="$runner_home/.config"',
    'chown root "$config_path"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    'home="$runner_home"',
    'config="$home/.config"',
    'chown root "$config"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'if false; then',
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    'fi',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'if [ 1 -eq 0 ]; then',
    '  runner_labels="${CI_RUNNER_LABELS:?}"',
    'fi',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'if [ 1 -ne 1 ]; then',
    '  runner_labels="${CI_RUNNER_LABELS:?}"',
    'fi',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'if [ 1 -lt 0 ]; then',
    '  runner_labels="${CI_RUNNER_LABELS:?}"',
    'fi',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'unused() { runner_labels="${CI_RUNNER_LABELS:?}"; }',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    ':; unused() {',
    '  runner_labels="${CI_RUNNER_LABELS:?}"',
    '}',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    '(',
    '  runner_labels="${CI_RUNNER_LABELS:?}"',
    ')',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'pool_check=$(',
    '  runner_labels="${CI_RUNNER_LABELS:?}"',
    ')',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'pool_fd=<( ',
    '  runner_labels="${CI_RUNNER_LABELS:?}"',
    ')',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    '{',
    '  runner_labels="${CI_RUNNER_LABELS:?}"',
    '} | cat',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    '{',
    '  runner_labels="${CI_RUNNER_LABELS:?}"',
    '} &',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'shopt -u lastpipe',
    ': |',
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'while false; do',
    '  runner_labels="${CI_RUNNER_LABELS:?}"',
    'done',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    ':; if false; then',
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    'fi',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    'case "$target" in',
    '  ci)',
    '    runner_labels="${CI_RUNNER_LABELS:?}"',
    '    ;;',
    'esac',
    runnerOwnedConfig,
  ].join('\n'));
  assertRefused([
    "printf '<<END'",
    'runner_labels="${CI_RUNNER_LABELS:?}"',
    'install -d -o root -g "$runner_user" -m 0700 "$runner_home/.config"',
    'END',
    runnerOwnedConfig,
  ].join('\n'));
});

test('a Z stamp formatted in local time fails; a line with date -u, TZ=UTC0 or no Z passes', () => {
  const sources = {
    'engine/a.sh': [
      "printf -v now '%(%Y-%m-%dT%H:%M:%SZ)T' -1",
      "hit=1; printf -v now '%(%Y-%m-%dT%H:%M:%SZ)T' -1",
      'stamp=$(date +%Y-%m-%dT%H:%M:%SZ)',
      'stamp=$(date -d "@$t" +%FT%TZ)',
      'now=$(date -u +%Y-%m-%dT%H:%M:%SZ)',
      "TZ=UTC0 printf -v now '%(%Y-%m-%dT%H:%M:%SZ)T' -1",
      'n=$(date +%s)',
    ].join('\n'),
  };
  assert.deepEqual(utcStampFailures(Object.keys(sources), (file) => sources[file]), ['engine/a.sh:1', 'engine/a.sh:2', 'engine/a.sh:3', 'engine/a.sh:4']);
});

test('exact-second grep on an elapsed-seconds message fails; a regex over [0-9]+s passes', () => {
  const sources = {
    'engine/a.test.sh': [
      'grep -Fq "pid 9 still holds .scheduler.lock after 2s; starting anyway" "$log"',
      "grep -Fq 'intake budget spent at 3s: rows wait' \"$LOG\"",
      'grep -Eq "after [0-9]+s; starting anyway" "$log"',
      "grep -Fq 'intake skip counts refill=true' \"$LOG\"",
    ].join('\n'),
    'engine/b.mjs': 'grep -Fq "after 2s" x\n',
  };
  const failures = exactSecondFailures(Object.keys(sources), (file) => sources[file]);
  assert.deepEqual(failures, ['engine/a.test.sh:1', 'engine/a.test.sh:2']);
});

test('a deleted changed test file is skipped instead of failing the lint', () => {
  assert.deepEqual(exactSecondFailures(['engine/gone.test.sh'], () => { throw new Error('missing'); }), []);
});

test('bash builtins cannot receive an unquoted dynamic array subscript', () => {
  const sources = {
    'engine/a.sh': [
      'unset "A[$k]"',
      'unset -v "A[$k]"',
      'printf -v "A[$k]" %s v',
      'read -r "A[$k]"',
      'read -r -u 3 "A[$k]"',
      'test -v "A[$k]"',
      '[ -v "A[$k]" ]',
      'declare -n ref="A[$k]"',
      'local -n ref="A[$k]"',
      'typeset -n ref="A[$k]"',
      'unset A[$k]',
      "unset 'A[$k]'",
      'echo "${A[$k]+x}"',
      'A[$k]=v',
      '[[ -v A[$k] ]]',
      '(( A[$k]++ ))',
      'unset "A[fixed]"',
      '# unset "A[$k]"',
      'read -r -p "A[$k]" name',
      'declare value="A[$k]"',
      'printf \'%s\' -v "A[$k]"',
      'value=$(unset "A[$k]")',
      'value=`unset "A[$k]"`',
      'value=$(printf \')\'); unset "A[$k]"',
      'unset "A[${k}]"',
      'unset <(printf x) "A[$k]"',
    ].join('\n'),
    'engine/a.test.sh': 'unset "A[$k]"\n',
  };

  assert.deepEqual(
    arraySubscriptFailures(Object.keys(sources), (file) => sources[file]).sort(),
    [...Array.from({ length: 11 }, (_, index) => `engine/a.sh:${index + 1}`), 'engine/a.sh:22', 'engine/a.sh:23', 'engine/a.sh:24', 'engine/a.sh:25', 'engine/a.sh:26'].sort(),
  );
});

test('the landing lint applies to changed engine shell files', () => {
  const fixture = lintRepoFixture({ headFiles: { 'engine/subscript.sh': 'unset "A[$k]"\n' } });
  const lines = [];
  try {
    runLessonLints({ ...fixture, allShellFiles: false, log: (line) => lines.push(line) });
    assert.ok(lines.some((line) => line.includes('incident_class=bash-double-expanded-array-subscript verdict=fail')
      && line.includes('found="engine/subscript.sh:1"')
      && line.includes("unset 'A[$k]'")));
  } finally {
    fixture.cleanup();
  }
});

test('every registered lesson lint names its alternative and documentation when it refuses', () => {
  for (const lint of lessonLintRegistry) {
    assert.equal(typeof lint.alternative, 'string', `${lint.classTag} must register an alternative`);
    assert.notEqual(lint.alternative.trim(), '', `${lint.classTag} must register a non-empty alternative`);
    const refusal = formatLintRefusal(lint.alternative, 'fixture finding');
    assert(refusal.includes('found="fixture finding"'));
    assert(refusal.includes(`alternative=${JSON.stringify(lint.alternative)}`));
    assert(refusal.includes('documented_in=engine/lesson-lints.mjs'));
  }
  assert.throws(() => formatLintRefusal('', 'fixture finding'), /blessed alternative/);
  assert.throws(() => formatLintRefusal(undefined, 'fixture finding'), /blessed alternative/);
  const fixture = lintRepoFixture();
  const lines = [];
  try {
    assert.equal(runLessonLints({ ...fixture, allShellFiles: false, log: (line) => lines.push(line) }), 2);
    assert(lines.some((line) => line.includes('REFUSAL found=')
      && line.includes('alternative=')
      && line.includes('documented_in=engine/lesson-lints.mjs')));
  } finally {
    fixture.cleanup();
  }
});

test('a re-land without a changed registered test is refused with the revert and replay command', () => {
  const revertCommit = 'cb972d164ecee04ea5cbe940ec937857c25eb232';
  const head = 'a'.repeat(40);
  const pullRequest = { title: 'Reapply credentials policy', body: 'Reapplies #2056 after the revert.' };
  const detected = reLandPullRequest(pullRequest);
  assert.deepEqual(detected.sourcePrs, [2056]);
  const failure = reLandCheckFailure({
    ...pullRequest,
    paths: ['engine/config.mjs'],
    head,
    revertCommit,
    escapeTestRegistered: false,
  });
  assert.match(failure, new RegExp(revertCommit));
  assert.match(failure, /escape-test/);
  assert.match(failure, /mypc-exec <worktree> -- bash tools\/measure-revert-catchability\.sh/);
});

test('a re-land passes only when its changed registered escape test is reported caught', () => {
  const escapeTest = 'engine/credentials-model-policy.test.mjs';
  const replayResult = {
    status: 0,
    stdout: 'caught\n',
    stderr: `tests went red: ${escapeTest} rc=1\n`,
  };
  assert.equal(reLandCheckFailure({
    title: 'Reapply credentials policy',
    body: `Reapplies #2056 after the revert.\nescape-test: ${escapeTest}\n`,
    paths: [escapeTest],
    head: 'b'.repeat(40),
    revertCommit: 'cb972d164ecee04ea5cbe940ec937857c25eb232',
    escapeTestRegistered: true,
    replayResult,
  }), null);
  assert.match(reLandCheckFailure({
    title: 'Reapply credentials policy',
    body: `Reapplies #2056 after the revert.\nescape-test: ${escapeTest}\n`,
    paths: ['engine/config.mjs'],
    head: 'b'.repeat(40),
    revertCommit: 'cb972d164ecee04ea5cbe940ec937857c25eb232',
    escapeTestRegistered: true,
    replayResult,
  }), /escape test was not changed/);
  assert.match(reLandCheckFailure({
    title: 'Reapply credentials policy',
    body: `Reapplies #2056 after the revert.\nescape-test: ${escapeTest}\n`,
    paths: [escapeTest],
    head: 'b'.repeat(40),
    revertCommit: 'cb972d164ecee04ea5cbe940ec937857c25eb232',
    escapeTestRegistered: true,
    replayResult: { status: 0, stdout: 'not caught\n', stderr: '' },
  }), /replay=not caught/);
});

test('ordinary PRs are outside the re-land check', () => {
  assert.equal(reLandPullRequest({ title: 'Fix credentials policy', body: 'Refs #2056' }).candidate, false);
  assert.equal(reLandPullRequest({
    title: 'Fix credentials policy',
    body: 'The #2056 revert had retired a test.\n',
  }).candidate, false);
  const reapply = reLandPullRequest({
    title: 'Reapply credentials policy',
    body: 'Refs #2048\nThe #2056 revert had retired the regression.\n',
  });
  assert.equal(reapply.candidate, true);
  assert.deepEqual(reapply.sourcePrs, [2056]);
  const reverted = reLandPullRequest({
    title: 'Fix credentials policy',
    body: 'The original PR #2056 was reverted.\n',
  });
  assert.equal(reverted.candidate, true);
  assert.deepEqual(reverted.sourcePrs, [2056]);
  assert.equal(reLandPullRequest({
    title: 'Require replay proof for restored changes',
    body: 'The lint covers re-landed changes.\nHistorical replay outcomes: #1708, #1646, #2090.\n',
  }).candidate, false);
});

test('the exact merged historical re-lands remain clear of the pre-merge lint', () => {
  const historicalRelands = [
    {
      number: 1708,
      title: 'Re-land #1695 with a guard for the missing scheduler bridge helper',
      body: 'Re-lands #1695 (reverted as d325c25d after the VectA pin failed with a missing scheduler helper).',
    },
    {
      number: 1646,
      title: 'Re-land remaining gh callers through the transport wrapper (Refs #1432)',
      body: 'Re-land the eligible changes from #1633. The callers now load the GitHub transport wrapper.',
    },
    {
      number: 2090,
      title: 'Reapply credentials model policy and stabilize waiter sampling',
      body: 'Refs #2048\n\nThe #2056 revert had retired the credentials policy regression.',
    },
  ];
  for (const pullRequest of historicalRelands) {
    assert.equal(reLandPullRequest(pullRequest).candidate, true, `PR #${pullRequest.number} is a re-land`);
    assert.equal(reLandCheckFailure({ ...pullRequest, state: 'MERGED' }), null, `PR #${pullRequest.number} is already merged`);
  }
});

test('a same-class PR is refused until its registered escape test catches the original revert', () => {
  const revert = 'd4183450af948909b9937729259deb8637c90012';
  const escapeTest = 'engine/land-admit-cache-property.test.mjs';
  const record = {
    schema_version: 1,
    issue: 1910,
    culprit_sha: '4c8576a7e81703db7d3b686e886ed6aae9a5197a',
    red_sha: '1'.repeat(40),
    run_id: '46230650225',
    revert_sha: revert,
    workflow: 'engine-tests',
    failure_signature: 'engine-tests:engine/mac-autopilot/scheduler-gates.test.sh',
    source_paths: ['engine/land-admit.sh'],
  };
  const comment = `Confirmed revert incident class.\nSource path: engine/land-admit.sh\n<!-- zf-revert-incident-class:v1:${revert}:${Buffer.from(JSON.stringify(record)).toString('base64')} -->`;
  const [incident] = parseRevertIncidentClasses([{ number: 1910, state: 'OPEN', comments: [{ body: comment }] }]);
  assert.equal(incident.revert_sha, revert);
  assert.deepEqual(incident.source_paths, ['engine/land-admit.sh']);
  const replay = () => ({
    status: 0,
    stdout: 'caught\n',
    stderr: `tests went red: ${escapeTest} rc=1\n`,
  });
  const refusal = revertIncidentClassCheckFailure({
    body: 'Cache PR file lists by head SHA.',
    paths: ['engine/land-admit.sh'],
    classes: [incident],
    head: 'b'.repeat(40),
    testsForClass: () => [escapeTest],
    replay,
  });
  assert.match(refusal, /missing non-empty ## root-cause/);
  assert.match(refusal, /missing escape-test line/);
  assert.match(refusal, new RegExp(revert));

  const guardedBody = `Fixes #1910\n\n## root-cause\nThe cache key used the wrong revision.\n\n## recurrence-guard\nkind: test\nescape-test: ${escapeTest}\n`;
  assert.match(revertIncidentClassCheckFailure({
    body: guardedBody,
    paths: ['docs/readme.md'],
    classes: [incident],
    head: 'b'.repeat(40),
    testsForClass: () => [escapeTest],
    replay,
  }), /closing guard must change its source path or registered escape-test/);
  assert.equal(revertIncidentClassCheckFailure({
    body: guardedBody,
    paths: [escapeTest],
    classes: [incident],
    head: 'b'.repeat(40),
    testsForClass: () => [escapeTest],
    replay,
  }), null);
  const sourceGuardBody = `## root-cause\nThe cache key used the wrong revision.\n\n## recurrence-guard\nkind: test\nescape-test: ${escapeTest}\n`;
  assert.equal(revertIncidentClassCheckFailure({
    body: sourceGuardBody,
    paths: ['engine/land-admit.sh'],
    classes: [incident],
    head: 'b'.repeat(40),
    testsForClass: () => [escapeTest],
    replay,
  }), null);
});

test('a #1989-shaped same-path PR is refused after the #1989 revert until its escape test catches it', () => {
  const revert = 'aaa8a9eeab0730295227f6c653bfd1eab1e0b5e6';
  const escapeTest = 'engine/land-admit-cache-property.test.mjs';
  const record = {
    schema_version: 1,
    issue: 1989,
    culprit_sha: 'cfa341f699bce20df48fac4bdff99c7a4340c66e',
    red_sha: '2'.repeat(40),
    run_id: '46240000000',
    revert_sha: revert,
    workflow: 'engine-tests',
    failure_signature: 'engine-tests:engine/land-admit.test.sh',
    source_paths: ['engine/land-admit.sh'],
  };
  const comment = `Confirmed revert incident class.\nSource path: engine/land-admit.sh\n<!-- zf-revert-incident-class:v1:${revert}:${Buffer.from(JSON.stringify(record)).toString('base64')} -->`;
  const [incident] = parseRevertIncidentClasses([{ number: 1989, state: 'OPEN', comments: [{ body: comment }] }]);
  const replay = () => ({
    status: 0,
    stdout: 'caught\n',
    stderr: `tests went red: ${escapeTest} rc=1\n`,
  });
  const check = (body) => revertIncidentClassCheckFailure({
    body,
    paths: ['engine/land-admit.sh'],
    classes: [incident],
    head: 'c'.repeat(40),
    testsForClass: () => [escapeTest],
    replay,
  });
  const refusal = check('Cache PR file lists by head SHA in the admission path.');
  assert.match(refusal, /missing non-empty ## root-cause/);
  assert.match(refusal, /missing escape-test line/);
  assert.match(refusal, new RegExp(revert));

  assert.equal(check(`## root-cause\nThe cache key ignored the head SHA.\n\n## recurrence-guard\nkind: test\nescape-test: ${escapeTest}\n`), null);
});

test('a closed incident class remains active until main push suites pass on their own SHA', () => {
  const guardSha = 'a'.repeat(40);
  const incident = {
    issue_state: 'CLOSED',
    closed_at: '2026-12-12T00:00:00Z',
    guard_shas: [guardSha],
  };
  const greenRun = {
    created_at: '2026-12-11T23:59:59Z',
    event: 'push',
    head_branch: 'main',
    head_sha: guardSha,
    status: 'completed',
    conclusion: 'success',
    jobs: [
      { name: 'suites (0)', status: 'completed', conclusion: 'success' },
      { name: 'suites (1)', status: 'completed', conclusion: 'success' },
    ],
  };
  assert.equal(revertIncidentClassResolved(incident, []), false);
  assert.equal(revertIncidentClassResolved(incident, [greenRun]), true);
  assert.equal(revertIncidentClassResolved({ ...incident, guard_shas: [] }, [greenRun]), false);
  assert.equal(revertIncidentClassResolved(incident, [{
    ...greenRun,
    head_sha: 'b'.repeat(40),
  }]), false);
  assert.equal(revertIncidentClassResolved(incident, [{
    ...greenRun,
    event: 'workflow_dispatch',
  }]), false);
  assert.equal(revertIncidentClassResolved(incident, [{
    ...greenRun,
    jobs: [{ name: 'suites (0)', status: 'completed', conclusion: 'skipped' }],
  }]), false);
  assert.equal(revertIncidentClassResolved(incident, [{
    ...greenRun,
    head_sha: '',
  }]), false);
});

test('a reopened incident only inherits the guard SHA from its current close', () => {
  const oldSha = 'a'.repeat(40);
  const guardSha = 'b'.repeat(40);
  const issue = { state: 'CLOSED', closedAt: '2026-12-12T00:00:00Z' };
  const comments = [
    {
      created_at: '2026-12-10T00:00:00Z',
      body: `结案：land-queue ticket=12345678901234567890 sha=${oldSha} outcome=green`,
    },
    {
      created_at: '2026-12-12T00:00:02Z',
      body: `结案：land-queue ticket=12345678901234567890 sha=${guardSha} outcome=green`,
    },
  ];
  const mergedPullRequests = [
    {
      state: 'MERGED',
      baseRefName: 'main',
      mergedAt: '2026-12-10T00:00:00Z',
      mergeCommit: { oid: oldSha },
    },
    {
      state: 'MERGED',
      baseRefName: 'main',
      mergedAt: '2026-12-12T00:00:01Z',
      mergeCommit: { oid: guardSha },
    },
  ];
  assert.deepEqual(revertIncidentGuardShas(issue, comments, mergedPullRequests), [guardSha]);
});

test('unavailable pull-request metadata defers instead of refusing the PR', () => {
  const fixture = lintRepoFixture();
  const fakeBin = path.join(fixture.repo, 'bin');
  mkdirSync(fakeBin);
  writeFileSync(path.join(fakeBin, 'gh'), '#!/bin/sh\nexit 1\n', { mode: 0o755 });
  const originalPath = process.env.PATH;
  const lines = [];
  process.env.PATH = `${fakeBin}:${originalPath}`;
  try {
    assert.equal(runLessonLints({ ...fixture, pr: '303', allShellFiles: false, log: (line) => lines.push(line) }), 75);
    assert.ok(lines.some((line) => line.includes('incident_class=relanded-change-has-catching-test verdict=defer')));
    assert.ok(lines.every((line) => !line.includes('incident_class=relanded-change-has-catching-test verdict=fail')));
  } finally {
    process.env.PATH = originalPath;
    fixture.cleanup();
  }
});

test('an entry check comparing argv[1] without existsSync and realpathSync fails, in every plain form', () => {
  const sources = {
    'engine/a.mjs': 'if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {',
    'engine/b.mjs': 'if (import.meta.url === `file://${process.argv[1]}`) {',
    'engine/c.js': 'if (process.argv[1] && path.resolve(process.argv[1]) === SCRIPT_PATH) {',
    'engine/d.mjs': 'if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(SCRIPT_PATH)) {',
    'engine/e.mjs': 'if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(SCRIPT_PATH)) {',
    'engine/f.test.mjs': 'if (process.argv[1] === x) {',
  };
  assert.deepEqual(entryCheckFailures(Object.keys(sources), (file) => sources[file]), ['engine/a.mjs:1', 'engine/b.mjs:1', 'engine/c.js:1', 'engine/e.mjs:1']);
});

test('no engine script keeps a symlink-blind entry check', () => {
  const files = execFileSync('git', ['ls-files', 'engine'], { encoding: 'utf8' }).split('\n').filter(Boolean);
  assert.deepEqual(entryCheckFailures(files, (file) => readFileSync(file, 'utf8')), []);
});

test('the formal wiring lint runs on the head tree: refuses an unmapped model dir, passes once mapped', () => {
  const model = { 'engine/formal/fixture-model/Fixture.tla': 'MODULE Fixture\n', 'engine/formal/fixture-model/verify-model.test.sh': 'tla2tools.jar\n' };
  const refusals = (headFiles) => {
    const fixture = lintRepoFixture({ headFiles });
    const lines = [];
    try {
      runLessonLints({ ...fixture, allShellFiles: false, log: (line) => lines.push(line) });
      return lines.filter((line) => line.includes('formal-model-wired-to-ci') && line.includes('verdict=fail')).length;
    } finally {
      fixture.cleanup();
    }
  };
  assert.equal(refusals(model), 1);
  assert.equal(refusals({ ...model, 'engine/related-tests.d/fixture-model.json': '{"engine/lib.sh": ["engine/formal/fixture-model/verify-model.test.sh"]}' }), 0);
});

test('a lesson lint without a mode prints would-fail and does not fail the run', () => {
  const fixture = lintRepoFixture();
  const lint = lessonLints[0];
  const standaloneLint = utcStampLint;
  const originalMode = lint.mode;
  const originalStandaloneMode = standaloneLint.mode;
  const lines = [];
  try {
    delete lint.mode;
    delete standaloneLint.mode;
    assert.equal(runLessonLints({ ...fixture, allShellFiles: false, log: (line) => lines.push(line) }), 0, 'missing mode defaults to observe');
    assert(lines.some((line) => line.includes('lesson=V936') && line.includes('verdict=would-fail')));
    assert(lines.some((line) => line.includes('local-tz-z-stamp') && line.includes('verdict=would-fail')));
  } finally {
    if (originalMode === undefined) delete lint.mode;
    else lint.mode = originalMode;
    if (originalStandaloneMode === undefined) delete standaloneLint.mode;
    else standaloneLint.mode = originalStandaloneMode;
    fixture.cleanup();
  }
});

test('the ledger appends one row for each triggered lesson and standalone lint', () => {
  const fixture = lintRepoFixture();
  const ledger = path.join(fixture.repo, 'state/lesson-lints.jsonl');
  try {
    assert.equal(runLessonLints({ ...fixture, ledger, allShellFiles: false, log: () => {} }), 2);
    const rows = readFileSync(ledger, 'utf8').trim().split('\n').map((line) => JSON.parse(line));
    assert.deepEqual(rows.map(({ lesson, classTag, verdict }) => ({ lesson, classTag, verdict })), [
      { lesson: 'V936', classTag: 'state-single-writer', verdict: 'fail' },
      { lesson: 'V975', classTag: 'large-json-never-on-argv', verdict: 'pass' },
      { lesson: 'none', classTag: 'local-tz-z-stamp', verdict: 'fail' },
      { lesson: 'none', classTag: 'bash-double-expanded-array-subscript', verdict: 'pass' },
      { lesson: 'none', classTag: 'captured-command-error', verdict: 'pass' },
    ]);
    assert(rows.every((row) => /^[0-9a-f]{40}$/.test(row.head_sha) && Number.isFinite(Date.parse(row.utc_time))));
  } finally {
    fixture.cleanup();
  }
});

test('a ledger write failure is logged once and does not change the lint verdict', () => {
  const fixture = lintRepoFixture();
  const blocker = path.join(fixture.repo, 'not-a-directory');
  const lines = [];
  try {
    writeFileSync(blocker, 'file blocks ledger directory creation');
    assert.equal(runLessonLints({
      ...fixture,
      ledger: path.join(blocker, 'lesson-lints.jsonl'),
      allShellFiles: false,
      log: (line) => lines.push(line),
    }), 2);
    assert.equal(lines.filter((line) => line.includes('ledger-write-failed')).length, 1);
  } finally {
    fixture.cleanup();
  }
});

test('the lifecycle report lists old zero-trigger lints and excludes a young lint', () => {
  const fixture = lintRepoFixture();
  const ledger = path.join(fixture.repo, 'state/empty.jsonl');
  try {
    const script = fileURLToPath(new URL('./lesson-lints.mjs', import.meta.url));
    const report = execFileSync(process.execPath, [
      script,
      '--lifecycle',
      '--repo', fixture.repo,
      '--ledger', ledger,
      '--days', '30',
    ], { encoding: 'utf8' });
    assert(report.includes('classTag=exact-second-elapsed-grep mode=enforce triggers=0 fails=0 would-fails=0 age_days=61 age_source=git-log-class'));
    assert(report.includes('lesson=V936 classTag=state-single-writer mode=enforce triggers=0 fails=0 would-fails=0 age_days=10 age_source=git-log-lesson'));
    const retirementCandidates = report.split('candidates-to-retire:\n')[1];
    assert(retirementCandidates.includes('classTag=exact-second-elapsed-grep'));
    assert(!retirementCandidates.includes('classTag=state-single-writer'));
  } finally {
    fixture.cleanup();
  }
});

test('duplicate lifecycle identities are rejected before the lifecycle report starts', () => {
  const registry = [
    { lesson: 'V2197', classTag: 'duplicate-identity', mode: 'observe' },
    { lesson: 'V2197', classTag: 'duplicate-identity', mode: 'observe' },
  ];
  assert.throws(
    () => runLessonLintLifecycle({
      repo: process.cwd(),
      ledger: path.join(os.tmpdir(), 'lesson-lints-duplicate-identity.jsonl'),
      registry,
      log: () => assert.fail('duplicate registry must fail before reporting'),
    }),
    (error) => {
      assert.match(error.message, /duplicate lesson-lint lifecycle identity/);
      assert.match(error.message, /lesson=V2197 classTag=duplicate-identity/);
      return true;
    },
  );
  assert.throws(
    () => validateLessonLintRegistry(registry),
    /lesson=V2197 classTag=duplicate-identity/,
  );
});

test('lint execution rejects duplicate lifecycle identities before reading the diff', () => {
  const duplicate = { lesson: 'V2197', classTag: 'duplicate-execution', mode: 'observe' };
  lessonLintRegistry.push(duplicate, { ...duplicate });
  try {
    assert.throws(
      () => runLessonLints({ repo: process.cwd(), base: 'HEAD', allShellFiles: false, log: () => {} }),
      /lesson=V2197 classTag=duplicate-execution/,
    );
  } finally {
    lessonLintRegistry.splice(-2);
  }
});

test('distinct lesson and standalone identities each appear once in lifecycle output', () => {
  const registry = [
    { lesson: 'V2197', classTag: 'first-class', mode: 'observe' },
    { lesson: 'V2197', classTag: 'second-class', mode: 'observe' },
    { classTag: 'standalone-first', mode: 'observe' },
    { classTag: 'standalone-second', mode: 'observe' },
  ];
  const now = Date.parse('2026-01-01T00:00:00.000Z');
  const ledger = path.join(mkdtempSync(path.join(os.tmpdir(), 'lesson-lints-lifecycle-')), 'ledger.jsonl');
  writeFileSync(ledger, `${registry.map((lint) => JSON.stringify({
    lesson: lint.lesson,
    classTag: lint.classTag,
    verdict: 'pass',
    utc_time: new Date(now).toISOString(),
  })).join('\n')}\n`);
  const lines = [];
  try {
    runLessonLintLifecycle({ repo: process.cwd(), ledger, registry, now, log: (line) => lines.push(line) });
  } finally {
    rmSync(path.dirname(ledger), { recursive: true, force: true });
  }
  assert.deepEqual(lines.filter((line) => line.startsWith('lesson-lifecycle: lesson=')).map((line) => line.split(' mode=')[0]), [
    'lesson-lifecycle: lesson=V2197 classTag=first-class',
    'lesson-lifecycle: lesson=V2197 classTag=second-class',
    'lesson-lifecycle: lesson=none classTag=standalone-first',
    'lesson-lifecycle: lesson=none classTag=standalone-second',
  ]);
});
