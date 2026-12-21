<? --[[
*  pihole-guard dashboard page. Installed to /var/www/html/admin/guard.lp by
*  scripts/dashboard.py (re-installed automatically after Pi-hole updates).
*  Requires Pi-hole's admin login: header_authenticated.lp redirects to the
*  login page otherwise. Data comes from /var/lib/pihole-guard/dashboard.json,
*  which is outside the web folder and can't be fetched directly.
--]]
mg.include('scripts/lua/header_authenticated.lp','r')
?>
<style>
#pg-root { --pg-ads:#7F77DD; --pg-tv:#1D9E75; --pg-ai:#D4537E; --pg-threats:#E24B4A; --pg-bypass:#EF9F27; --pg-other:#878787; --pg-allowed:rgba(127,127,127,.25); }
#pg-root .pg-bar { display:flex; flex-wrap:wrap; align-items:center; justify-content:space-between; gap:8px; margin-bottom:12px; }
#pg-root .pg-ranges .btn.active { font-weight:600; }
#pg-root .pg-cards { display:grid; grid-template-columns:repeat(2,minmax(0,1fr)); gap:10px; margin-bottom:14px; }
@media (min-width:768px) { #pg-root .pg-cards { grid-template-columns:repeat(4,minmax(0,1fr)); } }
@media (min-width:1500px) { #pg-root .pg-cards { grid-template-columns:repeat(8,minmax(0,1fr)); } }
#pg-root .pg-card { border:1px solid rgba(127,127,127,.3); border-radius:6px; padding:10px 12px; }
#pg-root .pg-card .l { font-size:12px; opacity:.75; }
#pg-root .pg-card .v { font-size:24px; font-weight:600; line-height:1.3; }
#pg-root .pg-card.threat .v { color:var(--pg-threats); }
#pg-root .pg-card.bypass .v { color:var(--pg-bypass); }
#pg-root .pg-legend { display:flex; flex-wrap:wrap; gap:14px; font-size:12px; margin-top:6px; }
#pg-root .pg-sw { display:inline-block; width:10px; height:10px; border-radius:2px; margin-right:4px; vertical-align:-1px; }
#pg-root svg text { fill:currentColor; font-size:11px; opacity:.75; }
#pg-root .pg-badge { display:inline-block; font-size:11px; padding:1px 7px; border-radius:4px; color:#fff; white-space:nowrap; }
#pg-root .pg-att { list-style:none; padding:0; margin:0; }
#pg-root .pg-att li { padding:6px 0; border-bottom:1px solid rgba(127,127,127,.2); }
#pg-root .pg-att li:last-child { border-bottom:0; }
#pg-root .pg-muted { opacity:.7; font-size:12px; }
#pg-root table.pg-t { width:100%; }
#pg-root table.pg-t th { cursor:pointer; user-select:none; white-space:nowrap; }
#pg-root table.pg-t th.num, #pg-root table.pg-t td.num { text-align:right; }
#pg-root table.pg-t tr.pg-dev { cursor:pointer; }
#pg-root table.pg-t tr.pg-dev:hover td { background:rgba(127,127,127,.08); }
#pg-root .pg-detail td { background:rgba(127,127,127,.06); }
#pg-root .pg-cols { display:grid; grid-template-columns:repeat(auto-fit,minmax(260px,1fr)); gap:16px; }
#pg-root .pg-cols ol { padding-left:18px; margin:4px 0 0; }
#pg-root .pg-cols li { word-break:break-all; }
#pg-search .pg-sform { display:flex; flex-wrap:wrap; gap:8px; align-items:center; }
#pg-search .pg-sform input[type=search] { flex:1 1 260px; min-width:200px; }
#pg-search .pg-err { color:#E24B4A; font-size:12px; margin-top:6px; }
#pg-search .pg-muted, #pg-root .pg-muted { opacity:.7; font-size:12px; }
#pg-search table { width:100%; }
#pg-search th.num, #pg-search td.num { text-align:right; }
#pg-search tr.pg-hit { cursor:pointer; }
#pg-search tr.pg-hit:hover td { background:rgba(127,127,127,.08); }
#pg-search .pg-detail td { background:rgba(127,127,127,.06); }
#pg-search .pg-badge { display:inline-block; font-size:11px; padding:1px 7px; border-radius:4px; color:#fff; white-space:nowrap; }
#pg-search td.dom { word-break:break-all; }
#pg-root .pg-warn { border-left:4px solid var(--pg-bypass); padding:8px 12px; margin-bottom:12px; background:rgba(239,159,39,.12); }
</style>

<div id="pg-search"></div>
<div id="pg-root">
  <div class="box"><div class="box-body">Loading dashboard&hellip;</div></div>
</div>
<script type="application/json" id="pg-data"><?
local f = io.open('/var/lib/pihole-guard/dashboard.json', 'r')
if f then mg.write(f:read('*a')) f:close() else mg.write('null') end
?></script>
<script src="<?=pihole.fileversion('scripts/js/pihole-guard.js')?>"></script>

<? mg.include('scripts/lua/footer.lp','r')?>
