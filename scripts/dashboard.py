#!/usr/bin/env python3
"""pihole-guard dashboard data builder.

Reads Pi-hole's query database read-only and writes the data behind the
dashboard page (https://<pihole>/admin/guard). Also keeps a small database of
daily per-device, per-category totals so long-term views outlive Pi-hole's
own query retention.

    sudo ./scripts/dashboard.py            build data (run every 5 min by cron)
    sudo ./scripts/dashboard.py history    roll completed days into history only
    sudo ./scripts/dashboard.py remove     take the page and its menu link out
    sudo ./scripts/dashboard.py --help

Standard library only. Safe to run while Pi-hole is running: Pi-hole's
database is in WAL mode, so this read-only reader never blocks DNS.
"""
import argparse
import bisect
import json
import os
import shutil
import sqlite3
import sys
import tempfile
import time
from collections import Counter, defaultdict

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TAG = "pihole-guard:"

# FTL query status codes (FTL src/enums.h, is_blocked() in datastructure.c)
BLOCKED = (1, 4, 5, 6, 7, 8, 9, 10, 11, 15, 16, 18)
CATEGORY_ORDER = ["threats", "tv", "bypass", "ai", "ai-strict", "ads",
                  "denylist", "regex", "special", "upstream", "blocklist", "other"]
# Chart groups: the five headline categories, everything else folded into "other".
CHART_CATS = ["ads", "tv", "ai", "threats", "bypass", "other"]


def log(msg):
    print(msg, file=sys.stderr)


def read_config(path):
    cfg = {}
    try:
        with open(path) as fh:
            for line in fh:
                line = line.strip()
                if line.startswith("#") or "=" not in line:
                    continue
                if True:
                    k, v = line.split("=", 1)
                    cfg[k.strip()] = v.strip().strip('"').strip("'")
    except OSError:
        pass
    return cfg


def ro_connect(path):
    # mode=ro: never write to Pi-hole's databases.
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=10)
    con.execute("PRAGMA query_only = ON")
    return con


# --------------------------------------------------------------------------- categories
class Categorizer:
    """Maps (status, list_id) to a category name, as report.sh does.
    Gravity hits store list_id = -(adlist_id + 2) (FTL dnsmasq_interface.c)."""

    def __init__(self, gravity_db):
        self.by_list = {}
        try:
            con = ro_connect(gravity_db)
            for aid, comment in con.execute("SELECT id, comment FROM adlist"):
                if comment and comment.startswith(TAG):
                    self.by_list[-(aid + 2)] = comment[len(TAG):]
                else:
                    self.by_list[-(aid + 2)] = "other"
            con.close()
        except sqlite3.Error as e:
            log(f"warning: cannot read gravity database: {e}")

    def __call__(self, status, list_id):
        if status in (1, 9):
            if list_id is not None and list_id < 0:
                return self.by_list.get(list_id, "other")
            return "blocklist"
        if status in (4, 10):
            return "regex"
        if status in (5, 11):
            return "denylist"
        if status == 16:
            return "special"
        if status in (6, 7, 8, 18):
            return "upstream"
        if status == 15:
            return "other"
        return None  # allowed

    def list_ids(self, *cats):
        return [lid for lid, c in self.by_list.items() if c in cats]


def chart_cat(cat):
    if cat in ("ai", "ai-strict"):
        return "ai"
    if cat in ("special",):
        return "bypass"
    return cat if cat in CHART_CATS else "other"


# --------------------------------------------------------------------------- devices
def load_devices(ftl, gravity_db):
    """ip -> {name, mac, vendor, first_seen}, plus ip -> group names."""
    info = {}
    try:
        rows = ftl.execute("""
            SELECT na.ip, na.name, n.hwaddr, n.macVendor, n.firstSeen
            FROM network_addresses na JOIN network n ON n.id = na.network_id""")
        for ip, name, mac, vendor, first in rows:
            info[ip] = {"name": name or "", "mac": (mac or "").lower(),
                        "vendor": vendor or "", "first_seen": first or 0}
    except sqlite3.Error:
        pass
    groups_by_id = {}
    try:
        con = ro_connect(gravity_db)
        for ident, gname in con.execute("""
                SELECT c.ip, g.name FROM client c
                JOIN client_by_group cg ON cg.client_id = c.id
                JOIN "group" g ON g.id = cg.group_id"""):
            groups_by_id.setdefault(ident.lower(), []).append(gname)
        con.close()
    except sqlite3.Error:
        pass

    def groups_for(ip):
        mac = info.get(ip, {}).get("mac", "")
        g = groups_by_id.get(ip.lower()) or (groups_by_id.get(mac) if mac else None)
        return sorted(g) if g else ["Default"]

    return info, groups_for


# --------------------------------------------------------------------------- aggregation
def local_midnight(ts):
    t = time.localtime(ts)
    return int(time.mktime((t.tm_year, t.tm_mon, t.tm_mday, 0, 0, 0, 0, 0, -1)))


def aggregate(ftl, cat, start, end, bucket_starts):
    """One pass over [start, end): per bucket, per client, per category counts."""
    nb = len(bucket_starts)
    series = {c: [0] * nb for c in CHART_CATS}
    series["allowed"] = [0] * nb
    devices = defaultdict(lambda: {"queries": 0, "blocked": 0, "cats": Counter()})
    totals = Counter()
    # Group in 5-minute slices in SQL, then map slices to chart buckets in Python.
    rows = ftl.execute("""
        SELECT timestamp / 300 * 300 AS t, client, status, list_id, count(*)
        FROM queries WHERE timestamp >= ? AND timestamp < ?
        GROUP BY t, client, status, list_id""", (start, end))
    for t, client, status, list_id, n in rows:
        b = bisect.bisect_right(bucket_starts, t) - 1
        if b < 0:
            continue
        c = cat(status, list_id)
        d = devices[client]
        d["queries"] += n
        totals["queries"] += n
        if c is None:
            series["allowed"][b] += n
        else:
            d["blocked"] += n
            d["cats"][c] += n
            totals["blocked"] += n
            totals[c] += n
            series[chart_cat(c)][b] += n
    return series, devices, totals


def top_blocked(ftl, cat, start, end, limit=100):
    rows = ftl.execute(f"""
        SELECT domain, status, list_id, count(*), count(DISTINCT client)
        FROM queries WHERE timestamp >= ? AND timestamp < ?
          AND status IN ({",".join(map(str, BLOCKED))})
        GROUP BY domain, status, list_id ORDER BY 4 DESC LIMIT {limit * 3}""", (start, end))
    agg = {}
    for domain, status, list_id, hits, devs in rows:
        key = (domain, cat(status, list_id))
        a = agg.setdefault(key, [0, 0])
        a[0] += hits
        a[1] = max(a[1], devs)
    out = [{"domain": d, "category": c, "hits": h, "devices": n}
           for (d, c), (h, n) in agg.items()]
    out.sort(key=lambda r: -r["hits"])
    return out[:limit]


def device_details(ftl, cat, start, end, per=15):
    """Per device: top blocked and allowed domains and an hour-of-day profile."""
    blocked = defaultdict(Counter)
    allowed = defaultdict(Counter)
    for client, domain, status, list_id, n in ftl.execute("""
            SELECT client, domain, status, list_id, count(*) FROM queries
            WHERE timestamp >= ? AND timestamp < ?
            GROUP BY client, domain, status, list_id""", (start, end)):
        c = cat(status, list_id)
        if c is None:
            allowed[client][domain] += n
        else:
            blocked[client][(domain, c)] += n
    hours = defaultdict(lambda: [0] * 24)
    for t, client, n in ftl.execute("""
            SELECT timestamp / 3600 * 3600 AS t, client, count(*) FROM queries
            WHERE timestamp >= ? AND timestamp < ? GROUP BY t, client""", (start, end)):
        hours[client][time.localtime(t).tm_hour] += n
    out = {}
    for client in set(blocked) | set(allowed) | set(hours):
        out[client] = {
            "top_blocked": [{"domain": d, "category": c, "hits": n}
                            for (d, c), n in blocked[client].most_common(per)],
            "top_allowed": [{"domain": d, "hits": n} for d, n in allowed[client].most_common(per)],
            "hours": hours[client],
        }
    return out


# --------------------------------------------------------------------------- history
HISTORY_SCHEMA = """
CREATE TABLE IF NOT EXISTS daily (
  day TEXT NOT NULL, client TEXT NOT NULL, category TEXT NOT NULL, count INTEGER NOT NULL,
  PRIMARY KEY (day, client, category));
CREATE TABLE IF NOT EXISTS days_done (day TEXT PRIMARY KEY);
"""


def roll_history(ftl, cat, hist_path, keep_days):
    os.makedirs(os.path.dirname(hist_path), exist_ok=True)
    h = sqlite3.connect(hist_path)
    h.executescript(HISTORY_SCHEMA)
    done = {r[0] for r in h.execute("SELECT day FROM days_done")}
    first = ftl.execute("SELECT min(timestamp) FROM queries").fetchone()[0]
    today0 = local_midnight(time.time())
    added = 0
    if first:
        d0 = local_midnight(first)
        while d0 < today0:
            d1 = local_midnight(d0 + 26 * 3600)  # next local midnight, DST-safe
            day = time.strftime("%Y-%m-%d", time.localtime(d0))
            if day not in done:
                counts = Counter()
                for client, status, list_id, n in ftl.execute("""
                        SELECT client, status, list_id, count(*) FROM queries
                        WHERE timestamp >= ? AND timestamp < ?
                        GROUP BY client, status, list_id""", (d0, d1)):
                    counts[(client, cat(status, list_id) or "allowed")] += n
                h.executemany("INSERT OR REPLACE INTO daily VALUES (?,?,?,?)",
                              [(day, c, k, n) for (c, k), n in counts.items()])
                h.execute("INSERT OR IGNORE INTO days_done VALUES (?)", (day,))
                added += 1
            d0 = d1
    cutoff = time.strftime("%Y-%m-%d", time.localtime(time.time() - keep_days * 86400))
    h.execute("DELETE FROM daily WHERE day < ?", (cutoff,))
    h.execute("DELETE FROM days_done WHERE day < ?", (cutoff,))
    h.commit()
    os.chmod(hist_path, 0o600)
    return h, added


def history_range(h, ftl, cat, days):
    """Daily series and per-device totals for the last `days` days: history plus today."""
    today0 = local_midnight(time.time())
    day_list = []
    d = today0
    for _ in range(days):
        day_list.append(time.strftime("%Y-%m-%d", time.localtime(d)))
        d = local_midnight(d - 12 * 3600)
    day_list.reverse()
    idx = {day: i for i, day in enumerate(day_list)}
    nb = len(day_list)
    series = {c: [0] * nb for c in CHART_CATS}
    series["allowed"] = [0] * nb
    devices = defaultdict(lambda: {"queries": 0, "blocked": 0, "cats": Counter()})
    totals = Counter()

    def add(i, client, category, n):
        d = devices[client]
        d["queries"] += n
        totals["queries"] += n
        if category == "allowed":
            series["allowed"][i] += n
        else:
            d["blocked"] += n
            d["cats"][category] += n
            totals["blocked"] += n
            totals[category] += n
            series[chart_cat(category)][i] += n

    for day, client, category, n in h.execute(
            "SELECT day, client, category, count FROM daily WHERE day >= ?", (day_list[0],)):
        if day in idx:
            add(idx[day], client, category, n)
    # Today, straight from Pi-hole.
    for client, status, list_id, n in ftl.execute("""
            SELECT client, status, list_id, count(*) FROM queries WHERE timestamp >= ?
            GROUP BY client, status, list_id""", (today0,)):
        add(nb - 1, client, cat(status, list_id) or "allowed", n)
    starts = [int(time.mktime(time.strptime(x, "%Y-%m-%d"))) for x in day_list]
    oldest = h.execute("SELECT min(day) FROM days_done").fetchone()[0]
    return series, devices, totals, starts, oldest


# --------------------------------------------------------------------------- attention
def attention(ftl, cat, now, info, cfg, devices_24h):
    items = []
    since = now - 86400
    week = now - 8 * 86400

    def ids_sql(ids):
        return ",".join(str(i) for i in ids) or "NULL"

    threat_ids = cat.list_ids("threats")
    for client, domain, last, n in ftl.execute(f"""
            SELECT client, domain, max(timestamp), count(*) FROM queries
            WHERE timestamp >= ? AND status IN (1,9) AND list_id IN ({ids_sql(threat_ids)})
            GROUP BY client, domain ORDER BY 3 DESC LIMIT 25""", (since,)):
        items.append({"kind": "threat", "client": client, "time": last,
                      "text": f"tried to reach malicious domain {domain} ({n}x, blocked)"})

    for ip, d in info.items():
        if d["first_seen"] >= since:
            label = d["vendor"] or "unknown vendor"
            items.append({"kind": "new-device", "client": ip, "time": d["first_seen"],
                          "text": f"first seen on the network ({label})"})

    bypass_ids = cat.list_ids("bypass")
    for client, domains, last, n in ftl.execute(f"""
            SELECT client, group_concat(DISTINCT domain), max(timestamp), count(*) FROM queries
            WHERE timestamp >= ? AND (status = 16 OR (status IN (1,9) AND list_id IN ({ids_sql(bypass_ids)})))
            GROUP BY client ORDER BY 4 DESC LIMIT 25""", (since,)):
        doms = (domains or "").split(",")
        sample = ", ".join(doms[:3]) + (f" +{len(doms) - 3} more" if len(doms) > 3 else "")
        items.append({"kind": "bypass", "client": client, "time": last,
                      "text": f"tried to switch to its own encrypted DNS ({n}x): {sample}"})

    tv_ids = cat.list_ids("tv")
    if tv_ids:
        # A domain is new if this device's first tracking query to it in the
        # past 8 days happened within the last 24 hours.
        new_by, has_history = defaultdict(list), set()
        last_seen = defaultdict(int)
        for client, domain, first, last in ftl.execute(f"""
                SELECT client, domain, min(timestamp), max(timestamp) FROM queries
                WHERE timestamp >= ? AND status IN (1,9) AND list_id IN ({ids_sql(tv_ids)})
                GROUP BY client, domain""", (week,)):
            if first >= since:
                new_by[client].append(domain)
                last_seen[client] = max(last_seen[client], last)
            else:
                has_history.add(client)
        for client, new in new_by.items():
            new.sort()
            # Only flag devices with earlier tracking history to compare against.
            if client in has_history:
                sample = ", ".join(new[:3]) + (f" +{len(new) - 3} more" if len(new) > 3 else "")
                items.append({"kind": "tv", "client": client, "time": last_seen[client],
                              "text": f"started calling {len(new)} new tracking domain(s): {sample}"})

    # One client sending nearly everything = devices are using the router for DNS.
    total = sum(d["queries"] for d in devices_24h.values())
    warnings = []
    if total >= 300 and devices_24h:
        top, d = max(devices_24h.items(), key=lambda kv: kv[1]["queries"])
        if d["queries"] / total >= 0.85:
            warnings.append(
                f"{round(100 * d['queries'] / total)}% of queries come from {top}. Devices are "
                f"probably sending DNS through the router, which hides which device made each "
                f"request. See \"Seeing each device instead of the router\" in the pihole-guard README.")
    items.sort(key=lambda i: -i["time"])
    return items[:60], warnings


# --------------------------------------------------------------------------- output
def pack_devices(devices, info, groups_for):
    out = []
    for client, d in devices.items():
        i = info.get(client, {})
        cats = d["cats"]
        out.append({
            "client": client, "name": i.get("name", ""), "vendor": i.get("vendor", ""),
            "groups": groups_for(client), "queries": d["queries"], "blocked": d["blocked"],
            "ads": cats["ads"], "tv": cats["tv"], "ai": cats["ai"] + cats["ai-strict"],
            "threats": cats["threats"], "bypass": cats["bypass"] + cats["special"],
            "other": d["blocked"] - sum(cats[k] for k in ("ads", "tv", "ai", "ai-strict",
                                                         "threats", "bypass", "special")),
        })
    out.sort(key=lambda r: -r["queries"])
    return out


def pack_totals(totals, devices):
    return {
        "queries": totals["queries"], "blocked": totals["blocked"], "devices": len(devices),
        "threats": totals["threats"], "bypass": totals["bypass"] + totals["special"],
        "tv": totals["tv"], "ai": totals["ai"] + totals["ai-strict"], "ads": totals["ads"],
    }


MENU_START = "<!-- pihole-guard -->"
MENU_END = "<!-- /pihole-guard -->"
MENU_ITEM = (
    "                " + MENU_START + "\n"
    "                <li class=\"menu-analysis<? if scriptname == 'guard' then ?> active<? end ?>\">\n"
    "                    <a href=\"<?=webhome?>guard\">\n"
    "                        <i class=\"fa fa-fw menu-icon fa-shield-alt\"></i> <span>Guard Dashboard</span>\n"
    "                    </a>\n"
    "                </li>\n"
    "                " + MENU_END + "\n")
MENU_ANCHOR = 'href="<?=webhome?>queries"'


def _write_like(path, text):
    """Replace a file atomically, keeping its owner and mode."""
    st = os.stat(path)
    tmp = path + ".pihole-guard.tmp"
    with open(tmp, "w") as fh:
        fh.write(text)
    os.chmod(tmp, st.st_mode & 0o7777)
    try:
        os.chown(tmp, st.st_uid, st.st_gid)
    except OSError:
        pass
    os.replace(tmp, path)


def _strip_menu(text):
    s, e = text.find(MENU_START), text.find(MENU_END)
    if s < 0 or e < 0:
        return text
    line_start = text.rfind("\n", 0, s) + 1
    line_end = text.find("\n", e)
    return text[:line_start] + text[line_end + 1 if line_end >= 0 else len(text):]


def ensure_menu(admin_dir, verbose):
    """Add a 'Guard Dashboard' entry under 'Query Log' in Pi-hole's menu.
    Pi-hole updates reset this file; the 5-minute job puts the entry back.
    Inserted only after an exact match on Pi-hole's Query Log entry; if Pi-hole
    changes its menu layout, nothing is touched (the page still works by URL)."""
    path = os.path.join(admin_dir, "scripts", "lua", "sidebar.lp")
    try:
        with open(path) as fh:
            text = fh.read()
    except OSError:
        return
    if MENU_ITEM in text:
        return
    base = _strip_menu(text)  # an older version of our entry, if any
    a = base.find(MENU_ANCHOR)
    li_end = base.find("</li>", a) if a >= 0 else -1
    nl = base.find("\n", li_end) if li_end >= 0 else -1
    if nl < 0:
        log("warning: Pi-hole's menu layout changed; skipping the menu link "
            "(the dashboard still works at /admin/guard)")
        return
    _write_like(path, base[:nl + 1] + MENU_ITEM + base[nl + 1:])
    if verbose:
        log(f"added menu link to {path}")


def remove_page(admin_dir):
    for p in (os.path.join(admin_dir, "guard.lp"),
              os.path.join(admin_dir, "scripts", "js", "pihole-guard.js")):
        try:
            os.remove(p)
        except FileNotFoundError:
            pass
    path = os.path.join(admin_dir, "scripts", "lua", "sidebar.lp")
    try:
        with open(path) as fh:
            text = fh.read()
    except OSError:
        return
    stripped = _strip_menu(text)
    if stripped != text:
        _write_like(path, stripped)


def ensure_page(admin_dir, verbose):
    """Pi-hole updates wipe extra files from its web folder; put ours back."""
    pairs = [(os.path.join(ROOT, "dashboard", "guard.lp"), os.path.join(admin_dir, "guard.lp")),
             (os.path.join(ROOT, "dashboard", "pihole-guard.js"),
              os.path.join(admin_dir, "scripts", "js", "pihole-guard.js"))]
    for src, dst in pairs:
        if not os.path.isdir(os.path.dirname(dst)):
            log(f"warning: {os.path.dirname(dst)} not found; is Pi-hole's web interface installed?")
            return
        with open(src, "rb") as a:
            want = a.read()
        try:
            with open(dst, "rb") as b:
                if b.read() == want:
                    continue
        except OSError:
            pass
        tmp = dst + ".tmp"
        with open(tmp, "wb") as fh:
            fh.write(want)
        os.chmod(tmp, 0o644)
        os.replace(tmp, dst)
        if verbose:
            log(f"installed {dst}")


def write_json(data, path, group="pihole"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    text = json.dumps(data, separators=(",", ":"), ensure_ascii=True)
    text = text.replace("</", "<\\/")  # safe inside the page's <script> data block
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".dashboard.")
    with os.fdopen(fd, "w") as fh:
        fh.write(text)
    try:
        shutil.chown(tmp, group=group)  # Pi-hole's web server runs as this group
    except (LookupError, PermissionError, OSError):
        pass
    os.chmod(tmp, 0o640)
    os.replace(tmp, path)
    return len(text)


def build(args, cfg):
    t0 = time.time()
    now = int(time.time())
    cat = Categorizer(args.gravity_db)
    ftl = ro_connect(args.ftl_db)
    info, groups_for = load_devices(ftl, args.gravity_db)
    keep = int(cfg.get("HISTORY_DAYS", "730") or 730)
    h, added = roll_history(ftl, cat, args.history_db, keep)

    ranges = {}
    # 24 hours, hourly; 7 days, 6-hourly: straight from Pi-hole's queries.
    for key, span, step in (("24h", 86400, 3600), ("7d", 7 * 86400, 6 * 3600)):
        start = (now - span) // step * step + step
        starts = list(range(start, now + 1, step))
        series, devices, totals = aggregate(ftl, cat, start, now + 1, starts)
        ranges[key] = {"label": "24 hours" if key == "24h" else "7 days", "step": step,
                       "starts": starts, "series": series,
                       "totals": pack_totals(totals, devices),
                       "devices": pack_devices(devices, info, groups_for),
                       "top_blocked": top_blocked(ftl, cat, start, now + 1)}
        if key == "24h":
            devices_24h = devices
    # 30 days and 1 year, daily: history database plus today.
    for key, days, label in (("30d", 30, "30 days"), ("1y", 365, "1 year")):
        series, devices, totals, starts, oldest = history_range(h, ftl, cat, days)
        r = {"label": label, "step": 86400, "starts": starts, "series": series,
             "totals": pack_totals(totals, devices),
             "devices": pack_devices(devices, info, groups_for), "history_from": oldest}
        if key == "30d":
            start = starts[0]
            r["top_blocked"] = top_blocked(ftl, cat, start, now + 1)
        ranges[key] = r

    details = device_details(ftl, cat, now - 7 * 86400, now + 1)
    items, warnings = attention(ftl, cat, now, info, cfg, devices_24h)
    names = {ip: d["name"] for ip, d in info.items() if d["name"]}
    data = {"generated": now, "version": 1, "ranges": ranges, "attention": items,
            "warnings": warnings, "details": details, "names": names,
            # list_id (as stored by FTL) -> category, for labelling live search results
            "lists": {str(k): v for k, v in cat.by_list.items()},
            "retention_days": int(cfg.get("RETENTION_DAYS", "90") or 90),
            "build_seconds": round(time.time() - t0, 2)}
    size = write_json(data, args.out)
    h.close()
    ftl.close()
    if not args.no_page:
        ensure_page(args.admin_dir, args.verbose)
        ensure_menu(args.admin_dir, args.verbose)
    if args.verbose:
        log(f"dashboard data: {size // 1024} KB, {len(details)} devices, "
            f"{added} day(s) added to history, {time.time() - t0:.1f}s")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command", nargs="?", default="build", choices=["build", "history", "remove"],
                   help="build (default), history (roll up days only), remove (take the page and menu link out)")
    p.add_argument("--ftl-db", default="/etc/pihole/pihole-FTL.db")
    p.add_argument("--gravity-db", default="/etc/pihole/gravity.db")
    p.add_argument("--history-db", default="/var/lib/pihole-guard/history.db")
    p.add_argument("--out", default="/var/lib/pihole-guard/dashboard.json")
    p.add_argument("--admin-dir", default="/var/www/html/admin")
    p.add_argument("--config", default=os.environ.get("PG_CONFIG", os.path.join(ROOT, "config.env")))
    p.add_argument("--no-page", action="store_true", help="don't (re)install the page files")
    p.add_argument("-v", "--verbose", action="store_true")
    args = p.parse_args()
    cfg = read_config(args.config)
    try:
        if args.command == "remove":
            remove_page(args.admin_dir)
            log("removed the dashboard page and menu link")
        elif args.command == "history":
            cat = Categorizer(args.gravity_db)
            ftl = ro_connect(args.ftl_db)
            h, added = roll_history(ftl, cat, args.history_db, int(cfg.get("HISTORY_DAYS", "730") or 730))
            h.close()
            log(f"{added} day(s) added to history")
        else:
            build(args, cfg)
    except sqlite3.Error as e:
        log(f"error: {e}")
        sys.exit(1)


if __name__ == "__main__":
    main()
