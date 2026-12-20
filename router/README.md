# Forcing every device through Pi-hole

Pointing your router's DHCP at Pi-hole covers well-behaved devices. Many
don't behave: Google/Android TV, Chromecast, Roku, some Samsung and LG apps and
smart speakers send DNS straight to 8.8.8.8 or another fixed server, and
browsers can switch to encrypted DNS. These router rules close those gaps.

| Bypass | Fix | Where |
|---|---|---|
| Hard-coded DNS (port 53 to 8.8.8.8 etc.) | Redirect all port-53 traffic to Pi-hole | Router (below) |
| DNS over TLS (port 853) | Reject port 853 to the internet | Router (below) |
| DNS over HTTPS (port 443) | Block DoH servers' names | Pi-hole `bypass` list (already on) |
| Firefox / iCloud Private Relay auto-switch | Canary domains answered by Pi-hole | Pi-hole (already on) |
| IPv6 DNS handed out by the router | Advertise Pi-hole, or turn off the router's IPv6 DNS | Router (see IPv6) |

Replace `192.168.1.2` with your Pi-hole's address and `192.168.1.0/24` with
your LAN.

Rules every setup needs:

1. **Exclude Pi-hole itself from the redirect.** Unbound on the Pi-hole talks
   to the internet's root servers on port 53. Redirecting that traffic back to
   Pi-hole would create a loop and break all DNS.
2. **Masquerade the redirected traffic.** Pi-hole sits on the same LAN as the
   devices, so without this its replies go straight back to the device. The
   device then sees an answer from an unexpected address and drops it.

Side effect: redirected queries show up in Pi-hole's logs as coming **from the
router's IP**, not the device. That's useful: anything logged from the router
is a device that tried to bypass your DNS. See `sudo ./scripts/report.sh bypass`.
To find which device, temporarily drop the masquerade rule and watch
`pihole tail`, or check the router's connection table.

---

## OpenWrt (22.03 or newer, firewall4)

SSH to the router and run (edit the two addresses first):

```sh
PIHOLE=192.168.1.2

# 1. Redirect port 53 from every LAN device except Pi-hole to Pi-hole
uci -q delete firewall.pihole_dns
uci set firewall.pihole_dns=redirect
uci set firewall.pihole_dns.name='Force-DNS-to-Pi-hole'
uci set firewall.pihole_dns.family='ipv4'
uci set firewall.pihole_dns.proto='tcp udp'
uci set firewall.pihole_dns.src='lan'
uci set firewall.pihole_dns.src_ip="!$PIHOLE"
uci set firewall.pihole_dns.src_dport='53'
uci set firewall.pihole_dns.dest='lan'
uci set firewall.pihole_dns.dest_ip="$PIHOLE"
uci set firewall.pihole_dns.dest_port='53'
uci set firewall.pihole_dns.target='DNAT'

# 2. Masquerade redirected queries so replies come back via the router
uci -q delete firewall.pihole_dns_masq
uci set firewall.pihole_dns_masq=nat
uci set firewall.pihole_dns_masq.name='Pi-hole-redirect-masquerade'
uci set firewall.pihole_dns_masq.family='ipv4'
uci set firewall.pihole_dns_masq.proto='tcp udp'
uci set firewall.pihole_dns_masq.src='lan'
uci set firewall.pihole_dns_masq.dest_ip="$PIHOLE"
uci set firewall.pihole_dns_masq.dest_port='53'
uci set firewall.pihole_dns_masq.target='MASQUERADE'

# 3. Reject DNS-over-TLS to the internet
uci -q delete firewall.deny_dot
uci set firewall.deny_dot=rule
uci set firewall.deny_dot.name='Deny-DoT'
uci set firewall.deny_dot.proto='tcp udp'
uci set firewall.deny_dot.src='lan'
uci set firewall.deny_dot.dest='wan'
uci set firewall.deny_dot.dest_port='853'
uci set firewall.deny_dot.target='REJECT'

uci commit firewall
service firewall restart
```

Also set Pi-hole as the only DNS server handed out by DHCP:

```sh
uci -q delete dhcp.lan.dhcp_option
uci add_list dhcp.lan.dhcp_option="6,$PIHOLE"
uci commit dhcp
service dnsmasq restart
```

---

## Linux router (nftables)

If your router is itself a Linux box, load `nftables-router.nft` from this
folder. Edit the variables at the top, then:

```sh
sudo nft -c -f nftables-router.nft    # syntax check
sudo nft -f nftables-router.nft
```

It creates its own `pihole_guard` table and doesn't touch your other rules.
To load it at boot, add `include "/etc/nftables.d/pihole-guard.nft"` to
`/etc/nftables.conf` and copy the file there.

---

## OPNsense / pfSense

1. **Firewall > NAT > Port Forward > Add**
   - Interface: LAN · Protocol: TCP/UDP
   - Source: *Invert* checked, address = Pi-hole's IP (single host)
   - Destination: *Invert* checked, address = Pi-hole's IP · Destination port: DNS (53)
   - Redirect target IP: Pi-hole's IP · Redirect target port: DNS (53)
   - Description: Force DNS to Pi-hole · Filter rule association: Add associated filter rule
2. **Firewall > NAT > Outbound**: switch to *Hybrid* mode and add a rule:
   - Interface: LAN · Protocol: TCP/UDP · Source: LAN net
   - Destination: Pi-hole's IP, port 53 · Translation: Interface address
3. **Firewall > Rules > LAN**: add a *Reject* rule, protocol TCP/UDP,
   source LAN net, destination any, port 853. Put it above the default allow rule.
4. **Services > DHCPv4 > LAN**: DNS servers = Pi-hole's IP only.

---

## Consumer and ISP routers

Most can't redirect traffic. You can still:

- Set DHCP DNS to Pi-hole only, with **no secondary DNS** (a public
  secondary is a free bypass).
- If the router has outbound blocking ("firewall rules", "service blocking"),
  block TCP/UDP 53 and 853 to the internet for every device except Pi-hole.
  Devices with hard-coded DNS then fail over to the DHCP-provided Pi-hole.
- If neither is possible, the best fix is a router that supports this
  (anything running OpenWrt, OPNsense or a Linux box).

---

## IPv6

If your network has IPv6, the router may announce its own IPv6 DNS server
in router advertisements (RDNSS), and devices will prefer it. Either:

- turn off the router's IPv6 DNS announcements (on OpenWrt this is an odhcpd
  setting under Network > Interfaces > LAN > DHCP Server > IPv6 Settings;
  the option name varies by release), or
- give Pi-hole a fixed IPv6 address (a ULA such as `fd00::2`) and announce that instead,
  and add the same redirect for IPv6 (`family='ipv6'`, `dest_ip` = Pi-hole's IPv6).

Then run `./scripts/test.sh <pihole-ip>` from a laptop to confirm everything passes.
