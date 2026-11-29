source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d" && pwd -P)/codex-mcp.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d" && pwd -P)/worker-output-cap.sh"

# 派发与修复提示里「在哪跑测试」的措辞：scheduler.sh 在 INTEGRATION_RULE 原字面之后调 apply_test_host_rules。
# 未配测试 runner（$ZF_CONFIG_ROOT/config.json 的 .engine.test_exec 为空串，且未设 ZF_TEST_EXEC）时维持本机测试库
# 措辞（三个默认即原字面）；配了 runner 才改写：本机只跑 agent，测试/typecheck/build 经 runner 只跑受影响文件
# （创始人规则 2026-11-20：worker 在本机跑 vitest/build 挤占内存切片，11-21 一小时内 53 个派发因内存无处启动被跳过）。
VERIFY_RUN_RULE='，定向跑受影响测试与 typecheck 全绿。'
VERIFY_LEAD_RULE='本地定向验证全绿；'
CI_REPRO_RULE='失败的是集成测试就先在本机测试库复现（RUN_INTEGRATION=1 npx vitest run <文件>，PGTEST_URL 已配好），修到本地绿再 push'
apply_test_host_rules() { # 解析 .engine.test_exec（ZF_TEST_EXEC 优先，与 engine/bin/install-guard/guard 同序）；非空才覆盖上面的默认与本机集成规则
  local runner='' config_root host_rule
  if [[ -n "${ZF_TEST_EXEC:-}" ]]; then
    runner="$ZF_TEST_EXEC"
  else
    config_root="${ZF_CONFIG_ROOT:-}"
    if [[ -n "$config_root" && -f "$config_root/config.json" ]]; then
      runner="$(jq -r '.engine | if type == "object" then (.test_exec // empty) else empty end | select(type == "string" and length > 0)' \
        "$config_root/config.json" 2>/dev/null)" || runner=''
    fi
  fi
  [[ -n "$runner" ]] || return 0
  [[ "$runner" != '~/'* ]] || runner="${HOME:-/tmp}/${runner:2}"
  host_rule="本机只跑 agent：测试、typecheck、build 一律不在本机跑。要跑就经测试 runner 只跑受影响文件（改动文件及其相关测试，绝不跑整包或整套）：${runner} \"\$(git rev-parse --show-toplevel)\" -- <命令>。runner 退出码 75、125、127，或输出含 test host unavailable，即测试主机不可用：不要在本机改跑这条命令，在报告里写明哪条命令没跑与错误文本，照常 push 交给 PR 的 CI 验证。"
  INTEGRATION_RULE="改动涉及集成测试（*.integration.test.*、tests/integration/、迁移）时既不在本机跑、也不经测试 runner 跑，交给 PR 的 CI 验证。"
  VERIFY_RUN_RULE="。${host_rule}"
  VERIFY_LEAD_RULE="$host_rule"
  CI_REPRO_RULE='修复后直接 push，由本 PR 的 CI 验证；不在本机复现，单测经测试 runner 只跑受影响文件'
}

product_boundary_rule() { # 整块取得才输出；CLAUDE.md 缺失或被改写到某组关键词消失，就什么都不输出并返回 1
  local kws lines block=""
  (( ${#PRODUCT_BOUNDARY_SELECTORS[@]} )) || return 1
  for kws in "${PRODUCT_BOUNDARY_SELECTORS[@]}"; do
    lines="$(awk -v kws="$kws" 'BEGIN { n = split(kws, k, "|") }
      { for (i = 1; i <= n; i++) if (index($0, k[i]) == 0) next; print }' "$ROOT/CLAUDE.md" 2>/dev/null)"
    [[ -n "$lines" ]] || return 1
    block+=$'\n'"$lines"
  done
  printf '\n【项目指令原文（硬性边界；路由表可以不读，这几条不能丢）】%s' "$block"
}
unit_lane_class() { # unit-json → product|pipeline-system|direct-main|main-red|hot-patch|unknown
  # pipeline-system 单元走 direct-main；NEEDS-PR 转到 PR 车道后仍是 pipeline-system。台账里没有的单元按 unknown 处理。
  jqf -r 'if (.id // null) == null then "unknown"
    elif .main_red == true then "main-red"
    elif .hotpatch == true then "hot-patch"
    elif .lane == "direct-main" then "direct-main"
    elif any((.history // [])[]?; .stage == "needs-pr") then "pipeline-system"
    elif .lane == "pr" then "product"
    else "unknown" end' <<<"$1"
}
worker_rules() { # unit-json type provider
  [[ "$3" == codex ]] || return 0
  printf '%s%s' "$WORKER_POLL_RULE" "$WORKER_LARGE_FILE_RULE"
  if [[ "$(unit_lane_class "$1")" == product && ( "$2" == implement || "$2" == repair ) ]]; then
    # 读取范围规则说"硬性边界已附在下面"：边界块取不到就不豁免路由表，worker 照旧读项目指令。
    local boundary
    if boundary="$(product_boundary_rule)"; then printf '%s%s' "$WORKER_READ_SCOPE_RULE" "$boundary"; fi
  fi
}

claude_session_file_for_id() { compgen -G "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/*/$1.jsonl" | head -n1; }

codex_session_service_tier() {
  [[ -r "$1" ]] || return 0
  jqf -r 'select(.payload.type == "thread_settings_applied") | .payload.thread_settings.service_tier // empty' "$1" 2>/dev/null | tail -n 1 || true
}

# Claude 实现 worker 的工具面：只写自己的工作目录，只推单元分支（direct-main 车道完全不推，与 Codex 实现提示一致）。
# 2026-11-18：允许 git rm/mv，因为 VectA 6942 的改号 0222 没法删旧文件（只动 worker 自己 repo 的 tracked 文件，不放行裸 rm/mv）。
# 没有 OS 沙箱：这是权限规则，不是隔离；测试运行器仍会执行 worker 写的代码（Codex 实现同样是 danger-full-access，见 SECURITY.md）。
claude_implement_tools() { # workdir unit → --allowedTools 值
  local workdir="$1" unit="$2" branch tools
  tools="Grep,Glob,Read(/$workdir/**),Edit(/$workdir/**),Write(/$workdir/**),Bash(cd:*),Bash(pwd),Bash(echo:*),Bash(printf:*),Bash(sed:*),Bash(sort:*),Bash(uniq:*),Bash(cat:*),Bash(ls:*),Bash(head:*),Bash(tail:*),Bash(wc:*),Bash(grep:*),Bash(rg:*),Bash(jq:*),Bash(mkdir:*),Bash(git status:*),Bash(git diff:*),Bash(git log:*),Bash(git show:*),Bash(git add:*),Bash(git commit:*),Bash(git stash:*),Bash(git merge:*),Bash(git fetch:*),Bash(git rm:*),Bash(git mv:*),Bash(git rev-parse:*),Bash(git merge-base:*),Bash(git ls-files:*),Bash(git ls-tree:*),Bash(git branch --show-current),Bash(gh pr view:*),Bash(gh pr diff:*),Bash(gh pr checks:*),Bash(gh pr list:*),Bash(gh issue view:*),Bash(pnpm:*),Bash(npx vitest:*),Bash(node --test:*),Bash(bash *.test.sh),Bash(node scripts/branch-delivery-preflight.mjs:*),Bash(node engine/verification-plan.mjs:*)"
  local g
  for g in status diff log show add commit stash merge fetch rm mv rev-parse merge-base ls-files; do tools+=",Bash(git -C $workdir $g:*)"; done
  [[ -z "${SUP:-}" ]] || tools+=",Read(/$SUP/**)"
  branch="$(git -C "$workdir" symbolic-ref --short -q HEAD 2>/dev/null || true)"
  if [[ "$(unit_field "$unit" '.lane // empty')" != direct-main && "$branch" =~ ^[A-Za-z0-9._/-]+$ && "$branch" != main ]]; then
    tools+=",Bash(git push origin $branch),Bash(git push -u origin $branch),Bash(git -C $workdir push origin $branch),Bash(git -C $workdir push -u origin $branch)"
  fi
  printf '%s' "$tools"
}

claude_review_tools() { # workdir unit → read-only inspection tools
  local workdir="$1"
  printf 'Grep,Glob,Read(/%s/**),Bash(pwd),Bash(git status:*),Bash(git diff:*),Bash(git log:*),Bash(git show:*),Bash(git rev-parse:*),Bash(git merge-base:*),Bash(git ls-files:*),Bash(gh pr view:*),Bash(gh pr diff:*),Bash(gh pr checks:*),Bash(gh issue view:*),Bash(head:*),Bash(tail:*),Bash(wc:*),Bash(cat:*),Bash(ls:*),Bash(grep:*),Bash(rg:*),Bash(jq:*),Bash(sort:*),Bash(uniq:*)' "$workdir"
}

claude_review_disallowed_tools() { # explicit deny list protects the review contract if an allowlist changes
  printf '%s' 'Edit,Write,Bash(git add:*),Bash(git commit:*),Bash(git push:*),Bash(git stash:*),Bash(git merge:*),Bash(git fetch:*),Bash(pnpm:*),Bash(npx vitest:*),Bash(node --test:*),Bash(python3 *.test.py),Bash(bash *.test.sh),Bash(bash tools/test-receipt.sh:*)'
}

# 实现/修复：claude -p stream-json；repair 在同一提供方与模型、会话文件仍在时 --resume（session id 来自上一次 result 流）。
# 不加载用户设置/钩子/MCP/技能/记忆（--safe-mode --setting-sources "" --strict-mcp-config），权限 dontAsk 只认上面的白名单。
build_claude_implement_command() { # type model effort unit prompt failure workdir [report-only-resume] [expected-session-id]
  local type="$1" model="$2" effort="$3" unit="$4" prompt="$5" failure="$6" workdir="$7" report_only="${8:-false}" expected_session_id="${9:-}" prior session_id cold_prompt tools=Read,Grep,Glob allowed=Read,Grep,Glob
  local -a resume=() common=()
  local note="
（本次运行只能写当前工作目录，无权写其他路径：把完整报告正文作为最终回答输出，调度器会原样落盘为报告。Bash 只认白名单单条命令：git status/diff/log/show/add/commit/stash/merge/fetch、git push origin 本单元分支、pnpm、npx vitest、node --test、bash <file>.test.sh、node scripts/branch-delivery-preflight.mjs、rg/grep/sed/cat/ls/head/tail/wc/jq；一条被拒就拆成白名单单条命令重试，命令不要以 cd 或变量赋值开头，不要用子 shell 和重定向到工作目录以外；被拒也不能放弃交付，git add、git commit、git push origin 本单元分支 这三条单独命令始终可用，改完必须用它们提交并推送，不要换路绕过。）"
  matt_codex_context_prepare "$workdir"
  [[ -z "$MATT_CODEX_CONTEXT_NOTE" ]] || prompt+="$MATT_CODEX_CONTEXT_NOTE"
  prompt+="$(matt_instruction_context_text "$MATT_CODEX_INSTRUCTIONS_ROOT")"
  prompt+="$note"; cold_prompt="$prompt"
  if [[ "$type" == repair ]]; then
    prior="$(unit_field "$unit" '.sessions.repair // {}')"
    session_id="$(jqf -r '.id // empty' <<<"$prior")"
    CODEX_PATH_REASON=no-recorded-session
    if [[ "$(unit_field "$unit" '.merge_rebase_pending // false')" == true ]]; then CODEX_PATH_REASON=merge-rebase-fresh
    elif [[ "$session_id" =~ $SESSION_RE ]]; then
      if [[ "$(jqf -r '.provider // empty' <<<"$prior")" != claude ]]; then CODEX_PATH_REASON=provider-changed
      elif [[ "$(jqf -r '.model // empty' <<<"$prior")" != "$model" ]]; then CODEX_PATH_REASON=model-changed
      elif [[ -z "$(claude_session_file_for_id "$session_id")" ]]; then CODEX_PATH_REASON=session-files-missing
      elif [[ -z "$failure" ]]; then CODEX_PATH_REASON=no-new-failure
      elif last_review_side_failed "$(jqf -c --arg id "$unit" '[.units[] | select(.id==$id)][0] // {}' "$UNITS")"; then CODEX_PATH_REASON=review-side-failure
      else
        CODEX_MODE=resume; CODEX_PATH_REASON=same-provider-model; CODEX_SESSION_ID="$session_id"
        resume=(--resume "$session_id"); prompt="$failure$note"
      fi
    fi
  fi
  [[ "$(unit_field "$unit" '.merge_rebase_pending // false')" == true || "$(unit_field "$unit" '.self_fix_active // false')" != true || "$CODEX_MODE" == resume ]] || return 1
  # A report-only continuation is read-only and never starts fresh or in another session (the codex branch's rule).
  [[ "$report_only" != true || ( "$CODEX_MODE" == resume && "$CODEX_SESSION_ID" == "$expected_session_id" ) ]] || return 1
  [[ "$report_only" == true ]] || { tools=Read,Edit,Write,Grep,Glob,Bash; allowed="$(claude_implement_tools "$workdir" "$unit")"; }
  WORKER_STDOUT_REPORT=0  # stream-json 不是报告：harvest 从 result 行取最终回答
  CODEX_USAGE_START='{"input_tokens":0,"cached_input_tokens":0,"output_tokens":0}'  # result 行是本次调用自己的用量
  common=(--model "$model" --effort "$effort" --output-format stream-json --verbose \
    --settings '{"env":{"CLAUDE_CODE_DISABLE_CLAUDE_MDS":"1"}}' --permission-mode dontAsk --safe-mode --setting-sources "" --strict-mcp-config \
    --tools "$tools" --allowedTools "$allowed")
  CODEX_COMMAND=(claude -p "$prompt" ${resume[@]+"${resume[@]}"} "${common[@]}")
  # codex-repair-run.sh falls back to this cold start when a resume dies before any work.
  CODEX_FRESH_COMMAND=(claude -p "$cold_prompt" "${common[@]}")
}

# models.<role> = [model, effort, service_tier?]；provider selects codex, claude, or zcode CLI.
build_codex_command() { # type model effort unit cold-prompt [new-failure] [workdir] [provider] [report-only-resume] [expected-session-id]
  local type="$1" model="$2" effort="$3" unit="$4" prompt="$5" failure="${6-$5}" workdir="${7:-${ROOT:-$PWD}}" provider="${8:-$(provider_of "$2")}" report_only="${9:-false}" expected_session_id="${10:-}" sandbox_mode="danger-full-access" session_id="" session_file="" stored_service_tier="" usage prompt_arg role tier self_fix prior prior_model config_arg review_allowed_tools claude_cli_tools zcode_mode=yolo context_note
  local -a tier_args=() codex_config_args=() zcode_cmd=()
  local output_tokens
  CODEX_MODE=fresh; CODEX_SERVICE_TIER=""
  CODEX_SESSION_ID=""
  CODEX_PATH_REASON=initial
  WORKER_STDOUT_REPORT=0
  CODEX_USAGE_START='{"input_tokens":0,"cached_input_tokens":0,"output_tokens":0}'
  if [[ "$report_only" == true ]]; then
    [[ "$type" == repair && ( "$provider" == codex || "$provider" == claude ) && -n "$expected_session_id" ]] || return 1
    sandbox_mode=read-only
  fi
  if [[ "$type" == review || "$type" == rereview ]]; then
    sandbox_mode=read-only
    zcode_mode=plan
    prompt+=$'\n\n本次评审工作目录只读。不要修改、提交或推送，也不要运行测试命令（测试可能在工作目录留下文件）。可用只读证据命令：git diff/show/log/rev-parse/status、rg、grep、cat、jq、gh pr view/diff/checks、gh issue view。已确认缺陷保持 open，在报告中给出修复建议，交由 repair 阶段处理。若问题只能由测试证明，保留 finding 并设 status 为 unverified，rerun_command 写待运行的测试命令，rerun_output 写明未运行，交给 repair 或引擎自测；P0/P1 unverified 用 NOT_READY。'
  fi
  prompt+="$(worker_rules "$(jqf -c --arg id "$unit" '[.units[] | select(.id==$id)][0] // {}' "$UNITS")" "$type" "$(provider_of "$model")")"
  prompt_arg="$prompt"
  [[ "$report_only" != true ]] || failure="$prompt_arg"
  self_fix="$(unit_field "$unit" '.self_fix_active // false')"
  if [[ "$provider" == zcode ]]; then
    [[ "$type" == implement || "$type" == repair || "$type" == review || "$type" == rereview ]] || return 1
    WORKER_STDOUT_REPORT=1
    CODEX_USAGE_START=null
    # The GLM CLI comes from the shared resolver (config engine.zcode_bin / bundle / PATH),
    # never a bare `zcode` on PATH: the host may only carry the worker bundle.
    mapfile -t zcode_cmd < <(zf_zcode_bin_argv 2>/dev/null)
    (( ${#zcode_cmd[@]} > 0 )) || return 1
    # 11-21: six zcode reviews in plan mode put the report into the plan-exit call; stdout held a 1-line stub with no VERDICT.
    [[ "$type" != review && "$type" != rereview ]] || prompt_arg+=$'\n（把完整报告正文作为最终回答输出，调度器会原样落盘到上述报告路径。当前是 plan 模式，只为保证目录只读：不要调用 ExitPlanMode，不要尝试写报告文件，不要等待批准；最终回答本身就是报告全文，含唯一一行 VERDICT。）'
    CODEX_COMMAND=(env -u GH_TOKEN -u GITHUB_TOKEN NODE_USE_ENV_PROXY=1 "BASH_MAX_OUTPUT_LENGTH=$(worker_output_cap_chars)" "${zcode_cmd[@]}" -p "$prompt_arg" --cwd "$workdir" --mode "$zcode_mode")
    return 0
  fi
  if [[ "$provider" == claude && ( "$type" == implement || "$type" == repair ) ]]; then
    build_claude_implement_command "$type" "$model" "$effort" "$unit" "$prompt_arg" "$failure" "$workdir" "$report_only" "$expected_session_id"
    return $?
  fi
  if [[ "$provider" == claude ]]; then
    [[ "$type" == review || "$type" == rereview ]] || return 1
    matt_codex_context_prepare "$workdir"
    [[ -z "$MATT_CODEX_CONTEXT_NOTE" ]] || prompt_arg+="$MATT_CODEX_CONTEXT_NOTE"
    prompt_arg+="$(matt_instruction_context_text "$MATT_CODEX_INSTRUCTIONS_ROOT")"
    # Review report stays on stdout; plan mode and explicit denies keep the review clone read-only.
    # --strict-mcp-config：不加载用户级 MCP 服务器（4 个评审曾拉起 426 个进程、2.5 GB 内存，且 chrome-devtools 会碰用户浏览器）。
    WORKER_STDOUT_REPORT=1
    CODEX_USAGE_START=null  # Claude is not measured by Codex cumulative counters.
    # 用户级 PreToolUse hook（rtk）把 git log/diff 改写成 rtk git …，白名单不匹配，评审 worker 不加载 hook。
    review_allowed_tools="$(claude_review_tools "$workdir" "$unit")"
    claude_cli_tools="Read,Grep,Glob,Bash"
    CODEX_COMMAND=(claude -p "$prompt_arg
（把完整报告正文作为最终回答输出，调度器会原样落盘到上述报告路径。本次评审只读：不要编辑、提交、推送或运行测试；发现问题时保持 finding 为 open 并写明修复建议，由 repair 阶段处理。
当前目录就是评审目录：git 命令直接写「git diff ...」，不要加「-C <dir>」「--no-pager」，也不要「cd ... &&」。可用命令：git diff/log/show/rev-parse/merge-base/ls-files/status、gh pr view/diff/checks、gh issue view、head/tail/wc/cat/ls/grep/rg/jq/sort/uniq。优先用 Read/Grep 工具读代码。）" \
      --settings '{"disableAllHooks":true,"env":{"CLAUDE_CODE_DISABLE_CLAUDE_MDS":"1"}}' --add-dir "$ENGINE_ROOT/.agents/skills" --add-dir "$ENGINE_ROOT/engine/prompts" \
      --model "$model" --effort "$effort" --permission-mode plan --strict-mcp-config \
      --tools "$claude_cli_tools" --allowedTools "$review_allowed_tools" --disallowedTools "$(claude_review_disallowed_tools)")
    return 0
  fi
  matt_codex_context_prepare "$workdir"
  context_note="$MATT_CODEX_CONTEXT_NOTE"
  if [[ -n "$context_note" ]]; then
    prompt_arg+="$context_note"
    failure+="$context_note"
  fi
  tier="${11:-}"; [[ -n "$tier" ]] || tier="$(jqf -r --arg m "$model" '[.models[] | select(type=="array") | select(.[0]==$m) | .[2] // empty][0] // empty' <<<"$CFG")"
  [[ -n "$tier" ]] || tier="${PICK_SERVICE_TIER:-default}"
  tier_args=(--config "service_tier=\"$tier\""); CODEX_SERVICE_TIER="$tier"
  while IFS= read -r config_arg; do codex_config_args+=("$config_arg"); done < <(codex_mcp_disable_args)
  codex_config_args+=("${CODEX_PLUGINS_OFF_ARGS[@]}")
  # Every codex type gets the cap; implement keeps its older, tighter 8000.
  output_tokens="$(worker_output_cap_tokens)"
  [[ "$type" != implement ]] || (( output_tokens <= 8000 )) || output_tokens=8000
  codex_config_args+=(-c "tool_output_token_limit=$output_tokens")
  # Persistent implementer sessions: never add --ephemeral here.
  codex_mcp_context_mode_sentinel_dir "${TMPDIR:-/tmp}" && CODEX_FRESH_COMMAND=(codex exec "${MATT_CODEX_CONTEXT_ARGS[@]}" -m "$model" -c "model_reasoning_effort=$effort" ${tier_args[@]+"${tier_args[@]}"} "${CODEX_ENV_ARGS[@]}" \
    ${codex_config_args[@]+"${codex_config_args[@]}"} -s "$sandbox_mode" --json "$prompt_arg") || return 1
  if [[ "$type" == repair ]]; then
    prior="$(unit_field "$unit" '.sessions.repair // {}')"
    session_id="$(jqf -r '.id // empty' <<<"$prior")"
    CODEX_PATH_REASON=no-recorded-session
    if [[ "$(unit_field "$unit" '.merge_rebase_pending // false')" == true ]]; then CODEX_PATH_REASON=merge-rebase-fresh
    elif [[ "$session_id" =~ $SESSION_RE ]]; then
      [[ "$report_only" != true || "$session_id" == "$expected_session_id" ]] || return 1
      session_file="$(session_file_for_id "$session_id")"
      stored_service_tier="$(codex_session_service_tier "$session_file")"
      prior_model="$(jqf -r '.model // empty' <<<"$prior")"
      if [[ "$(jqf -r '.provider // empty' <<<"$prior")" != codex ]]; then
        CODEX_PATH_REASON=provider-changed
      elif [[ "$prior_model" != "$model" && ( -z "$prior_model" || ( "$self_fix" != true && "$report_only" != true ) ) ]]; then
        CODEX_PATH_REASON=model-changed
      elif [[ -z "$session_file" ]]; then
        CODEX_PATH_REASON=session-files-missing
      elif [[ -z "$failure" ]]; then
        CODEX_PATH_REASON=no-new-failure
      elif last_review_side_failed "$(jqf -c --arg id "$unit" '[.units[] | select(.id==$id)][0] // {}' "$UNITS")"; then
        CODEX_PATH_REASON=review-side-failure
      elif [[ "$self_fix" != true ]] && ! { usage="$(session_tokens_for_id "$session_id")"; [[ "$usage" =~ ^[0-9]+$ ]] && (( usage < ${REPAIR_RESUME_MAX_RAW:-20000000} )); }; then
        # Repair cutoff on cumulative raw (cached input counts, so it is no context size). 2026-11-05..08: 93 cold repairs after the old 8M cutoff cost 208k fresh each; resumes at 8-20M cost 116k. A self-fix always continues.
        CODEX_PATH_REASON=session-too-large
      elif [[ "$stored_service_tier" == priority || "$stored_service_tier" == fast ]]; then
        CODEX_PATH_REASON="stored-service-tier-$stored_service_tier"
      else
        CODEX_MODE=resume
        CODEX_PATH_REASON=same-provider-model
        if [[ "$prior_model" != "$model" ]]; then
          model="$prior_model"
          CODEX_RESUME_MODEL="$model"
          CODEX_PATH_REASON=resume-prior-model
        fi
        CODEX_SESSION_ID="$session_id"
        CODEX_USAGE_START="$(session_usage_for_id "$session_id")"
        if [[ "$report_only" == true && "$session_id" != "$expected_session_id" ]]; then return 1; fi
        codex_mcp_context_mode_sentinel_dir "${TMPDIR:-/tmp}" && CODEX_COMMAND=(codex exec "${MATT_CODEX_CONTEXT_ARGS[@]}" -s "$sandbox_mode" resume "$session_id" -m "$model" \
          -c "model_reasoning_effort=$effort" ${tier_args[@]+"${tier_args[@]}"} "${CODEX_ENV_ARGS[@]}" \
          ${codex_config_args[@]+"${codex_config_args[@]}"} --json "$failure") || return 1
        return 0
      fi
      if [[ "$CODEX_PATH_REASON" != provider-changed && "$prior_model" != "$model" && ( "$self_fix" == true || "$report_only" == true ) ]]; then
        CODEX_PATH_REASON=model-changed
      fi
    fi
  fi
  # A report-only continuation must not silently become a fresh repair run when
  # its existing Codex session is missing, too large, or otherwise unusable.
  [[ "$report_only" != true || "$CODEX_PATH_REASON" == stored-service-tier-* ]] || return 1
  if [[ "$type" == "rereview" ]]; then
    role="$(session_role "$type")"
    session_id="$(jqf -r --arg id "$unit" --arg role "$role" '[.units[] | select(.id==$id) | .session_ids[$role] // empty][0] // empty' "$UNITS")"
    if [[ "$session_id" =~ $SESSION_RE ]]; then
      session_file="$(session_file_for_id "$session_id")"
      stored_service_tier="$(codex_session_service_tier "$session_file")"
      local snapshot; snapshot="$(session_usage_for_id "$session_id")"
      usage="$(jqf -r 'if .==null then empty else .raw end' <<<"$snapshot")"
      # 阈值比累计 raw（input+output），不比 fresh：9M raw 而 fresh 只有 0.3M 的会话仍要冷启动；按 fresh 比会让
      # 500 个可续的修复派发里 464 个改成续会话。
      if [[ "$stored_service_tier" == priority || "$stored_service_tier" == fast ]]; then
        CODEX_PATH_REASON="stored-service-tier-$stored_service_tier"
      elif [[ "$self_fix" == true ]] || { [[ "$usage" =~ ^[0-9]+$ ]] && (( usage < 8000000 )); }; then
        CODEX_MODE=resume
        CODEX_SESSION_ID="$session_id"
        CODEX_USAGE_START="$snapshot"
        prompt_arg="继续沿用本会话已有上下文，仅处理本次增量任务，不重读未变化背景：$prompt"
        codex_mcp_context_mode_sentinel_dir "${TMPDIR:-/tmp}" && CODEX_COMMAND=(codex exec "${MATT_CODEX_CONTEXT_ARGS[@]}" -s "$sandbox_mode" resume "$session_id" -m "$model" \
          -c "model_reasoning_effort=$effort" ${tier_args[@]+"${tier_args[@]}"} "${CODEX_ENV_ARGS[@]}" \
          ${codex_config_args[@]+"${codex_config_args[@]}"} --json "$prompt_arg") || return 1
        return 0
      fi
    fi
  fi
  # A deterministic self-fix must never silently switch to a fresh worker.
  [[ "$(unit_field "$unit" '.merge_rebase_pending // false')" == true || "$self_fix" != true || "$CODEX_PATH_REASON" == stored-service-tier-* ]] || return 1
  # --json（两种模式一致）：stdout 变为 JSONL 事件流（thread.started / turn.completed 用量），worker 日志即事件源，
  # 回收时由 usage_reader 落进原生事件库；人类可读输出只在非 --json 模式存在，legacy 日志的页脚解析保留给旧 worker。
  CODEX_COMMAND=("${CODEX_FRESH_COMMAND[@]}")
}

# 每个单元独占一个隔离 clone（L8：worker 不进主 checkout）；clone 放磁盘而非 tmpfs /tmp。
# branch 为空 → detached 于最新 origin/main；require_remote=1 时分支必须已在 origin（repair）。
# 目标提交在调度器自己的对象库里就从 $ROOT 取，没有或对不上才走 GitHub；worker clone 的 origin 仍是 GitHub URL。
fetch_local_first() { # dir ref-in-ROOT dest-ref-in-dir want-sha
  local dir="$1" src="$2" dest="$3" want="$4"
  [[ "$want" =~ $SHA_RE ]] || return 1
  [[ "$(git -C "$ROOT" rev-parse -q --verify "$src^{commit}" 2>/dev/null)" == "$want" ]] || return 1
  git -C "$dir" fetch -q --no-tags "$ROOT" "+$src:$dest" 2>/dev/null \
    && [[ "$(git -C "$dir" rev-parse -q --verify "$dest^{commit}" 2>/dev/null)" == "$want" ]]
}
