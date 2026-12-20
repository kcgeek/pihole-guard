#!/usr/bin/env bash
# Add or remove your own domains in any category, then apply.
#
#   sudo ./scripts/blocklist.sh add tv tracking.example.com another.example
#   sudo ./scripts/blocklist.sh remove ads example.com
#   sudo ./scripts/blocklist.sh list [category]
#   sudo ./scripts/blocklist.sh check example.com     which lists block it?
#
# Categories: ads tv threats bypass ai ai-strict (one per file in lists/custom/),
# plus "allow" for domains that must never be blocked (lists/allow.txt).
# Blocking an entry also blocks its subdomains. Add --no-apply to edit files
# without rebuilding (then run sudo ./configure.sh yourself).
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "$0")/../lib/common.sh"

usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

apply=yes
args=()
for a in "$@"; do [[ $a == --no-apply ]] && apply=no || args+=("$a"); done
set -- "${args[@]+"${args[@]}"}"

cmd=${1:-}; [[ -n $cmd ]] || usage 1; shift

categories() {
    local f
    for f in "$PG_ROOT"/lists/custom/*.txt; do basename "$f" .txt; done
    echo allow
}

list_file() {
    local c=$1
    [[ $c == allow ]] && { echo "$PG_ROOT/lists/allow.txt"; return; }
    [[ $c =~ ^[a-z0-9-]+$ && -f "$PG_ROOT/lists/custom/$c.txt" ]] \
        || die "Unknown category '$c'. Choose one of: $(categories | xargs)"
    echo "$PG_ROOT/lists/custom/$c.txt"
}

# Normalised domains currently in a file.
domains_in() {
    local raw d
    while IFS= read -r raw || [[ -n $raw ]]; do
        d=$(normalize_domain "$raw" 2>/dev/null) && [[ -n $d ]] && echo "$d"
    done < "$1"
    return 0
}

apply_changes() {
    [[ $apply == yes ]] || { info "Files updated. Run: sudo $PG_ROOT/configure.sh"; return; }
    if [[ $1 == allow ]]; then
        "$PG_ROOT/configure.sh" --no-gravity >/dev/null
    else
        info "Rebuilding blocklists (about a minute)"
        "$PG_ROOT/configure.sh" >/dev/null
    fi
    ok "Applied (takes effect within a few seconds)"
}

case $cmd in
add|remove)
    require_root "$cmd" "$@"
    cat=${1:-}; [[ -n $cat ]] || usage 1; shift
    (( $# > 0 )) || die "Give at least one domain"
    file=$(list_file "$cat")
    mapfile -t existing < <(domains_in "$file")
    changed=0
    for raw in "$@"; do
        d=$(normalize_domain "$raw") && [[ -n $d ]] || die "'$raw' is not a domain"
        if [[ $cmd == add ]]; then
            if printf '%s\n' "${existing[@]+"${existing[@]}"}" | grep -qxF "$d"; then
                info "$d is already in $cat"
            else
                printf '%s  # added %s\n' "$d" "$(date +%F)" >> "$file"
                existing+=("$d"); changed=1; ok "added $d to $cat"
            fi
        else
            tmp=$(mktemp)
            removed=0
            while IFS= read -r line || [[ -n $line ]]; do
                if n=$(normalize_domain "$line" 2>/dev/null) && [[ $n == "$d" ]]; then
                    removed=1
                else
                    printf '%s\n' "$line" >> "$tmp"
                fi
            done < "$file"
            if (( removed )); then
                cat "$tmp" > "$file"; changed=1; ok "removed $d from $cat"
            else
                warn "$d is not in $cat (it may come from a downloaded list; use: blocklist.sh add allow $d)"
            fi
            rm -f "$tmp"
        fi
    done
    (( changed )) && apply_changes "$cat"
    ;;
list)
    if [[ -n ${1:-} ]]; then
        domains_in "$(list_file "$1")"
    else
        for c in $(categories); do
            printf '%-10s %s domains\n' "$c" "$(domains_in "$(list_file "$c")" | wc -l)"
        done
    fi
    ;;
check)
    require_root "$cmd" "$@"
    d=$(normalize_domain "${1:-}") && [[ -n $d ]] || die "Usage: blocklist.sh check <domain>"
    # Your own files first, then every list Pi-hole has loaded.
    found=0
    for c in $(categories); do
        while read -r e; do
            if [[ $d == "$e" || $d == *".$e" ]]; then
                if [[ $c == allow ]]; then echo "ALLOWED by your allow list: $e"
                else echo "blocked by your $c list: $e"; fi
                found=1
            fi
        done < <(domains_in "$(list_file "$c")")
    done
    (( found )) || echo "Not in any of your own lists."
    echo
    echo "Pi-hole's view (all loaded lists):"
    pihole query "$d" 2>&1 | sed 's/^/  /' || true
    ;;
-h|--help|help) usage 0 ;;
*) die "Unknown command '$cmd'. Try: blocklist.sh help" ;;
esac
