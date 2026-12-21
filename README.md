# pihole-guard

A network-wide DNS filter for your home network, built on tools that already
exist: **Pi-hole** for filtering, the web admin page and the query log, and
**Unbound** as a private recursive resolver. It runs on Ubuntu and blocks ads,
smart-TV telemetry, malicious domains, DNS-bypass tricks and AI services. Every
query is logged, per device and per category.

pihole-guard is a set of scripts and lists around the official Pi-hole
installer. It doesn't fork or replace Pi-hole.

```mermaid
flowchart TD
    A[Devices: TVs, phones, PCs] -->|DNS| R[Router: forces port 53 to Pi-hole, blocks DoT]
    R --> P[Pi-hole: blocklists, device groups, query log, web admin]
    P -->|allowed queries| U[Unbound on 127.0.0.1:5335: recursive, DNSSEC]
    U --> I[Root and authoritative DNS servers]
    P --> L[(90-day query database + daily CSV exports)]
```

## What gets blocked

| Category | Sources | Applies to |
|---|---|---|
| **Ads and trackers** | [HaGeZi Pro](https://github.com/hagezi/dns-blocklists) + your `custom/ads.txt` | all devices |
| **Malicious**: malware, phishing, scams, C2 | HaGeZi Threat Intelligence Feeds, [URLhaus](https://urlhaus.abuse.ch/) + `custom/threats.txt` | all devices |
| **Smart TV telemetry**: LG, Samsung, Roku, Amazon, Sony, Vizio and more | HaGeZi native LG webOS / Samsung / Roku / Amazon lists, [Perflyst Smart TV](https://github.com/Perflyst/PiHoleBlocklist) + `custom/tv.txt` | all devices |
| **DNS bypass**: public DNS-over-HTTPS servers | HaGeZi DoH list + `custom/bypass.txt` | all devices |
| **AI services**: ChatGPT, Claude, Gemini, Copilot, Perplexity, Meta AI, Grok, DeepSeek, AI search, coding assistants, generative media | `custom/ai.txt` (maintained in this repo) | Default and strict groups |
| **Strict AI**: AI APIs used inside other apps, Microsoft 365 Copilot, Edge sidebar, Hugging Face, AI writing tools | `custom/ai-strict.txt` | strict group only |

Pi-hole also answers the canary domains that Firefox and iCloud Private Relay
check before switching to their own encrypted DNS, so those devices keep using
Pi-hole. Unbound validates DNSSEC and resolves names itself, so your lookups
don't go to Google, Cloudflare or your ISP.

### What DNS can't block

DNS filtering works on hostnames. AI features served from the same hostname as
something you want to keep can't be blocked by any DNS filter:

- **Google AI Overviews** come from `www.google.com`. Switch to Google's "Web"
  results by setting your browser's default search engine to
  `https://www.google.com/search?q=%s&udm=14`.
- **DuckDuckGo**: search from `noai.duckduckgo.com`, which turns off its AI
  features.
- **Bing's Copilot answers** (`www.bing.com`), **Grok inside x.com** and **Meta AI
  inside WhatsApp/Instagram** share those services' hostnames.

The AI lists block the standalone AI hosts (`gemini.google.com`,
`copilot.microsoft.com`, `chatgpt.com`, ...) without touching Google or Bing search.

## Requirements

- A machine running **Ubuntu 24.04 LTS or newer**: a Raspberry Pi 4/5, an old PC
  or a VM. 1 GB RAM is plenty.
- A **fixed IP address** for it: a DHCP reservation on your router is easiest.
- Access to your router's DHCP settings, and ideally its firewall (see [Router setup](#router-setup)).

## Install

```sh
sudo git clone https://github.com/kcgeek/pihole-guard.git /opt/pihole-guard
cd /opt/pihole-guard
sudo nano config.env        # set LAN_CIDR, ROUTER_IP; see comments in the file
sudo ./install.sh
```

Keep the folder where you cloned it: the daily jobs run scripts from it.

`install.sh`:

1. Installs Unbound with Pi-hole's recommended config and checks that it
   resolves names and rejects bad DNSSEC signatures.
2. Runs the **official Pi-hole installer** unattended. It pre-fills
   `pihole.toml`, so there are no dialogs.
3. Runs `configure.sh`, which applies settings, groups, blocklists and
   schedules, then downloads the lists.
4. Sets the web admin password. It prompts you if you're at a terminal;
   otherwise it generates one and prints it.
5. Turns on `ufw`, allowing DNS, web admin and SSH from your LAN only. Set
   `CONFIGURE_UFW="no"` to skip this.

Then:

1. **Point your router's DHCP DNS at the Pi-hole's IP**, and remove any
   secondary DNS server; a public secondary is a free bypass.
2. **Add the router rules** in [`router/README.md`](router/README.md) so devices
   with hard-coded DNS (most smart TVs) are forced through Pi-hole.
3. From a laptop on the LAN, run `./scripts/test.sh <pihole-ip>`.

## Web admin

`https://<pihole-ip>/admin`. The certificate is self-signed, so your browser
will warn once. Plain HTTP redirects to HTTPS. The page only accepts
connections from your LAN.

Use it for the live dashboard, the **Query Log** (filter by device, domain or
status), turning blocking off for a few minutes, and assigning devices to
groups. Change the password with `sudo pihole setpassword`.

## Device groups

Every device gets **Default** unless you assign it elsewhere.

| Group | Ads, threats, TV, bypass | AI services | Strict AI |
|---|---|---|---|
| `Default` | blocked | blocked | allowed |
| `ai-allowed` | blocked | allowed | allowed |
| `strict` | blocked | blocked | blocked |

Assign devices in `config.env` and run `sudo ./configure.sh`:

```sh
CLIENTS_AI_ALLOWED="192.168.1.20 aa:bb:cc:dd:ee:ff"   # e.g. work laptop
CLIENTS_STRICT="192.168.1.31 192.168.1.32"            # e.g. kids' tablets
```

Use IPs or MAC addresses; MACs only work for devices on the same network
segment as Pi-hole. You can also assign devices in the web admin under
**Group Management > Clients**. pihole-guard never changes entries you make
there.

## Adding your own domains

Every category has a file in `lists/custom/` for your own domains. Each entry
also blocks its subdomains.

```sh
sudo ./scripts/blocklist.sh add tv lgtvsdp.example.com tracking.example.net
sudo ./scripts/blocklist.sh add ai new-ai-chatbot.example
sudo ./scripts/blocklist.sh remove ads example.com
sudo ./scripts/blocklist.sh add allow api.example.com     # never block this
sudo ./scripts/blocklist.sh list                          # counts per category
sudo ./scripts/blocklist.sh list tv                       # your TV entries
sudo ./scripts/blocklist.sh check some.domain.com         # which list blocks it?
```

Categories: `ads`, `tv`, `threats`, `bypass`, `ai`, `ai-strict`, plus `allow`.
Pasted formats are accepted: `example.com`, `||example.com^`,
`0.0.0.0 example.com`, or a full URL. Invalid entries are rejected with the line
number.

You can also edit the files directly, then run `sudo ./configure.sh`.

### When something breaks

A TV app won't load or a site misbehaves:

1. Open the Query Log in the web admin, filter by that device's IP, and look
   for red (blocked) entries at the moment it failed. Or run
   `sudo ./scripts/report.sh device <ip>`.
2. Run `sudo ./scripts/blocklist.sh check <domain>` to see which list blocks it.
3. If it's in one of your files, `remove` it; if it comes from a downloaded list,
   `add allow` it.

## Managing blocklists

Downloaded lists live in [`lists/adlists.conf`](lists/adlists.conf), one per
line: `category | groups | source`. To add or drop one, edit the line, then:

```sh
sudo ./configure.sh             # apply and rebuild
sudo ./configure.sh --reorder   # also re-create lists in file order
```

When a domain is on several lists, Pi-hole credits the first one. The file
puts specific categories (threats, TV, bypass, AI) before the broad ad list, so
reports say "tv" rather than "ads". After adding new lists to an existing
install, run `--reorder` once to keep that order.

Commented-out extras are included: TikTok, Xiaomi, Apple and Windows native
trackers, and a stricter bypass list that also blocks VPN and proxy services.

Lists refresh daily at `GRAVITY_HOUR` (default 04:23).

## Logging and reports

| What | Where | Kept |
|---|---|---|
| Every query: time, device, domain, result, which list blocked it | `/etc/pihole/pihole-FTL.db`, shown in the web Query Log | `RETENTION_DAYS` (default 90) |
| One CSV file per day, gzipped | `CSV_EXPORT_DIR` (default `/var/log/pihole-guard/`) | `CSV_EXPORT_KEEP_DAYS` (default 365) |
| Live raw log | `/var/log/pihole/pihole.log` (`pihole tail` to follow) | rotated daily by Pi-hole |

Device names in logs come from your router (`ROUTER_IP`), via Pi-hole's reverse
lookups, or from Pi-hole's own DHCP if it hands out addresses. For charts and
a per-device view, see the [Dashboard](#dashboard).

```sh
sudo ./scripts/report.sh                  # last 24h: totals and blocks by category
sudo ./scripts/report.sh summary 7        # last 7 days
sudo ./scripts/report.sh devices          # per device: queries, % blocked, ads/tv/threats/ai/bypass
sudo ./scripts/report.sh device 192.168.1.57
sudo ./scripts/report.sh top 7 50         # 50 most-blocked domains this week
sudo ./scripts/report.sh tv               # which devices phone home, and where
sudo ./scripts/report.sh ai               # AI attempts by device
sudo ./scripts/report.sh threats
sudo ./scripts/report.sh bypass           # DoH lookups, and hard-coded DNS caught by the router
sudo ./scripts/report.sh export 2026-12-19
```

CSV columns: `time, client, device, domain, qtype, result, category, reply, reply_ms`.

Pi-hole writes queries to its database once a minute, so the newest minute may
not appear in reports yet; the web Query Log is live.

**Privacy:** this records every lookup from every device on your network. Let
the people in your home know.

## Dashboard

`https://<pihole-ip>/admin/guard`, behind Pi-hole's own admin login, inside
its usual layout. It's linked as **Guard Dashboard** in Pi-hole's left-hand
menu, under Query Log.

The menu link is an edit to one of Pi-hole's own files
(`/var/www/html/admin/scripts/lua/sidebar.lp`), marked with
`<!-- pihole-guard -->` comments. A Pi-hole update (`pihole -up`) resets that
file; the 5-minute job adds the link back. If a future Pi-hole version
changes its menu layout, the link is skipped (a warning goes to
`/var/log/pihole/pihole-guard-dashboard.log`) and the page still works at its
address. Because of this edit, `pihole -d` debug reports may list a local
change in the web interface.

- **Time ranges:** 24 hours, 7 days, 30 days and 1 year.
- **Summary:** queries, % blocked, devices, ads, TV telemetry, AI, threats
  and bypass attempts.
- **Chart:** blocked queries over time by category, optionally with
  allowed queries.
- **Needs attention (last 24 hours):** new devices, malicious-domain hits,
  bypass attempts, and TVs calling tracking domains they hadn't called
  in the previous week.
- **Devices:** a sortable table. Click a device for its top blocked and allowed
  domains and its activity by hour of day.
- **Top blocked domains:** filterable by category.
- **Search domains** (top of the page): type a domain or part of one, such as
  `samsung`, `lgtvsdp` or `*.amazon.com`. Tick "exact domain" for one domain
  only. The search runs live against Pi-hole's whole query history, or the
  last 24 hours, 7 days or 30 days, and shows two lists:
  - **Seen on your network:** each matching domain with hits, % blocked, the
    category that blocked it, which devices looked it up, and first and last
    seen. Click a domain for its devices and most recent queries, a link into
    Pi-hole's Query Log, and the command to allow or block it.
  - **On your blocklists:** every list entry that matches, with its category
    and source, even if no device has looked it up yet.

  Search uses Pi-hole's own API with your logged-in session; it only reads.
  For very broad searches (more than 5,000 matching queries), per-domain hits
  and first-seen dates cover the 5,000 most recent, and the page says so.

How it works:

- **Data:** every 5 minutes, `scripts/dashboard.py` reads Pi-hole's query
  database (read-only, without blocking DNS) and writes the page's data to
  `/var/lib/pihole-guard/`. That folder is outside the web folder, so the
  data can only be seen through the logged-in page.
- **Long-term history:** each completed day is added to a small history
  database of per-device, per-category totals, kept for `HISTORY_DAYS`
  (default 730). The 30-day and 1-year views come from it, so they outlast
  Pi-hole's `RETENTION_DAYS`. On first run it fills in every day Pi-hole
  still has.
- **After Pi-hole updates:** a Pi-hole update removes the page and the menu
  link; the same 5-minute job puts both back.

Set `DASHBOARD="no"` in `config.env` and run `sudo ./configure.sh` to remove
the page and its menu link, leaving Pi-hole's files as they were. To rebuild it right away: `sudo ./scripts/dashboard.py -v`.

## Seeing each device instead of the router (Netgear Orbi and similar)

If the Query Log or dashboard shows nearly every query coming from your
router, the router is handing itself out as the DNS server and relaying
every lookup to Pi-hole. Pi-hole then can't tell devices apart. Netgear Orbi
works this way and has no setting to change it. The dashboard shows a warning
when this happens.

The fix is to let Pi-hole hand out addresses (DHCP) instead of the router.
Pi-hole then gives devices its own address for DNS:

1. **Give the Pi-hole machine a fixed address on the machine itself**, so
   it doesn't depend on the router's DHCP. Example
   `/etc/netplan/99-pihole-static.yaml`, with your interface (`ip -br a`),
   address and gateway:

   ```yaml
   network:
     version: 2
     ethernets:
       eth0:
         dhcp4: false
         addresses: [192.168.0.206/24]
         routes:
           - to: default
             via: 192.168.0.1
         nameservers:
           addresses: [127.0.0.1]
   ```

   Then: `sudo chmod 600 /etc/netplan/99-pihole-static.yaml && sudo netplan try`.
   It rolls back by itself unless you confirm.
2. **Turn on Pi-hole's DHCP** (or use the web admin, Settings > DHCP):

   ```sh
   sudo pihole-FTL --config dhcp.start 192.168.0.100
   sudo pihole-FTL --config dhcp.end 192.168.0.250
   sudo pihole-FTL --config dhcp.router 192.168.0.1
   sudo pihole-FTL --config dhcp.leaseTime 24h
   sudo pihole-FTL --config dhcp.active true
   ```
3. **Straight away, turn off the router's DHCP.** On an Orbi: Advanced >
   Setup > LAN Setup, untick "Use Router as DHCP Server". Re-create any
   address reservations in Pi-hole's DHCP settings.
4. **Reconnect devices.** Reboot them or toggle Wi-Fi so they pick up new
   leases. TVs often need a power cycle.
5. **Set `ROUTER_IP=""` in `config.env`** and run `sudo ./configure.sh`.
   Pi-hole now learns device names from its own DHCP, and asking the router
   for names would loop back to Pi-hole.

If the Pi-hole machine is down, devices can't get addresses or DNS. To recover,
turn the router's DHCP back on.

## Router setup

See [`router/README.md`](router/README.md) for:

- OpenWrt `uci` commands
- an nftables file for a Linux router
- OPNsense / pfSense steps
- what's possible on consumer routers
- IPv6

The rules redirect all port-53 traffic to Pi-hole (except Pi-hole's own, which
Unbound needs) and reject DNS-over-TLS (port 853).

Queries caught by the redirect show up in logs as coming from the router.
`report.sh bypass` lists them: those are devices that tried to ignore your DNS.

## Maintenance

```sh
sudo pihole -up                    # update Pi-hole
sudo apt update && sudo apt upgrade   # updates Unbound and Ubuntu
sudo git -C /opt/pihole-guard pull && sudo /opt/pihole-guard/configure.sh   # update pihole-guard
cd ~ && sudo pihole-FTL --teleporter  # backup archive of Pi-hole's settings and lists
sudo pihole status
```

If Pi-hole misbehaves and you need the internet back right now,
`sudo pihole disable 10m` turns off blocking for 10 minutes. If the whole box
is down, point your router's DHCP DNS back to the router or your ISP until it's
fixed. Every device depends on this machine for DNS.

## Uninstall

```sh
sudo /opt/pihole-guard/scripts/dashboard.py remove   # page and menu link
sudo pihole uninstall
sudo rm -f /etc/cron.d/pihole-guard /etc/sysctl.d/99-unbound.conf
sudo rm -rf /var/lib/pihole-guard /var/log/pihole-guard
sudo apt remove --purge unbound
```

Set your router's DHCP DNS back and remove the router rules.

## Project layout

```
config.env               your settings
install.sh               one-time install (Unbound + Pi-hole + configure)
configure.sh             apply config.env and lists; safe to re-run
lib/common.sh            shared helpers
unbound/pi-hole.conf     Unbound config (Pi-hole's guide + hardening)
lists/adlists.conf       downloaded lists: category | groups | source
lists/custom/*.txt       your own domains, one file per category
lists/allow.txt          never-block list
scripts/blocklist.sh     add/remove/check your own domains
scripts/report.sh        reports and CSV export
scripts/dashboard.py     dashboard data and long-term history (every 5 min)
dashboard/               the dashboard page (installed into Pi-hole's admin)
scripts/test.sh          check filtering from any device on the LAN
router/                  router rules (OpenWrt, nftables, OPNsense/pfSense)
```

Everything pihole-guard creates in Pi-hole's database is tagged with a
`pihole-guard:` comment. Lists, domains and clients you add in the web admin
are never modified or removed.

## How this was tested

Tested end to end on Ubuntu 24.04 with Pi-hole FTL v6.9.1, Core v6.7, Web v6.6.2
and Unbound 1.19.2:

- The real installer ran unattended, and all lists loaded (about 1.1 million
  domains).
- Per-group blocking was checked with queries from test clients in each group.
- The allowlist overrides blocklists.
- Your own domains block their subdomains and are credited to the right
  category.
- The web admin refuses non-LAN clients.
- Reports and the CSV export match the query database.
- Re-running `configure.sh` changes nothing.
- Removing lists cleans up properly.
- The nftables file passes `nft -c` and replaces itself on re-run.
- The dashboard was built from 35 days of simulated traffic from seven
  devices (360,000 queries) in under a second. Its totals, charts and device
  rows match an independent count of the database. It was rendered in
  Chrome while logged in, in Pi-hole's light and dark themes, with no
  errors. The search was tested in the browser against the same 360,000
  queries (about 0.15 s per search), including exact, wildcard, no-match
  and invalid input. Without a login, the page redirects to Pi-hole's login, and its
  data can't be fetched directly.

The test environment had no outbound DNS, so internet name resolution, DNSSEC
against real zones and the URLhaus download couldn't be exercised there.
`test.sh` checks those on your network.

## Credits

[Pi-hole](https://pi-hole.net) ·
[Unbound](https://nlnetlabs.nl/projects/unbound/) ·
[HaGeZi DNS blocklists](https://github.com/hagezi/dns-blocklists) ·
[Perflyst PiHoleBlocklist](https://github.com/Perflyst/PiHoleBlocklist) ·
[URLhaus by abuse.ch](https://urlhaus.abuse.ch/).
Each list has its own license; see its repository.

## License

pihole-guard's own scripts and files are released under the [MIT License](LICENSE).
Pi-hole, Unbound and the downloaded blocklists keep their own licenses.
