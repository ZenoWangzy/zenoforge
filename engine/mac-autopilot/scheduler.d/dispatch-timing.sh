dmark() {
  local now=${EPOCHREALTIME/[.,]/} elapsed detail step=$1 callee=${3:-$1} cpu_now=""
  [[ -n "${dispatch_step_at:-}" ]] || return 0
  cpu_snapshot && cpu_now=$CPU_SAMPLE_MS || :
  elapsed=$(( now - dispatch_step_at ))
  if (( elapsed >= 2000000 )); then
    case "$callee" in after_* | advisor_harvest | stop_loss_check | stop_loss_escalate | feature_plan) ;;
      *)
        detail="dispatch detail $callee"
        [[ -z "${id:-}" ]] || detail+=" unit=$id"
        [[ "${2:-0}" == 0 ]] || detail+=" result=failed"
        say "$detail secs=$((elapsed / 1000000))s" || : ;;
    esac
  fi
  dispatch_step_secs[$step]=$(( ${dispatch_step_secs[$step]:-0} + elapsed )); dispatch_step_counts[$step]=$(( ${dispatch_step_counts[$step]:-0} + 1 ))
  if [[ "$cpu_now" =~ ^[0-9]+$ && "${dispatch_step_cpu_at:-}" =~ ^[0-9]+$ ]] && (( cpu_now >= dispatch_step_cpu_at && ${dispatch_step_cpu[$step]:-0} >= 0 )); then dispatch_step_cpu[$step]=$(( ${dispatch_step_cpu[$step]:-0} + cpu_now - dispatch_step_cpu_at )); else dispatch_step_cpu[$step]=-1; fi
  dispatch_step_at=$now; dispatch_step_last=$step; dispatch_step_cpu_at=$cpu_now
}
dstep() { local step=$1 callee=$2 rc=0; shift 2; "$callee" "$@" || rc=$?; dmark "$step" "$rc" "$callee"; return $rc; }
dcapture() { local var=$1 step=$2 callee=$3 rc=0 out; shift 3; out="$("$callee" "$@")" || rc=$?; printf -v "$var" %s "$out"; dmark "$step" "$rc" "$callee"; return $rc; }
dispatch_steps_say() {
  (( ${#dispatch_step_secs[@]} )) || return 0
  local step_name step_time CPU_DELTA step_line="dispatch detail steps refill=$local_refill"
  while IFS= read -r step_name; do
    printf -v step_time '%d.%03d' $(( dispatch_step_secs[$step_name] / 1000000 )) $(( dispatch_step_secs[$step_name] % 1000000 / 1000 ))
    cpu_delta 0 "${dispatch_step_cpu[$step_name]:-}"; step_line+=" $step_name=${step_time}s/${dispatch_step_counts[$step_name]}/cpu=${CPU_DELTA}s"
  done < <(for step_name in "${!dispatch_step_secs[@]}"; do printf '%s %s\n' "${dispatch_step_secs[$step_name]}" "$step_name"; done | sort -k1,1nr -k2,2 | cut -d' ' -f2)
  say "$step_line"
}
