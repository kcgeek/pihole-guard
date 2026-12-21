#!/usr/bin/env bash
# Apply config.env and lists/ to an installed Pi-hole. Safe to re-run any time.
# Usage: sudo ./configure.sh [--no-gravity] [--reorder]
#   --reorder  re-create all pihole-guard lists in adlists.conf order (use after
#              adding new lists, so reports credit the most specific category)
set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"

require_root "$@"
load_config
command -v pihole >/dev/null 2>&1 || die "Pi-hole is not installed. Run ./install.sh first."

RUN_GRAVITY=yes
REORDER=no
for arg in "$@"; do
    case $arg in
        --no-gravity) RUN_GRAVITY=no ;;
        --reorder)    REORDER=yes ;;
        *) die "Unknown option '$arg' (use --no-gravity or --reorder)" ;;
    esac
done
[[ $REORDER == yes ]] && RUN_GRAVITY=yes

GROUPS_ALL=(Default ai-allowed strict)
DASHBOARD=${DASHBOARD:-yes}
[[ $DASHBOARD == yes || $DASHBOARD == no ]] || die "DASHBOARD must be yes or no"
[[ ${HISTORY_DAYS:-730} =~ ^[0-9]+$ ]] || die "HISTORY_DAYS must be a number"

# ---------------------------------------------------------------- settings
info "Applying Pi-hole settings"
ftl_set dns.upstreams '["127.0.0.1#5335"]'
ftl_set dns.queryLogging true
ftl_set misc.privacylevel 0
ftl_set database.maxDBdays "$RETENTION_DAYS"
ftl_set dns.listeningMode LOCAL
ftl_set dns.blocking.mode NULL
[[ -n ${INTERFACE:-} ]] && ftl_set dns.interface "$INTERFACE"
# Block the signals browsers and phones use to switch to their own encrypted DNS.
ftl_set dns.specialDomains.mozillaCanary true
ftl_set dns.specialDomains.iCloudPrivateRelay true
ftl_set dns.specialDomains.designatedResolver true
# Ask the router for device names so logs show names, not just IPs.
if [[ -n ${ROUTER_IP:-} ]]; then
    ftl_set dns.revServers "[\"true,$LAN_CIDR,$ROUTER_IP#53,$LOCAL_DOMAIN\"]"
fi
# Web admin: HTTPS, reachable only from the LAN and this machine.
ftl_set webserver.port "$WEB_PORTS"
ftl_set webserver.acl "+127.0.0.1,+[::1],+$LAN_CIDR"

# ---------------------------------------------------------------- custom lists
# lists/custom/<name>.txt (plain domains) -> /etc/pihole/pihole-guard/custom-<name>.txt
# in ||domain^ form, so every entry also blocks its subdomains.
info "Building your custom lists (lists/custom/)"
install -d -m 0755 "$PG_ETC"
bad=0
for f in "$PG_ROOT"/lists/custom/*.txt; do
    name=$(basename "$f" .txt)
    [[ $name =~ ^[a-z0-9-]+$ ]] || die "Custom list names may only use a-z, 0-9 and '-': $f"
    tmp=$(mktemp); n=0; count=0
    while IFS= read -r raw || [[ -n $raw ]]; do
        n=$((n + 1))
        if d=$(normalize_domain "$raw"); then
            [[ -n $d ]] && { printf '||%s^\n' "$d" >> "$tmp"; count=$((count + 1)); }
        else
            warn "lists/custom/$name.txt line $n: '$raw' is not a domain"; bad=1
        fi
    done < "$f"
    { echo "! pihole-guard custom list '$name', generated from lists/custom/$name.txt. Do not edit here."
      sort -u "$tmp"; } > "$PG_ETC/custom-$name.txt"
    rm -f "$tmp"
    printf '   %-12s %s domains\n' "$name" "$(grep -c '^||' "$PG_ETC/custom-$name.txt")"
done
(( bad )) && die "Fix the entries above, then re-run configure.sh"
# Remove generated files whose source is gone (and pre-custom/ leftovers).
for g in "$PG_ETC"/*.txt; do
    [[ -e $g ]] || continue
    base=$(basename "$g" .txt)
    [[ $base == custom-* && -f "$PG_ROOT/lists/custom/${base#custom-}.txt" ]] || rm -f "$g"
done
chmod 0644 "$PG_ETC"/*.txt 2>/dev/null || true
chown -R pihole:pihole "$PG_ETC" 2>/dev/null || true

# ---------------------------------------------------------------- build SQL
# Everything managed here carries a "pihole-guard:" comment, so lists, allowed
# domains and clients you add yourself in the web UI are never touched.
SQLF=$(mktemp)
trap 'rm -f "$SQLF"' EXIT

group_ids_sql() { # "a,b" -> SELECT id FROM "group" WHERE name IN ('a','b')
    local spec=$1 g out=()
    [[ $spec == all ]] && spec=$(IFS=,; echo "${GROUPS_ALL[*]}")
    IFS=, read -ra gs <<< "$spec"
    for g in "${gs[@]}"; do
        g=$(echo "$g" | xargs)
        [[ " ${GROUPS_ALL[*]} " == *" $g "* ]] || die "Unknown group '$g' in adlists.conf"
        out+=("'$(sqlq "$g")'")
    done
    printf 'SELECT id FROM "group" WHERE name IN (%s)' "$(IFS=,; echo "${out[*]}")"
}

{
    echo "PRAGMA foreign_keys=ON;"
    echo "BEGIN;"
    echo "INSERT OR IGNORE INTO \"group\"(name,description) VALUES"
    echo "  ('ai-allowed','$TAG: everything blocked except AI services'),"
    echo "  ('strict','$TAG: Default plus strict AI tier');"
    echo "CREATE TEMP TABLE want_adlist(address TEXT PRIMARY KEY);"
    echo "CREATE TEMP TABLE want_domain(domain TEXT PRIMARY KEY);"
    echo "CREATE TEMP TABLE want_client(ip TEXT PRIMARY KEY);"
} > "$SQLF"

# Blocklists
if [[ $REORDER == yes ]]; then
    cat >> "$SQLF" <<EOF
DELETE FROM gravity WHERE adlist_id IN (SELECT id FROM adlist WHERE comment LIKE '$TAG:%');
DELETE FROM antigravity WHERE adlist_id IN (SELECT id FROM adlist WHERE comment LIKE '$TAG:%');
DELETE FROM adlist WHERE comment LIKE '$TAG:%';
EOF
fi
n_lists=0
while IFS= read -r line; do
    IFS='|' read -r cat grp url <<< "$line"
    cat=$(echo "$cat" | xargs); grp=$(echo "$grp" | xargs); url=$(echo "$url" | xargs)
    [[ -n $cat && -n $grp && -n $url ]] || die "Bad line in adlists.conf: $line"
    if [[ $url == custom:* ]]; then
        [[ -f "$PG_ROOT/lists/custom/${url#custom:}.txt" ]] \
            || die "adlists.conf refers to $url but lists/custom/${url#custom:}.txt doesn't exist"
        url="file://$PG_ETC/custom-${url#custom:}.txt"
    fi
    u=$(sqlq "$url"); c="$TAG:$(sqlq "$cat")"
    cat >> "$SQLF" <<EOF
INSERT INTO want_adlist VALUES('$u');
INSERT OR IGNORE INTO adlist(address,comment,type) VALUES('$u','$c',0);
UPDATE adlist SET comment='$c', enabled=1 WHERE address='$u' AND type=0;
DELETE FROM adlist_by_group WHERE adlist_id=(SELECT id FROM adlist WHERE address='$u' AND type=0);
INSERT INTO adlist_by_group(adlist_id,group_id)
  SELECT (SELECT id FROM adlist WHERE address='$u' AND type=0), id FROM ($(group_ids_sql "$grp"));
EOF
    n_lists=$((n_lists + 1))
done < <(read_list "$PG_ROOT/lists/adlists.conf")
# Lists removed from adlists.conf: drop their domains first (foreign keys), as Pi-hole's API does.
cat >> "$SQLF" <<EOF
CREATE TEMP TABLE drop_adlist AS
  SELECT id FROM adlist WHERE comment LIKE '$TAG:%' AND address NOT IN (SELECT address FROM want_adlist);
DELETE FROM gravity WHERE adlist_id IN (SELECT id FROM drop_adlist);
DELETE FROM antigravity WHERE adlist_id IN (SELECT id FROM drop_adlist);
DELETE FROM adlist WHERE id IN (SELECT id FROM drop_adlist);
EOF

# Allowed domains (exact allow = domainlist type 0), applied to every group
n_allow=0
while IFS= read -r raw; do
    d=$(normalize_domain "$raw") && [[ -n $d ]] || die "Invalid domain in allow.txt: $raw"
    d=$(sqlq "$d")
    cat >> "$SQLF" <<EOF
INSERT INTO want_domain VALUES('$d');
INSERT OR IGNORE INTO domainlist(type,domain,comment) VALUES(0,'$d','$TAG:allow');
DELETE FROM domainlist_by_group WHERE domainlist_id=(SELECT id FROM domainlist WHERE domain='$d' AND type=0);
INSERT INTO domainlist_by_group(domainlist_id,group_id)
  SELECT (SELECT id FROM domainlist WHERE domain='$d' AND type=0), id FROM ($(group_ids_sql all));
EOF
    n_allow=$((n_allow + 1))
done < <(read_list "$PG_ROOT/lists/allow.txt")
echo "DELETE FROM domainlist WHERE comment='$TAG:allow' AND domain NOT IN (SELECT domain FROM want_domain);" >> "$SQLF"

# Clients: a device is in exactly one of our groups, so it gets only that policy.
add_clients() {
    local group=$1; shift
    local id
    for id in "$@"; do
        [[ $id =~ ^[0-9A-Fa-f:./]+$ ]] || die "Invalid client '$id' (use an IP or MAC address)"
        id=$(sqlq "${id,,}")
        cat >> "$SQLF" <<EOF
INSERT INTO want_client VALUES('$id');
INSERT OR IGNORE INTO client(ip,comment) VALUES('$id','$TAG:$group');
UPDATE client SET comment='$TAG:$group' WHERE ip='$id';
DELETE FROM client_by_group WHERE client_id=(SELECT id FROM client WHERE ip='$id');
INSERT INTO client_by_group(client_id,group_id)
  SELECT (SELECT id FROM client WHERE ip='$id'), id FROM "group" WHERE name='$group';
EOF
    done
}
read -ra ai_allowed <<< "${CLIENTS_AI_ALLOWED:-}"
read -ra strict <<< "${CLIENTS_STRICT:-}"
for id in "${ai_allowed[@]}"; do
    [[ " ${strict[*]} " == *" $id "* ]] && die "$id is in both CLIENTS_AI_ALLOWED and CLIENTS_STRICT"
done
add_clients ai-allowed "${ai_allowed[@]}"
add_clients strict "${strict[@]}"
echo "DELETE FROM client WHERE comment LIKE '$TAG:%' AND ip NOT IN (SELECT ip FROM want_client);" >> "$SQLF"
echo "COMMIT;" >> "$SQLF"

info "Updating groups, blocklists, allowlist and devices"
sql "$GRAVITY_DB" < "$SQLF" || die "Database update failed"
ok "$n_lists blocklists, $n_allow allowed domains, $(( ${#ai_allowed[@]} + ${#strict[@]} )) assigned devices"

# ---------------------------------------------------------------- schedules
info "Installing schedules (/etc/cron.d/pihole-guard)"
{
    echo "# Managed by pihole-guard. Regenerated by configure.sh."
    echo "SHELL=/bin/bash"
    echo "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    echo "# Refresh blocklists daily (Pi-hole's own cron also does this weekly)."
    echo "23 $GRAVITY_HOUR * * * root pihole -g >/var/log/pihole/pihole-guard-gravity.log 2>&1"
    if [[ -n ${CSV_EXPORT_DIR:-} ]]; then
        echo "# Export yesterday's queries to CSV, prune exports older than $CSV_EXPORT_KEEP_DAYS days."
        echo "15 0 * * * root $PG_ROOT/scripts/report.sh export \"\$(date -d yesterday +\\%F)\" >/dev/null 2>&1"
        echo "30 0 * * * root find '$CSV_EXPORT_DIR' -name 'queries-*.csv.gz' -mtime +$CSV_EXPORT_KEEP_DAYS -delete"
    fi
    if [[ $DASHBOARD == yes ]]; then
        echo "# Rebuild the dashboard data every 5 minutes (also restores the page after Pi-hole updates)."
        echo "*/5 * * * * root $PG_ROOT/scripts/dashboard.py >/dev/null 2>>/var/log/pihole/pihole-guard-dashboard.log"
    fi
} > /etc/cron.d/pihole-guard
chmod 0644 /etc/cron.d/pihole-guard
[[ -n ${CSV_EXPORT_DIR:-} ]] && install -d -m 0750 "$CSV_EXPORT_DIR"
ok "Daily list refresh at $(printf '%02d' "$GRAVITY_HOUR"):23${CSV_EXPORT_DIR:+, daily CSV export to $CSV_EXPORT_DIR}"

# ---------------------------------------------------------------- gravity
if [[ $RUN_GRAVITY == yes ]]; then
    info "Downloading blocklists and rebuilding gravity (takes a minute)"
    pihole -g
else
    pihole reloadlists >/dev/null 2>&1 || true
fi

# ---------------------------------------------------------------- dashboard
if [[ $DASHBOARD == yes ]]; then
    info "Building the dashboard (https://<this-machine>/admin/guard)"
    install -d -m 0750 -o root -g pihole /var/lib/pihole-guard
    if "$PG_ROOT/scripts/dashboard.py" -v; then
        ok "Dashboard ready; data refreshes every 5 minutes"
    else
        warn "Dashboard build failed; see the message above"
    fi
else
    rm -f /var/www/html/admin/guard.lp /var/www/html/admin/scripts/js/pihole-guard.js
fi

info "Blocklist status"
sql "$GRAVITY_DB" -column -header "
SELECT replace(comment,'$TAG:','') AS category,
       printf('%,d', number) AS domains,
       CASE status WHEN 1 THEN 'updated' WHEN 2 THEN 'unchanged' WHEN 3 THEN 'CACHED (download failed)'
                   WHEN 4 THEN 'FAILED' ELSE 'pending' END AS status,
       (SELECT group_concat(g.name, ',') FROM adlist_by_group ag JOIN \"group\" g ON g.id = ag.group_id
         WHERE ag.adlist_id = adlist.id) AS groups,
       substr(address, 1, 70) AS source
FROM adlist WHERE comment LIKE '$TAG:%' ORDER BY id;"
