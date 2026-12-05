#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.d/transport.sh"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$SCRIPT_DIR/config.sh"
REPO_DIR="${REPO_DIR:-${ZF_REPO_DIR:-$SCRIPT_DIR/..}}"
coord_source_if_enabled
source "$SCRIPT_DIR/roadmap.sh" # gh_bound_query_run: the label reads are GraphQL and stay under the per-query limit
repo="${ZF_GH_REPO:-${ZF_REPO:?ZF_REPO is not set}}"
class=""
title=""
body_file=""
lane="pipeline-system"
extra_labels=()
labels=()
attachments=()

usage() {
  echo "usage: $0 --class stable-slug --title title --body-file path [--lane pipeline-system|product] [--label name] [--attach path] [--repo owner/name]" >&2
}

while (($#)); do
  case "$1" in
    --class) class="${2:-}"; shift 2 ;;
    --title) title="${2:-}"; shift 2 ;;
    --body-file) body_file="${2:-}"; shift 2 ;;
    --lane) lane="${2:-}"; shift 2 ;;
    --label) extra_labels+=("${2:-}"); shift 2 ;;
    --attach) attachments+=("${2:-}"); shift 2 ;;
    --repo) repo="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 64 ;;
  esac
done

[[ "$class" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || { usage; exit 64; }
[[ "$lane" == pipeline-system || "$lane" == product ]] || { usage; exit 64; }
[[ -n "$title" && -n "$repo" && -r "$body_file" ]] || { usage; exit 64; }
for attachment in "${attachments[@]}"; do
  [[ -n "$attachment" && -f "$attachment" && -r "$attachment" && ! -L "$attachment" ]] || { usage; exit 64; }
done
if [[ "$lane" == pipeline-system ]]; then
  labels=(pipeline-system ready-for-agent)
else
  labels=(bug priority:top needs-triage)
fi
labels+=(auto-filed)
for label in "${extra_labels[@]}"; do
  found=0
  for existing_label in "${labels[@]}"; do
    [[ "$existing_label" == "$label" ]] && { found=1; break; }
  done
  (( found )) || labels+=("$label")
done
for label in "${labels[@]}"; do
  [[ "$label" =~ ^[[:alnum:]][[:alnum:]_:-]{0,49}$ ]] || { usage; exit 64; }
done

marker="<!-- zf-incident-class:$class -->"
legacy_marker="<!-- v""ecta-incident-class:$class -->"
legacy_bot_comment_marker='<!-- v''ecta-agent-comment -->'
bot_comment_marker='<!-- zf-agent-comment -->'
body_has_bot_comment_marker() {
  grep -Fq "$bot_comment_marker" "$1" || grep -Fq "$legacy_bot_comment_marker" "$1"
}
if grep -Eq '<!--[[:space:]]*(vecta|zf)-incident-class:' "$body_file"; then
  echo "pipeline-issue-upsert: body must not supply its own class marker" >&2
  exit 64
fi

lock_dir="${ZF_ISSUE_LOCK_DIR:-${HOME:?HOME is required}/.zenoforge/issue-create-locks}"
mkdir -p -- "$lock_dir"
exec 9>"$lock_dir/pipeline-system-$class.lock"
flock -x 9
issue_claim_key="lock-issue-create-$class"
issue_claim_owner=""
issue_claim_owned=0
repeated_body=""
new_body=""
release_issue_claim() {
  [[ "$issue_claim_owned" == 1 ]] || return 0
  issue_claim_owned=0
  coord_release "$issue_claim_key" "$issue_claim_owner" >/dev/null 2>&1 || :
}
upsert_cleanup() {
  [[ "$BASHPID" == "$$" ]] || return 0
  release_issue_claim
  rm -f -- "${repeated_body:-}" "${new_body:-}"
}
trap upsert_cleanup EXIT
if coord_remote_enabled; then
  issue_claim_owner="$(coord_new_owner)" || {
    echo "pipeline-issue-upsert: could not create issue claim owner; no issue created" >&2
    exit 1
  }
  if coord_acquire "$issue_claim_key" "$issue_claim_owner" issue-upsert "$class" "issue-create-$class" create; then
    issue_claim_owned=1
  else
    claim_status=$?
    if (( claim_status == 1 )); then
      echo "pipeline-issue-upsert: another host owns the issue-create claim; retry later" >&2
      exit 0
    fi
    echo "pipeline-issue-upsert: issue-create claim is unknown; no issue created" >&2
    exit 1
  fi
fi

issue_args=(--method GET --paginate --slurp "repos/$repo/issues" --raw-field state=open --field per_page=100)
if [[ "$lane" == pipeline-system ]]; then issue_args+=(--raw-field labels=pipeline-system); fi
issue_pages="$(gh api "${issue_args[@]}")" || {
  echo "pipeline-issue-upsert: could not read open issues; no issue created" >&2
  exit 1
}
issues="$(jq -ce '
  if type != "array" or any(.[]; type != "array") then error("expected paginated issue arrays")
  else [.[][] | select(has("pull_request") | not) | {number,title,body}]
  end
' <<< "$issue_pages")" || {
  echo "pipeline-issue-upsert: invalid open issue list; no issue created" >&2
  exit 1
}
jq -e 'type == "array" and all(.[]; (.number | type) == "number")' <<< "$issues" >/dev/null || {
  echo "pipeline-issue-upsert: invalid open issue list; no issue created" >&2
  exit 1
}

matches="$(jq -c --arg marker "$marker" --arg legacy_marker "$legacy_marker" \
  '[.[] | select((.body // "") | (contains($marker) or contains($legacy_marker)))] | sort_by(.number)' <<< "$issues")"
existing="$(jq -r '.[0].number // empty' <<< "$matches")"
if [[ -n "$existing" ]]; then
  release_issue_claim
  repeated_body="$(mktemp)"
  comment_key="comment:$existing:$class"
  {
    printf 'Repeated occurrence for %s class `%s`.\n\n' "$lane" "$class"
    zf_normalize_bot_comment_markers < "$body_file"
    if ! body_has_bot_comment_marker "$body_file"; then
      printf '\n%s\n' "$bot_comment_marker"
    fi
  } > "$repeated_body"
  if [[ "${ZF_COORD:-off}" == on ]]; then
    printf '\n\n<!-- zf-intent:%s -->\n' "$comment_key" >> "$repeated_body"
  fi
  comment_args=(gh issue comment "$existing" --repo "$repo" --body-file "$repeated_body")
  for attachment in "${attachments[@]}"; do comment_args+=(--attach "$attachment"); done
  comment_claim="$(effect_claim_for "$comment_key")" || exit 1
  effect_run "$comment_claim" "$comment_key" comment -- "${comment_args[@]}"
  printf 'commented issue #%s for class %s (open matches=%s)\n' \
    "$existing" "$class" "$(jq 'length' <<< "$matches")"
  exit 0
fi

# Labels are repository state. Read the current set once and create missing
# lane/custom labels before the issue write, following issue-state.sh's label-heal pattern.
existing_labels="$(gh_bound_query_run pipeline-issue-upsert 200 -- \
  gh label list --repo "$repo" --limit __ZF_QUERY_PAGE__ --json name -q '.[].name')" || {
  echo "pipeline-issue-upsert: could not read repository labels; no issue created" >&2
  exit 1
}
for label in "${labels[@]}"; do
  grep -qx -- "$label" <<<"$existing_labels" && continue
  if ! gh label create "$label" --repo "$repo" --color ededed \
    --description "Zenoforge pipeline issue label" >/dev/null 2>&1; then
    existing_labels="$(gh_bound_query_run pipeline-issue-upsert 200 -- \
      gh label list --repo "$repo" --limit __ZF_QUERY_PAGE__ --json name -q '.[].name')" || {
      echo "pipeline-issue-upsert: could not verify label $label; no issue created" >&2
      exit 1
    }
    grep -qx -- "$label" <<<"$existing_labels" || {
      echo "pipeline-issue-upsert: could not create label $label; no issue created" >&2
      exit 1
    }
  fi
  existing_labels+=$'\n'"$label"
done

new_body="$(mktemp)"
{
  zf_normalize_bot_comment_markers < "$body_file"
  printf '\n\n%s\n' "$marker"
  if ! body_has_bot_comment_marker "$body_file"; then
    printf '%s\n' "$bot_comment_marker"
  fi
} > "$new_body"
create_args=(gh issue create --repo "$repo")
for label in "${labels[@]}"; do create_args+=(--label "$label"); done
create_args+=(--title "$title" --body-file "$new_body")
for attachment in "${attachments[@]}"; do create_args+=(--attach "$attachment"); done
url="$(REPO="$repo" ZF_PIPELINE_ISSUE_UPSERT_HELPER=1 ZF_COORD_SCOPE="issue-create:$issue_claim_key" ZF_COORD_OWNER="$issue_claim_owner" \
  bash "$SCRIPT_DIR/roadmap-issue-create.sh" "${create_args[@]}")" || exit 1
[[ "$url" =~ /issues/([1-9][0-9]*)$ ]] || {
  echo "pipeline-issue-upsert: issue create returned no issue URL" >&2
  exit 1
}
printf 'created %s for class %s\n' "$url" "$class"
