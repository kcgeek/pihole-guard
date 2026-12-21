/* pihole-guard dashboard. Renders /var/lib/pihole-guard/dashboard.json,
 * embedded by guard.lp. Every value from the data is inserted with
 * textContent (domains and names are untrusted input). */
(function () {
  "use strict";

  var CATS = [
    { key: "ads", label: "ads" },
    { key: "tv", label: "tv" },
    { key: "ai", label: "ai" },
    { key: "threats", label: "threats" },
    { key: "bypass", label: "bypass" },
    { key: "other", label: "other" }
  ];
  var COLOR = { ads: "#7F77DD", tv: "#1D9E75", ai: "#D4537E", "ai-strict": "#D4537E", threats: "#E24B4A",
    bypass: "#EF9F27", special: "#EF9F27", other: "#878787" };
  var KIND = {
    threat: { label: "threat", color: "#E24B4A" },
    "new-device": { label: "new device", color: "#378ADD" },
    bypass: { label: "bypass", color: "#BA7517" },
    tv: { label: "tv", color: "#1D9E75" }
  };

  var root = document.getElementById("pg-root");
  var data = null;
  try { data = JSON.parse(document.getElementById("pg-data").textContent); } catch (e) { data = null; }

  var state = { range: "24h", sort: "queries", desc: true, cat: "all", open: {} };
  try { state.range = localStorage.getItem("pg-range") || "24h"; } catch (e) { /* storage unavailable */ }

  // ------------------------------------------------------------------ helpers
  function el(tag, attrs, children) {
    var n = document.createElement(tag);
    if (attrs) {
      Object.keys(attrs).forEach(function (k) {
        if (k === "text") n.textContent = attrs[k];
        else if (k === "class") n.className = attrs[k];
        else if (k.indexOf("on") === 0) n.addEventListener(k.slice(2), attrs[k]);
        else n.setAttribute(k, attrs[k]);
      });
    }
    (children || []).forEach(function (c) {
      if (c === null || c === undefined) return;
      n.appendChild(typeof c === "string" ? document.createTextNode(c) : c);
    });
    return n;
  }
  function svg(tag, attrs) {
    var n = document.createElementNS("http://www.w3.org/2000/svg", tag);
    Object.keys(attrs || {}).forEach(function (k) { n.setAttribute(k, attrs[k]); });
    return n;
  }
  var fmt = new Intl.NumberFormat();
  function num(n) { return fmt.format(Math.round(n || 0)); }
  function pct(a, b) { return b ? Math.round((100 * a) / b) + "%" : "0%"; }
  function ago(ts) {
    var s = Math.max(0, Date.now() / 1000 - ts);
    if (s < 90) return "just now";
    if (s < 3600) return Math.round(s / 60) + " min ago";
    if (s < 86400) return Math.round(s / 3600) + " h ago";
    return Math.round(s / 86400) + " days ago";
  }
  function when(ts) {
    var d = new Date(ts * 1000);
    return d.toLocaleString([], { weekday: "short", hour: "2-digit", minute: "2-digit" });
  }
  function devName(client) {
    var n = data.names && data.names[client];
    return n ? n : client;
  }
  function badge(cat) {
    return el("span", { class: "pg-badge", text: cat, style: "background:" + (COLOR[cat] || COLOR.other) });
  }
  function box(title, body, extraHeader) {
    return el("div", { class: "box" }, [
      el("div", { class: "box-header with-border" }, [el("h3", { class: "box-title", text: title }), extraHeader || null]),
      el("div", { class: "box-body" }, body)
    ]);
  }

  // ------------------------------------------------------------------ sections
  function header(r) {
    var buttons = el("div", { class: "btn-group pg-ranges", role: "group", "aria-label": "Time range" });
    ["24h", "7d", "30d", "1y"].forEach(function (k) {
      if (!data.ranges[k]) return;
      buttons.appendChild(el("button", {
        type: "button", class: "btn btn-default btn-sm" + (k === state.range ? " active" : ""),
        "aria-pressed": String(k === state.range), text: data.ranges[k].label,
        onclick: function () {
          state.range = k;
          try { localStorage.setItem("pg-range", k); } catch (e) { /* ignore */ }
          render();
        }
      }));
    });
    return el("div", { class: "pg-bar" }, [
      el("div", null, [
        el("strong", { text: "pihole-guard" }),
        el("span", { class: "pg-muted", text: "  updated " + ago(data.generated) + " · refreshes every 5 minutes" })
      ]),
      buttons
    ]);
  }

  function cards(t) {
    function card(label, value, cls) {
      return el("div", { class: "pg-card" + (cls ? " " + cls : "") }, [
        el("div", { class: "l", text: label }), el("div", { class: "v", text: value })
      ]);
    }
    return el("div", { class: "pg-cards" }, [
      card("Queries", num(t.queries)),
      card("Blocked", pct(t.blocked, t.queries)),
      card("Devices", num(t.devices)),
      card("Ads blocked", num(t.ads)),
      card("TV telemetry", num(t.tv)),
      card("AI blocked", num(t.ai)),
      card("Threats", num(t.threats), "threat"),
      card("Bypass attempts", num(t.bypass), "bypass")
    ]);
  }

  function niceMax(v) {
    var p = Math.pow(10, Math.floor(Math.log10(v))), m = v / p;
    return (m <= 1 ? 1 : m <= 2 ? 2 : m <= 2.5 ? 2.5 : m <= 5 ? 5 : 10) * p;
  }

  function tickLabel(ts, step, i, n) {
    var d = new Date(ts * 1000);
    if (step <= 3600) return d.getHours() % 6 === 0 ? d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" }) : "";
    if (step < 86400) return d.getHours() === 0 || i === 0 ? d.toLocaleDateString([], { weekday: "short" }) : "";
    if (n <= 31) return i % 5 === 0 || i === n - 1 ? d.toLocaleDateString([], { month: "short", day: "numeric" }) : "";
    return d.getDate() === 1 ? d.toLocaleDateString([], { month: "short" }) : "";
  }

  function chart(r) {
    var n = r.starts.length, W = 960, H = 220, top = 8, bottom = 22, left = 44;
    var showAllowed = state.showAllowed;
    var totals = r.starts.map(function (_, i) {
      var s = 0;
      CATS.forEach(function (c) { s += r.series[c.key][i]; });
      return s + (showAllowed ? r.series.allowed[i] : 0);
    });
    var max = niceMax(Math.max(1, Math.max.apply(null, totals)));
    var s = svg("svg", { viewBox: "0 0 " + W + " " + H, width: "100%", role: "img",
      "aria-label": "Blocked queries over " + r.label + " by category" });
    var plotW = W - left - 4, bw = plotW / n, scale = (H - top - bottom) / max;
    // grid + y labels
    [0, 0.5, 1].forEach(function (f) {
      var y = H - bottom - f * (H - top - bottom);
      s.appendChild(svg("line", { x1: left, x2: W, y1: y, y2: y, stroke: "currentColor", "stroke-opacity": "0.12" }));
      var t = svg("text", { x: left - 6, y: y + 4, "text-anchor": "end" });
      t.textContent = num(f * max);
      s.appendChild(t);
    });
    r.starts.forEach(function (ts, i) {
      var y = H - bottom, x = left + i * bw + Math.max(0.5, bw * 0.12), w = Math.max(1, bw * 0.76);
      var g = svg("g", {});
      var tip = [new Date(ts * 1000).toLocaleString([], r.step < 86400
        ? { weekday: "short", hour: "2-digit", minute: "2-digit" } : { month: "short", day: "numeric" })];
      var layers = CATS.map(function (c) { return { key: c.key, v: r.series[c.key][i], color: COLOR[c.key] }; });
      if (showAllowed) layers.push({ key: "allowed", v: r.series.allowed[i], color: "rgba(127,127,127,.35)" });
      layers.forEach(function (L) {
        if (!L.v) return;
        var h = Math.max(1, L.v * scale);
        y -= h;
        g.appendChild(svg("rect", { x: x, y: y, width: w, height: h, fill: L.color }));
        tip.push(L.key + ": " + num(L.v));
      });
      var title = svg("title", {});
      title.textContent = tip.join("\n");
      g.appendChild(title);
      s.appendChild(g);
      var lab = tickLabel(ts, r.step, i, n);
      if (lab) {
        var t = svg("text", { x: left + i * bw + bw / 2, y: H - 6, "text-anchor": "middle" });
        t.textContent = lab;
        s.appendChild(t);
      }
    });
    var legend = el("div", { class: "pg-legend" }, CATS.map(function (c) {
      return el("span", null, [el("span", { class: "pg-sw", style: "background:" + COLOR[c.key] }), c.label]);
    }));
    var toggle = el("label", { class: "pg-muted", style: "margin-left:auto;font-weight:normal" }, [
      el("input", { type: "checkbox", style: "margin-right:4px", onchange: function (e) { state.showAllowed = e.target.checked; render(); } }),
      "include allowed queries"
    ]);
    if (showAllowed) toggle.firstChild.checked = true;
    legend.appendChild(toggle);
    var note = r.history_from && r.step === 86400
      ? el("div", { class: "pg-muted", text: "Daily history available from " + r.history_from + "." }) : null;
    return box((showAllowed ? "Queries" : "Blocked queries") + " by category, " + r.label, [s, legend, note]);
  }

  function attentionBox() {
    var items = data.attention || [];
    var body;
    if (!items.length) {
      body = [el("p", { class: "pg-muted", text: "Nothing needs attention in the last 24 hours: no threats, new devices, bypass attempts or new TV trackers." })];
    } else {
      body = [el("ul", { class: "pg-att" }, items.map(function (it) {
        var k = KIND[it.kind] || { label: it.kind, color: "#878787" };
        return el("li", null, [
          el("span", { class: "pg-badge", text: k.label, style: "background:" + k.color }), " ",
          el("strong", { text: devName(it.client) }),
          devName(it.client) !== it.client ? el("span", { class: "pg-muted", text: " " + it.client }) : null,
          " " + it.text + " ",
          el("span", { class: "pg-muted", text: "· " + when(it.time) })
        ]);
      }))];
    }
    return box("Needs attention (last 24 hours)", body);
  }

  var DEV_COLS = [
    { key: "name", label: "Device" }, { key: "queries", label: "Queries", num: true },
    { key: "blockedPct", label: "Blocked", num: true }, { key: "ads", label: "Ads", num: true },
    { key: "tv", label: "TV", num: true }, { key: "ai", label: "AI", num: true },
    { key: "threats", label: "Threats", num: true }, { key: "bypass", label: "Bypass", num: true },
    { key: "groups", label: "Group" }
  ];

  function detailRow(d, ncols) {
    var det = (data.details || {})[d.client];
    var cell = el("td", { colspan: String(ncols) });
    if (!det) {
      cell.appendChild(el("span", { class: "pg-muted", text: "No activity in the last 7 days." }));
      return el("tr", { class: "pg-detail" }, [cell]);
    }
    var maxH = Math.max(1, Math.max.apply(null, det.hours));
    var hs = svg("svg", { viewBox: "0 0 240 50", width: "240", height: "50", role: "img", "aria-label": "Activity by hour of day" });
    det.hours.forEach(function (v, h) {
      var bh = Math.max(v ? 1 : 0, (v / maxH) * 38);
      hs.appendChild(svg("rect", { x: h * 10 + 1, y: 40 - bh, width: 8, height: bh, fill: "#378ADD" }));
      if (h % 6 === 0) { var t = svg("text", { x: h * 10, y: 50 }); t.textContent = String(h); hs.appendChild(t); }
    });
    function list(title, rows, withCat) {
      return el("div", null, [
        el("strong", { text: title }),
        rows.length ? el("ol", null, rows.map(function (r) {
          return el("li", null, [withCat ? badge(r.category) : null, withCat ? " " : null, r.domain + " ",
            el("span", { class: "pg-muted", text: "(" + num(r.hits) + ")" })]);
        })) : el("div", { class: "pg-muted", text: "none" })
      ]);
    }
    var meta = [d.client, d.vendor, "group: " + d.groups.join(", ")].filter(Boolean).join(" · ");
    cell.appendChild(el("div", { class: "pg-muted", style: "margin-bottom:8px", text: meta + " · last 7 days" }));
    cell.appendChild(el("div", { class: "pg-cols" }, [
      el("div", null, [el("strong", { text: "Activity by hour of day" }), el("div", null, [hs])]),
      list("Top blocked", det.top_blocked, true),
      list("Top allowed", det.top_allowed, false)
    ]));
    return el("tr", { class: "pg-detail" }, [cell]);
  }

  function devicesBox(r) {
    var rows = r.devices.map(function (d) {
      var o = Object.assign({}, d);
      o.name = d.name || d.client;
      o.blockedPct = d.queries ? d.blocked / d.queries : 0;
      o.groupsText = d.groups.join(", ");
      return o;
    });
    var k = state.sort;
    rows.sort(function (a, b) {
      var va = k === "groups" ? a.groupsText : a[k], vb = k === "groups" ? b.groupsText : b[k];
      var c = typeof va === "string" ? va.localeCompare(vb) : va - vb;
      return state.desc ? -c : c;
    });
    var thead = el("tr", null, DEV_COLS.map(function (c) {
      var arrow = state.sort === c.key ? (state.desc ? " ▾" : " ▴") : "";
      return el("th", {
        class: c.num ? "num" : "", text: c.label + arrow, tabindex: "0",
        "aria-sort": state.sort === c.key ? (state.desc ? "descending" : "ascending") : "none",
        onclick: function () { sortBy(c.key); },
        onkeydown: function (e) { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); sortBy(c.key); } }
      });
    }));
    var tbody = el("tbody");
    rows.forEach(function (d) {
      var nameCell = el("td", null, [el("strong", { text: d.name })]);
      if (d.name !== d.client) nameCell.appendChild(el("span", { class: "pg-muted", text: " " + d.client }));
      var cells = [nameCell,
        el("td", { class: "num", text: num(d.queries) }),
        el("td", { class: "num", text: pct(d.blocked, d.queries) }),
        el("td", { class: "num", text: num(d.ads) }),
        el("td", { class: "num", text: num(d.tv) }),
        el("td", { class: "num", text: num(d.ai) }),
        el("td", { class: "num", text: num(d.threats), style: d.threats ? "color:#E24B4A;font-weight:600" : "" }),
        el("td", { class: "num", text: num(d.bypass), style: d.bypass ? "color:#BA7517;font-weight:600" : "" }),
        el("td", { text: d.groupsText })];
      var open = !!state.open[d.client];
      var tr = el("tr", {
        class: "pg-dev", tabindex: "0", "aria-expanded": String(open),
        onclick: function () { toggle(d.client); },
        onkeydown: function (e) { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); toggle(d.client); } }
      }, cells);
      tbody.appendChild(tr);
      if (open) tbody.appendChild(detailRow(d, DEV_COLS.length));
    });
    var table = el("div", { class: "table-responsive" }, [
      el("table", { class: "table table-condensed pg-t" }, [el("thead", null, [thead]), tbody])
    ]);
    var hint = el("p", { class: "pg-muted", text: rows.length
      ? "Click a device for its top domains and hourly activity. Names come from Pi-hole's network table."
      : "No devices in this range yet." });
    return box("Devices, " + r.label, [table, hint]);
  }
  function sortBy(key) {
    if (state.sort === key) state.desc = !state.desc; else { state.sort = key; state.desc = key !== "name" && key !== "groups"; }
    render();
  }
  function toggle(client) { state.open[client] = !state.open[client]; render(); }

  function topBox(r) {
    if (!r.top_blocked) {
      return box("Top blocked domains", [el("p", { class: "pg-muted",
        text: "Domain-level detail isn't kept in the long-term history. Choose 24 hours, 7 days or 30 days." })]);
    }
    var cats = ["all"];
    r.top_blocked.forEach(function (t) { if (cats.indexOf(t.category) < 0) cats.push(t.category); });
    if (cats.indexOf(state.cat) < 0) state.cat = "all";
    var select = el("select", { class: "form-control input-sm", style: "width:auto;display:inline-block;margin-left:8px",
      "aria-label": "Filter by category", onchange: function (e) { state.cat = e.target.value; render(); } },
      cats.map(function (c) { var o = el("option", { value: c, text: c }); if (c === state.cat) o.selected = true; return o; }));
    var all = r.top_blocked.filter(function (t) { return state.cat === "all" || t.category === state.cat; });
    var rows = state.allTop ? all : all.slice(0, 25);
    var tbody = el("tbody", null, rows.map(function (t) {
      return el("tr", null, [el("td", null, [badge(t.category)]), el("td", { text: t.domain, style: "word-break:break-all" }),
        el("td", { class: "num", text: num(t.hits) }), el("td", { class: "num", text: num(t.devices) })]);
    }));
    var table = el("table", { class: "table table-condensed pg-t" }, [
      el("thead", null, [el("tr", null, [el("th", { text: "Category" }), el("th", { text: "Domain" }),
        el("th", { class: "num", text: "Hits" }), el("th", { class: "num", text: "Devices" })])]), tbody]);
    var more = all.length > 25 ? el("button", { type: "button", class: "btn btn-default btn-sm",
      text: state.allTop ? "Show top 25" : "Show all " + all.length,
      onclick: function () { state.allTop = !state.allTop; render(); } }) : null;
    return box("Top blocked domains, " + r.label, [rows.length ? table : el("p", { class: "pg-muted", text: "None." }), more],
      el("div", { class: "box-tools pull-right" }, [select]));
  }

  // ------------------------------------------------------------------ render
  function render() {
    root.textContent = "";
    if (!data || !data.ranges) {
      root.appendChild(box("pihole-guard", [el("p", { text:
        "No dashboard data yet. It's built every 5 minutes; to build it now run: sudo /opt/pihole-guard/scripts/dashboard.py" })]));
      return;
    }
    if (!data.ranges[state.range]) state.range = "24h";
    var r = data.ranges[state.range];
    root.appendChild(header(r));
    (data.warnings || []).forEach(function (w) { root.appendChild(el("div", { class: "pg-warn", text: w })); });
    if (Date.now() / 1000 - data.generated > 1800) {
      root.appendChild(el("div", { class: "pg-warn", text: "This data is more than 30 minutes old. Check that the pihole-guard schedule is running (/etc/cron.d/pihole-guard)." }));
    }
    root.appendChild(cards(r.totals));
    root.appendChild(chart(r));
    root.appendChild(attentionBox());
    root.appendChild(devicesBox(r));
    root.appendChild(topBox(r));
  }

  render();
})();
