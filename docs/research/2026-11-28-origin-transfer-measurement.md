# Origin transfer measurement for #2041

Status: partial. The original origin and measurement method remain unknown. The available records do not identify HTTP requests, paths, or the process behind each proxied destination. #1044 remains open.

## The 2026-11-12 claim

The case table describes the 4.3 GB per day as repeated pulls from an origin VPS. Commit `bac68f6c` introduced the table and calls it a traffic audit, but does not name the VPS, the records, or the calculation. The originating issue says the supervisor supplied the cases. Neither source identifies the original method.

The earlier 24-hour product VPS ingress measurement reported 208,865,635 response bytes and 116,887 requests. It does not identify the origin of the 2026-11-12 claim. No origin was contacted for this measurement.

## Factory host, 2026-11-28 UTC

The host monitor covers the UTC day. Its daily interface counters report 31,975,907,290 bytes in both directions and mark counter coverage complete. The first and last monitor records are at 00:00:24 and 23:59:15 UTC. These are host-wide records, so they include non-factory processes.

The table ranks the combined bytes observed for proxy destinations and sampled direct destinations. Up means client to destination; down means destination to client. The proxy rows count tunnel payload bytes, including protocol overhead, and direct rows are sampled socket counters. These methods do not give a complete ranking of all host traffic.

| Destination | Up bytes | Down bytes | Total bytes per day | Requests | Fetcher |
| --- | ---: | ---: | ---: | --- | --- |
| GitHub API via proxy | 186,859,664 | 6,935,904,109 | 7,122,763,773 | Unknown; 55,359 terminal tunnel rows | Unknown |
| ChatGPT via proxy | 1,711,265,343 | 4,991,322,131 | 6,702,587,474 | Unknown; 63,089 terminal tunnel rows | Unknown |
| GitHub via proxy | 50,153,246 | 4,530,204,651 | 4,580,357,897 | Unknown; 11,338 terminal tunnel rows | Unknown |
| Anthropic API via proxy | 2,596,161,786 | 94,154,019 | 2,690,315,805 | Unknown; 9,653 terminal tunnel rows | Unknown |
| Direct SSH destination, identity unconfirmed | 476,667,747 | 832,007,649 | 1,308,675,396 | Unknown | SSH for 1,308,640,869 bytes; process unknown for 34,527 bytes |

The proxy's 60-second `open` rows are increments; the `ok` and `fail` rows are final increments. A terminal row counts a tunnel that ended during the day, including failures. A tunnel can contain multiple HTTP requests and can start before the day began, so terminal rows are not request counts. HTTPS paths are not recorded. The direct sampler emits byte deltas for established sockets, not connection or request counts, and can miss short connections.

The proxy destination rows contain no process ID. A separate client-side sampler attributes 2,186,814,087 bytes to `gh` in the Zenoforge dispatch service, but has no destination key that can be joined to the proxy rows. The sampled upstream proxy connection accounts for 12,921,225,292 bytes in both directions. Proxy destination rows total 24,403,276,165 bytes; the two figures use different collectors and must not be added or treated as equivalent coverage.

Three proxied destinations each exceed 4.3 GB in both directions combined. None is established as the origin VPS or as a repeated object. The earlier ingress result and these destination totals do not justify closing #1044. A path-level measurement requires the original origin and its access records; request and fetcher attribution require records that link them to the destination.

## Commands

The commands below use `PROXY_BYTES_FILE` for the local `proxy-bytes` TSV and `TRAFFIC_MONITOR_FILE` for the local traffic monitor JSONL for 2026-11-28. The destination output can contain private host identifiers and must stay local. The table above uses public service names or an anonymous destination.

```sh
git log --all --format='%h %as %s' -S '4.3 GB' -- docs/design/AGENT-SCALE-PRINCIPLES.md
git show bac68f6c -- docs/design/AGENT-SCALE-PRINCIPLES.md
python3 -c 'import json,os; r=[json.loads(x) for x in open(os.environ["TRAFFIC_MONITOR_FILE"])]; print(r[0]["sampled_epoch"],r[-1]["sampled_epoch"],r[-1]["daily"]["wire_bytes"],r[-1]["daily"]["coverage"]["counter_coverage_complete"])'
LC_ALL=C awk -F '\t' 'NF==6 { up[$2]+=$3; down[$2]+=$4; if ($6=="ok" || $6=="fail") closed[$2]++ } END { for (t in up) printf "%.0f\t%.0f\t%.0f\t%d\t%s\n",up[t]+down[t],up[t],down[t],closed[t],t }' "$PROXY_BYTES_FILE" | sort -nr -k1,1 | head -10
LC_ALL=C awk -F '\t' 'NF==7 && $2=="direct" { split($7,a,":"); t=a[3] ":" a[4]; up[t]+=$3; down[t]+=$4; samples[t]++ } END { for (t in up) printf "%.0f\t%.0f\t%.0f\t%d\t%s\n",up[t]+down[t],up[t],down[t],samples[t],t }' "$PROXY_BYTES_FILE" | sort -nr -k1,1 | head -5
LC_ALL=C awk -F '\t' 'NF==7 && $2=="proxy" { up[$7]+=$3; down[$7]+=$4; samples[$7]++ } END { for (t in up) printf "%.0f\t%.0f\t%.0f\t%d\t%s\n",up[t]+down[t],up[t],down[t],samples[t],t }' "$PROXY_BYTES_FILE" | sort -nr -k1,1 | head -8
LC_ALL=C awk -F '\t' 'NF==7 && $2=="upstream" { up+=$3; down+=$4; n++ } END { printf "%.0f\t%.0f\t%.0f\t%d\n",up+down,up,down,n }' "$PROXY_BYTES_FILE"
LC_ALL=C awk -F '\t' 'NF==6 { up+=$3; down+=$4; status[$6]++ } END { printf "%.0f\t%.0f\t%.0f\t%d\t%d\t%d\n",up+down,up,down,status["ok"],status["open"],status["fail"] }' "$PROXY_BYTES_FILE"
```

Prior measurements: [the first ingress measurement](https://github.com/ZenoWangzy/zenoforge/issues/1044#issuecomment-7263339345) and [the earlier host survey](https://github.com/ZenoWangzy/zenoforge/issues/1044#issuecomment-7250133600).
