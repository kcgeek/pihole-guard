#!/usr/bin/env bash
# Query reports from Pi-hole's long-term database.
#
#   sudo ./scripts/report.sh                     summary of the last 24 hours
#   sudo ./scripts/report.sh summary 7           ...of the last 7 days
#   sudo ./scripts/report.sh devices [days]      per-device totals and blocks by category
#   sudo ./scripts/report.sh device <ip> [days]  what one device tried to reach
#   sudo ./scripts/report.sh top [days] [n]      most-blocked domains
#   sudo ./scripts/report.sh ai [days]           AI services attempts, by device
#   sudo ./scripts/report.sh tv [days]           smart-TV telemetry attempts, by device
#   sudo ./scripts/report.sh threats [days]      malware/phishing domains hit
#   sudo ./scripts/report.sh bypass [days]       DNS-bypass attempts (DoH lookups, hijacked queries)
#   sudo ./scripts/report.sh export YYYY-MM-DD [dir]   one day of queries to CSV (gzipped)
#
# Pi-hole writes queries to its database once a minute, so the newest
# minute may not show yet. Live view: pihole tail, or the web Query Log.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
require_root "$@"
[[ -r $FTL_DB ]] || die "No query database at $FTL_DB (is Pi-hole installed?)"

# Optional config, for ROUTER_IP and CSV_EXPORT_DIR.
cfg="${PG_CONFIG:-$PG_ROOT/config.env}"
# shellcheck source=../config.env
[[ -f $cfg ]] && source "$cfg"

num() { [[ ${1:-} =~ ^[0-9]+$ ]] || die "Expected a number, got '${1:-}'"; echo "$1"; }

# q: every query in the window, with category, device name and readable status.
# Gravity hits store list_id as -(adlist id + 2); see FTL dnsmasq_interface.c.
base_cte() {
    local where=$1
    cat <<EOF
ATTACH '$GRAVITY_DB' AS g;
WITH names AS (SELECT ip, max(name) AS name FROM network_addresses
               WHERE name IS NOT NULL AND name <> '' GROUP BY ip),
q AS (
  SELECT qq.id, qq.timestamp, qq.type, qq.status, qq.domain, qq.client,
         COALESCE(n.name, '') AS name, qq.reply_type, qq.reply_time,
         qq.status IN (1,4,5,6,7,8,9,10,11,15,16,18) AS blocked,
         CASE
           WHEN qq.status IN (1,9) AND qq.list_id < 0 THEN
             COALESCE((SELECT CASE WHEN a.comment LIKE '$TAG:%' THEN substr(a.comment, length('$TAG:') + 1)
                                   ELSE 'list #' || a.id END
                       FROM g.adlist a WHERE a.id = -qq.list_id - 2), 'deleted list')
           WHEN qq.status IN (1,9)    THEN 'blocklist'
           WHEN qq.status IN (4,10)   THEN 'regex'
           WHEN qq.status IN (5,11)   THEN 'denylist'
           WHEN qq.status = 16        THEN 'special'
           WHEN qq.status IN (6,7,8,18) THEN 'upstream'
           WHEN qq.status = 15        THEN 'busy'
           ELSE ''
         END AS category
  FROM queries qq LEFT JOIN names n ON n.ip = qq.client
  WHERE $where
)
EOF
}

since() { echo "timestamp >= CAST(strftime('%s','now') AS INT) - $1 * 86400"; }

run() { pihole-FTL sqlite3 -ni -column -header "$FTL_DB" "$1"; }

heading() { printf '\n%s\n' "$*"; printf '%*s\n' "${#1}" '' | tr ' ' '-'; }

cmd=${1:-summary}; shift || true
case $cmd in
summary)
    days=$(num "${1:-1}")
    heading "Last $days day(s)"
    run "$(base_cte "$(since "$days")")
SELECT printf('%,d', count(*)) AS queries,
       printf('%,d', sum(blocked)) AS blocked,
       printf('%.1f%%', 100.0 * sum(blocked) / max(count(*), 1)) AS blocked_pct,
       count(DISTINCT client) AS devices
FROM q;"
    heading "Blocked by category"
    run "$(base_cte "$(since "$days")")
SELECT category, printf('%,d', count(*)) AS blocked, count(DISTINCT client) AS devices
FROM q WHERE blocked GROUP BY category ORDER BY count(*) DESC;"
    ;;
devices)
    days=$(num "${1:-1}")
    heading "Devices, last $days day(s)"
    run "$(base_cte "$(since "$days")")
SELECT client, substr(name, 1, 28) AS name,
       printf('%,d', count(*)) AS queries,
       printf('%.0f%%', 100.0 * sum(blocked) / count(*)) AS blocked,
       sum(category = 'ads') AS ads, sum(category = 'tv') AS tv,
       sum(category = 'threats') AS threats,
       sum(category IN ('ai','ai-strict')) AS ai,
       sum(category = 'bypass') AS bypass
FROM q GROUP BY client ORDER BY count(*) DESC;"
    if [[ -n ${ROUTER_IP:-} ]]; then
        printf '\nNote: queries from the router (%s) include devices with hard-coded DNS\nredirected by your router rules; see: report.sh bypass\n' "$ROUTER_IP"
    fi
    ;;
device)
    ip=${1:?Usage: report.sh device <ip> [days]}
    [[ $ip =~ ^[0-9A-Fa-f:.]+$ ]] || die "Invalid IP '$ip'"
    days=$(num "${2:-1}")
    heading "Device $ip, last $days day(s): blocked domains"
    run "$(base_cte "$(since "$days") AND client = '$ip'")
SELECT domain, category, count(*) AS hits, datetime(max(timestamp), 'unixepoch', 'localtime') AS last_seen
FROM q WHERE blocked GROUP BY domain, category ORDER BY hits DESC LIMIT 40;"
    heading "Device $ip: most queried allowed domains"
    run "$(base_cte "$(since "$days") AND client = '$ip'")
SELECT domain, count(*) AS hits FROM q WHERE NOT blocked GROUP BY domain ORDER BY hits DESC LIMIT 20;"
    ;;
top)
    days=$(num "${1:-1}"); n=$(num "${2:-25}")
    heading "Top $n blocked domains, last $days day(s)"
    run "$(base_cte "$(since "$days")")
SELECT domain, category, printf('%,d', count(*)) AS hits, count(DISTINCT client) AS devices
FROM q WHERE blocked GROUP BY domain ORDER BY count(*) DESC LIMIT $n;"
    ;;
ai|tv|threats)
    days=$(num "${1:-7}")
    cats="'$cmd'"; [[ $cmd == ai ]] && cats="'ai','ai-strict'"
    heading "$cmd: blocked attempts by device, last $days day(s)"
    run "$(base_cte "$(since "$days")")
SELECT client, substr(name, 1, 24) AS name, domain, count(*) AS hits,
       datetime(max(timestamp), 'unixepoch', 'localtime') AS last_seen
FROM q WHERE blocked AND category IN ($cats)
GROUP BY client, domain ORDER BY client, hits DESC;"
    if [[ $cmd == ai ]]; then
        heading "AI services reached by devices in the ai-allowed group"
        run "$(base_cte "$(since "$days")")
SELECT client, substr(name, 1, 24) AS name, domain, count(*) AS hits
FROM q WHERE NOT blocked AND (
  domain IN ('chatgpt.com','claude.ai','gemini.google.com','copilot.microsoft.com','perplexity.ai','meta.ai','grok.com')
  OR domain LIKE '%.openai.com' OR domain LIKE '%.anthropic.com' OR domain LIKE '%.chatgpt.com')
GROUP BY client, domain ORDER BY hits DESC LIMIT 30;"
    fi
    ;;
bypass)
    days=$(num "${1:-7}")
    heading "Lookups of encrypted-DNS servers (DoH) and bypass signals, last $days day(s)"
    run "$(base_cte "$(since "$days")")
SELECT client, substr(name, 1, 24) AS name, domain, category, count(*) AS hits
FROM q WHERE blocked AND category IN ('bypass','special')
GROUP BY client, domain ORDER BY hits DESC LIMIT 40;"
    if [[ -n ${ROUTER_IP:-} ]]; then
        heading "Queries arriving from the router ($ROUTER_IP): hard-coded DNS caught by redirect"
        run "$(base_cte "$(since "$days") AND client = '$ROUTER_IP'")
SELECT domain, count(*) AS hits, sum(blocked) AS blocked FROM q GROUP BY domain ORDER BY hits DESC LIMIT 25;"
    fi
    ;;
export)
    day=${1:?Usage: report.sh export YYYY-MM-DD [dir]}
    [[ $day =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "Date must be YYYY-MM-DD"
    dir=${2:-${CSV_EXPORT_DIR:-/var/log/pihole-guard}}
    install -d -m 0750 "$dir"
    out="$dir/queries-$day.csv.gz"
    start=$(date -d "$day 00:00" +%s); end=$(date -d "$day 00:00 + 1 day" +%s)
    pihole-FTL sqlite3 -ni -csv -header "$FTL_DB" "$(base_cte "timestamp >= $start AND timestamp < $end")
SELECT datetime(timestamp, 'unixepoch', 'localtime') AS time, client, name AS device, domain,
       CASE type WHEN 1 THEN 'A' WHEN 2 THEN 'AAAA' WHEN 3 THEN 'ANY' WHEN 4 THEN 'SRV' WHEN 5 THEN 'SOA'
                 WHEN 6 THEN 'PTR' WHEN 7 THEN 'TXT' WHEN 8 THEN 'NAPTR' WHEN 9 THEN 'MX' WHEN 10 THEN 'DS'
                 WHEN 11 THEN 'RRSIG' WHEN 12 THEN 'DNSKEY' WHEN 13 THEN 'NS' WHEN 15 THEN 'SVCB'
                 WHEN 16 THEN 'HTTPS' ELSE 'OTHER' END AS qtype,
       CASE WHEN blocked THEN 'blocked' WHEN status IN (3,17) THEN 'cached'
            WHEN status IN (2,12,13) THEN 'forwarded' ELSE 'other' END AS result,
       category,
       CASE reply_type WHEN 1 THEN 'NODATA' WHEN 2 THEN 'NXDOMAIN' WHEN 3 THEN 'CNAME' WHEN 4 THEN 'IP'
                       WHEN 5 THEN 'DOMAIN' WHEN 6 THEN 'RRNAME' WHEN 7 THEN 'SERVFAIL' WHEN 8 THEN 'REFUSED'
                       WHEN 9 THEN 'NOTIMP' WHEN 11 THEN 'DNSSEC' ELSE '' END AS reply,
       round(reply_time * 1000, 1) AS reply_ms
FROM q ORDER BY timestamp;" | gzip -9 > "$out.tmp"
    mv "$out.tmp" "$out"
    chmod 0640 "$out"
    rows=$(( $(zcat "$out" | wc -l) - 1 )); (( rows < 0 )) && rows=0
    ok "$rows queries written to $out"
    ;;
-h|--help|help)
    sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'
    ;;
*)
    die "Unknown report '$cmd'. Try: report.sh help"
    ;;
esac
