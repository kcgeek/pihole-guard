#!/usr/bin/env bash
# pihole-guard installer: Unbound + Pi-hole v6 + blocklists + logging on Ubuntu.
# Usage: sudo ./install.sh            (edit config.env first)
set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"

require_root "$@"
load_config

# ---------------------------------------------------------------- preflight
info "Checking system"
# shellcheck disable=SC1091
. /etc/os-release
if [[ ${ID:-} != ubuntu ]]; then
    warn "This was written for Ubuntu; detected '${PRETTY_NAME:-unknown}'. Continuing anyway."
elif dpkg --compare-versions "${VERSION_ID:-0}" lt 24.04; then
    die "Ubuntu ${VERSION_ID} is too old. Use 24.04 LTS or newer."
fi
ok "${PRETTY_NAME:-Linux}"

command -v ip >/dev/null 2>&1 || { apt-get update -q && apt-get install -y -q iproute2; }
IFACE=${INTERFACE:-$(default_interface)}
[[ -n $IFACE ]] || die "Could not detect the network interface. Set INTERFACE in config.env."
HOST_IP=$(interface_ipv4 "$IFACE")
[[ -n $HOST_IP ]] || die "Interface $IFACE has no IPv4 address."
ok "Interface $IFACE, address $HOST_IP"

# A DNS server needs a fixed address. Warn if netplan uses DHCP on this interface.
if grep -rqsE "dhcp4:[[:space:]]*(true|yes)" /etc/netplan/ 2>/dev/null; then
    warn "This machine gets its address by DHCP. Either add a DHCP reservation for"
    warn "$HOST_IP on your router (simplest), or set a static address in netplan."
    warn "If the address ever changes, every device on your network loses DNS."
fi

# ---------------------------------------------------------------- packages
info "Installing packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
pkgs=(unbound dns-root-data dnsutils sqlite3 curl ca-certificates cron gzip python3)
[[ ${CONFIGURE_UFW:-no} == yes ]] && pkgs+=(ufw)
apt-get install -y -q "${pkgs[@]}"

# ---------------------------------------------------------------- Unbound
info "Configuring Unbound (recursive resolver on 127.0.0.1:5335)"
install -m 0644 "$PG_ROOT/unbound/pi-hole.conf" /etc/unbound/unbound.conf.d/pi-hole.conf

# Debian/Ubuntu's unbound-resolvconf would point the host at 127.0.0.1 without
# the port, confusing local lookups. Pi-hole's guide disables it.
if systemctl list-unit-files unbound-resolvconf.service >/dev/null 2>&1; then
    systemctl disable --now unbound-resolvconf.service >/dev/null 2>&1 || true
fi
[[ -f /etc/resolvconf.conf ]] && sed -i 's/^unbound_conf=/#unbound_conf=/' /etc/resolvconf.conf
rm -f /etc/unbound/unbound.conf.d/resolvconf_resolvers.conf

# Let Unbound use the 1 MB receive buffer it asks for.
echo "net.core.rmem_max=1048576" > /etc/sysctl.d/99-unbound.conf
sysctl -q -p /etc/sysctl.d/99-unbound.conf || true

# The DNSSEC trust anchor is normally created on Unbound's first start; make sure
# it exists before the config check (copied from the dns-root-data package).
if [[ ! -e /var/lib/unbound/root.key && -x /usr/libexec/unbound-helper ]]; then
    /usr/libexec/unbound-helper root_trust_anchor_update || true
fi
unbound-checkconf >/dev/null || die "Unbound config check failed (run unbound-checkconf)"
systemctl enable unbound >/dev/null 2>&1 || true
systemctl restart unbound

for _ in {1..10}; do
    dig +short +time=2 +tries=1 @127.0.0.1 -p 5335 pi-hole.net >/dev/null 2>&1 && break
    sleep 1
done
dig +short +time=5 @127.0.0.1 -p 5335 pi-hole.net | grep -q . \
    || die "Unbound is not answering on 127.0.0.1:5335 (check: journalctl -u unbound)"
ok "Unbound resolves names"

if dig +time=5 @127.0.0.1 -p 5335 fail01.dnssec.works | grep -q "status: SERVFAIL"; then
    ok "DNSSEC validation works (bad signatures are rejected)"
else
    warn "DNSSEC test inconclusive: fail01.dnssec.works did not return SERVFAIL"
fi

# ---------------------------------------------------------------- Pi-hole
if command -v pihole >/dev/null 2>&1; then
    info "Pi-hole already installed: $(pihole version 2>/dev/null | head -1 || echo unknown)"
else
    info "Installing Pi-hole (official installer, unattended)"
    # Pre-seeding pihole.toml makes the official installer run without dialogs.
    install -d -m 0755 /etc/pihole
    if [[ ! -f /etc/pihole/pihole.toml ]]; then
        cat > /etc/pihole/pihole.toml <<EOF
# Seeded by pihole-guard; Pi-hole fills in every other setting on first start.
[dns]
  upstreams = ["127.0.0.1#5335"]
  interface = "$IFACE"
  listeningMode = "LOCAL"
  queryLogging = true

[database]
  maxDBdays = $RETENTION_DAYS

[webserver]
  port = "$WEB_PORTS"

[misc]
  privacylevel = 0
EOF
    fi
    installer=$(mktemp /tmp/pihole-install.XXXXXX.sh)
    trap 'rm -f "$installer"' EXIT
    # install.pi-hole.net serves this same file from Pi-hole's GitHub repo.
    curl -fsSL https://install.pi-hole.net -o "$installer" 2>/dev/null \
        || curl -fsSL "https://raw.githubusercontent.com/pi-hole/pi-hole/master/automated%20install/basic-install.sh" -o "$installer" \
        || die "Could not download the Pi-hole installer"
    bash "$installer" --unattended
    command -v pihole >/dev/null 2>&1 || die "Pi-hole installer did not finish; see /etc/pihole/install.log"
    ok "Pi-hole installed"
fi

# ---------------------------------------------------------------- policy
"$PG_ROOT/configure.sh"

# ---------------------------------------------------------------- password
if [[ -z $(pihole-FTL --config webserver.api.pwhash 2>/dev/null) ]]; then
    info "Setting the web admin password"
    if [[ -t 0 ]]; then
        pihole setpassword
    else
        pw=$(head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 16)
        pihole setpassword "$pw" >/dev/null
        printf '\n   Web admin password: %s\n   Change it any time with: sudo pihole setpassword\n\n' "$pw"
    fi
fi

# ---------------------------------------------------------------- firewall
if [[ ${CONFIGURE_UFW:-no} == yes ]]; then
    info "Configuring ufw (LAN $LAN_CIDR only)"
    ufw allow from "$LAN_CIDR" to any port 22 proto tcp comment "SSH" >/dev/null
    ufw allow from "$LAN_CIDR" to any port 53 comment "DNS" >/dev/null
    ufw allow from "$LAN_CIDR" to any port 80 proto tcp comment "Pi-hole web" >/dev/null
    ufw allow from "$LAN_CIDR" to any port 443 proto tcp comment "Pi-hole web" >/dev/null
    ufw default deny incoming >/dev/null
    ufw default allow outgoing >/dev/null
    ufw --force enable >/dev/null
    ok "ufw enabled: SSH, DNS and web allowed from $LAN_CIDR"
fi

# ---------------------------------------------------------------- done
cat <<EOF

${C_OK}pihole-guard is running.${C_OFF}

  Web admin:   https://$HOST_IP/admin   (self-signed certificate; accept the warning)
  Dashboard:   https://$HOST_IP/admin/guard   (same login)
  Query log:   web admin > Query Log, or  sudo $PG_ROOT/scripts/report.sh

Next steps:
  1. In your router's DHCP settings, set the DNS server to $HOST_IP
     (and remove any second DNS server, or devices will use it to bypass filtering).
  2. Add the router rules in router/README.md so devices with hard-coded DNS
     (most smart TVs) are forced through Pi-hole.
  3. From a laptop on the LAN, run:  ./scripts/test.sh $HOST_IP
EOF
