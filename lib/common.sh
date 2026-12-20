# shellcheck shell=bash
# shellcheck disable=SC2034  # variables are used by the scripts that source this file
# Shared helpers for pihole-guard scripts. Sourced, not executed.

PG_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PG_ETC="/etc/pihole/pihole-guard"
GRAVITY_DB="/etc/pihole/gravity.db"
FTL_DB="/etc/pihole/pihole-FTL.db"
TAG="pihole-guard"

if [[ -t 1 ]]; then
    C_OK=$'\e[32m'; C_WARN=$'\e[33m'; C_ERR=$'\e[31m'; C_DIM=$'\e[2m'; C_OFF=$'\e[0m'
else
    C_OK=""; C_WARN=""; C_ERR=""; C_DIM=""; C_OFF=""
fi

info() { printf '%s==>%s %s\n' "$C_DIM" "$C_OFF" "$*"; }
ok()   { printf '%s ok%s  %s\n' "$C_OK" "$C_OFF" "$*"; }
warn() { printf '%swarn%s %s\n' "$C_WARN" "$C_OFF" "$*" >&2; }
die()  { printf '%sfail%s %s\n' "$C_ERR" "$C_OFF" "$*" >&2; exit 1; }

require_root() {
    [[ $EUID -eq 0 ]] || die "Run as root: sudo $0 $*"
}

valid_ipv4() {
    local ip=$1 IFS=. o
    [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    for o in $ip; do (( o <= 255 )) || return 1; done
}

valid_cidr() {
    [[ $1 == */* ]] || return 1
    valid_ipv4 "${1%/*}" || return 1
    [[ ${1#*/} =~ ^[0-9]{1,2}$ ]] && (( ${1#*/} <= 32 ))
}

load_config() {
    local cfg="${PG_CONFIG:-$PG_ROOT/config.env}"
    [[ -f $cfg ]] || die "Missing $cfg"
    # shellcheck source=../config.env
    source "$cfg"
    : "${LAN_CIDR:?LAN_CIDR must be set in config.env}"
    valid_cidr "$LAN_CIDR" || die "LAN_CIDR '$LAN_CIDR' is not valid CIDR (e.g. 192.168.1.0/24)"
    if [[ -n ${ROUTER_IP:-} ]] && ! valid_ipv4 "$ROUTER_IP"; then
        die "ROUTER_IP '$ROUTER_IP' is not a valid IPv4 address"
    fi
    [[ ${RETENTION_DAYS:-90} =~ ^[0-9]+$ ]] || die "RETENTION_DAYS must be a number"
    [[ ${GRAVITY_HOUR:-4} =~ ^[0-9]+$ ]] && (( ${GRAVITY_HOUR:-4} <= 23 )) \
        || die "GRAVITY_HOUR must be 0-23"
    RETENTION_DAYS=${RETENTION_DAYS:-90}
    GRAVITY_HOUR=${GRAVITY_HOUR:-4}
    LOCAL_DOMAIN=${LOCAL_DOMAIN:-lan}
    WEB_PORTS=${WEB_PORTS:-80or,443os,[::]:80or,[::]:443os}
    CSV_EXPORT_KEEP_DAYS=${CSV_EXPORT_KEEP_DAYS:-365}
}

# Interface carrying the default route, e.g. eth0 / enp1s0 / wlan0.
default_interface() {
    ip -o route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

# Primary IPv4 of an interface, without prefix.
interface_ipv4() {
    ip -o -4 addr show dev "$1" scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]; exit}'
}

# Run SQL against a Pi-hole database using FTL's bundled sqlite3.
sql() {
    local db=$1; shift
    pihole-FTL sqlite3 -ni "$db" "$@"
}

# Escape a string for use inside single-quoted SQL literals.
sqlq() { printf '%s' "${1//\'/\'\'}"; }

# Set a Pi-hole config key only when it differs, so FTL isn't restarted needlessly.
# Arrays are compared with quotes and spaces removed.
ftl_set() {
    local key=$1 want=$2 cur norm_cur norm_want
    cur=$(pihole-FTL --config "$key" 2>/dev/null) || cur=""
    norm_cur=${cur//[\" ]/}
    norm_want=${want//[\" ]/}
    if [[ $norm_cur == "$norm_want" ]]; then
        printf '   %s%-40s unchanged%s\n' "$C_DIM" "$key" "$C_OFF"
        return 0
    fi
    pihole-FTL --config -t "$key" "$want" >/dev/null 2>&1 \
        || die "Pi-hole rejected $key = $want"
    pihole-FTL --config "$key" "$want" >/dev/null 2>&1 \
        || die "Could not set $key"
    printf '   %-40s %s\n' "$key" "$want"
}

# Turn one list entry into a bare lowercase domain, accepting the formats people
# paste: "example.com", "||example.com^", "0.0.0.0 example.com", "*.example.com",
# "https://example.com/page". Prints nothing for blank/comment lines.
# Returns 1 if the entry isn't a valid domain.
normalize_domain() {
    local s=$1
    s=${s%%#*}; s=${s%%!*}
    s=$(printf '%s' "$s" | tr -d '\r' | xargs 2>/dev/null) || return 1
    [[ -z $s ]] && return 0
    [[ $s =~ ^(0\.0\.0\.0|127\.0\.0\.1|::1?)[[:space:]]+(.+)$ ]] && s=${BASH_REMATCH[2]}
    s=${s#||}; s=${s%^}; s=${s#\*.}
    s=${s#*://}; s=${s%%/*}; s=${s%%:*}; s=${s%.}
    s=${s,,}
    [[ ${#s} -le 253 && $s =~ ^([a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])$ ]] || return 1
    printf '%s\n' "$s"
}

# Strip comments and blank lines from a list file.
read_list() {
    sed -e 's/#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$1" | grep -v '^$' || true
}
