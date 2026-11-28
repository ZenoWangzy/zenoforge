# Auto-pin retries archive the previous attempt
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** A retry archives the previous commit attempt in `.log.1` and starts a fresh current log; older archived attempts accumulate in `.log.1`.
> **Do not:** append prior attempts to the current log, because retry and refusal checks read that log to classify the current attempt.
> **Rejected:** appending all attempts into one log, which can make an earlier rate limit or refusal affect a later attempt.
> **Terms:** auto-pin, pin attempt, retry, `tools/auto-pin.sh`

Auto-pin's retry and refusal checks read the current log as the result of one attempt. Retrying the same commit therefore keeps prior output in `.log.1` while the current log contains only the latest attempt.
