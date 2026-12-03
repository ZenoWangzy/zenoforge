def claim_login:
  if type == "string" then . else (.login // "") end;

def teammate_author($author; $authors):
  ($author | type) == "string" and ($authors | index($author | ascii_downcase)) != null;

def issue_claim_status($issue; $prs; $config; $owner):
  if ($issue | type) != "object" or (($issue.number | type) != "number") or (($issue.state | type) != "string") then null
  elif ($issue.state | ascii_upcase) != "OPEN" then false
  elif ($issue.assignees | type) != "array" or ($prs | type) != "array" then null
  elif (($config.teammate_pr_authors // []) | type) != "array"
    or any(($config.teammate_pr_authors // [])[]; type != "string" or . == "")
    or any($prs[]; ((.state // "OPEN") | type) != "string" or ((.author.login // "") | type) != "string" or ((.body // "") | type) != "string")
    or ($owner | type) != "string" or $owner == "" then null
  else
    ((($config.teammate_pr_authors // []) + [$owner]) | map(ascii_downcase)) as $authors
    | (any($issue.assignees[]; claim_login as $login | teammate_author($login; $authors))) as $assigned
    | if $assigned then true
      elif any($prs[];
        ((.state // "OPEN") | ascii_upcase) == "OPEN"
        and teammate_author(.author.login // ""; $authors)
        and ((.body // "") | test("(?i)(^|[^A-Za-z0-9_])(?:refs|fixes)[[:space:]:]+#\($issue.number)(?:\\b|$)"))) then true
      else false end
  end;
