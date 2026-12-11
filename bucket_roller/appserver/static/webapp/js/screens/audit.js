/* calaguard · bucket roller — screen: audit.
   Ported from /tmp/opencode/sbr-concepts/audit.html. v2.9.1: console tail +
   stats from the REST endpoint; the console REFRESHES on the 3 s flush
   cadence (real refetch, not simulated appends); NO mock fallback. */
(function () {
  "use strict";
  var D = window.BRData;

  // v3.0.6 source badge: index-backed (survives app-state wipe) vs local cache.
  function srcBadge(src) {
    var idx = src === "index";
    return '<span class="chip ' + (idx ? "ok" : "warn") + '" title="' +
      (idx ? "read from the bucket_roller index" : "index unreachable - local fallback cache") +
      '">' + (idx ? "INDEX" : "LOCAL CACHE") + '</span>';
  }

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.audit = {
    title: "calaguard · bucket roller — audit",
    mount: { sceneOpacity: .45, trailsOpacity: .5 },
    load: function () { return D.api().then(map); },
    env: function () { return "<app>/log/bucket_roller.log via REST"; },
    render: function (s) {
      return '<div class="cols" style="grid-template-columns:1.9fr 1fr">' +
        '<section class="panel" style="animation-delay:.05s"><div class="ph"><h2>Audit stream</h2><span class="sub">live tail · newest first</span><span class="right">' + srcBadge(s.source) + ' flushing every 3 s</span></div>' +
        '<div class="frow"><button class="pill on" data-f="all">all</button><button class="pill" data-f="info">info</button><button class="pill" data-f="warn">warn</button><button class="pill" data-f="err">error</button>' +
        '<span class="sp">levels color-coded · guard refusals logged</span></div>' +
        '<div class="scroll"><div id="console"></div></div></section>' +
        '<div class="col">' +
        '<section class="panel stats" style="animation-delay:.15s"><div class="ph"><h2>Stream stats</h2><span class="sub">last 7 d</span></div>' +
        '<div class="kv"><span class="k">lines</span><span class="v">' + s.stats.lines + '</span></div>' +
        '<div class="kv"><span class="k">warn</span><span class="v">' + s.stats.warn + '</span></div>' +
        '<div class="kv"><span class="k">error</span><span class="v">' + s.stats.error + '</span></div>' +
        '<div class="kv"><span class="k">actions</span><span class="v">' + window.BR.esc(s.stats.actions) + '</span></div>' +
        '<div class="kv"><span class="k">last flush</span><span class="v">' + window.BR.esc(s.stats.lastFlush) + '</span></div>' +
        '<div class="kv"><span class="k">local log</span><span class="v ' + (s.logState === "ok" ? "" : "warnv") + '">' + window.BR.esc(s.logState) + '</span></div>' +
        '<div class="hint" style="margin-top:10px">provenance keys (operator, requested_via, job_id) are additive since v2.2.0 — older events lack them; the local log remains the source of truth</div></section>' +
        '<section class="panel stats" style="animation-delay:.2s"><div class="ph"><h2>Event audit</h2><span class="sub">PRE → POST per index · v3.0.4</span></div>' +
        (s.eventAudit.length
          ? s.eventAudit.map(function (e) {
              var chip = e.verdict === "pass" ? "ok" : e.verdict === "mismatch" ? "err" : "warn";
              var txt = e.delta == null ? "count unavailable"
                : window.BR.esc(e.events_before + " → " + e.events_after + " (Δ " + e.delta + ")");
              return '<div class="kv"><span class="k">' + window.BR.esc(e.index) + '</span>' +
                '<span class="v"><span class="chip ' + chip + '">' + window.BR.esc(e.verdict.toUpperCase()) + '</span> ' + txt + '</span></div>';
            }).join("")
          : '<div class="hint">no event-count records yet — the audit lands with the next REAL run (delta 0 proves no legacy event lost)</div>') +
        '</section>' +
        '<section class="panel stats" style="animation-delay:.22s"><div class="ph"><h2>Bucket state</h2><span class="sub">snapshot index · per bucket</span><span class="right">' + srcBadge(s.bsSource) + '</span></div>' +
        (s.bucketState.length
          ? '<div class="scroll" style="max-height:220px"><table class="runs"><thead><tr><th>index</th><th>bucket</th><th>state</th><th>migrated</th><th>events</th></tr></thead><tbody>' +
            s.bucketState.map(function (b) {
              return '<tr><td>' + window.BR.esc(b.index) + '</td><td class="id">' + window.BR.esc(b.bucket) + '</td><td>' + window.BR.esc(b.state) + '</td>' +
                '<td>' + (b.migrated ? '<span class="chip ok">GUID</span>' : '<span class="chip warn">legacy</span>') + '</td>' +
                '<td>' + (b.event_count == null ? '<span class="dim">—</span>' : window.BR.esc(b.event_count)) + '</td></tr>';
            }).join("") + '</tbody></table></div>'
          : '<div class="hint">no bucket-state records yet — publish a snapshot or run a migration; the inventory lands in bucket_roller_snapshot</div>') +
        '</section>' +
        '<section class="panel stats" style="animation-delay:.25s"><div class="ph"><h2>Host</h2><span class="sub">' + window.BR.esc(s.guardLabel) + '</span></div>' +
        '<div class="kv"><span class="k">disk free</span><span class="v">' + window.BR.esc(s.host.disk) + '</span></div>' +
        '<div class="kv"><span class="k">splunk_home</span><span class="v">' + window.BR.esc(s.host.home) + '</span></div>' +
        '<div class="kv"><span class="k">guard</span><span class="v">' + window.BR.esc(s.guard) + '</span></div></section>' +
        '</div></div>' +
        '<div class="foot" style="position:fixed;left:48px;bottom:14px;z-index:10">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · every bucket_roller:cli event lands here — refusals included</div>';
    },
    init: function (root, s) {
      var con = root.querySelector("#console");
      var reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
      var filter = "all";
      // v3.0.0 perf pass (c): INCREMENTAL console - the pool is newest-first,
      // so fresh lines always arrive at the head; insert only those and trim
      // the tail. The 3 s flush no longer rebuilds the whole console.
      var rendered = [];
      function key(it) { return it.t + "|" + it.level + "|" + it.runid + "|" + it.msg; }
      function show(lv) {
        return (filter === "all" || filter === lv || (filter === "err" && lv === "err")) ? "" : "none";
      }
      function makeLine(it, stagger) {
        var d = document.createElement("div"); d.className = "line"; d.dataset.lv = it.level;
        if (reduced || !stagger) { d.style.animation = "none"; d.style.opacity = 1; }
        else d.style.animationDelay = stagger;
        d.innerHTML = '<span class="t">' + window.BR.esc(it.t) + '</span>  <span class="lv ' + it.level + '">' + window.BR.esc(it.level.toUpperCase()) + '</span>  <span class="r">' + window.BR.esc(it.runid) + '</span>  ' + window.BR.esc(it.msg);
        d.style.display = show(it.level);
        return d;
      }
      function fill(items, first) {
        var sc = con.parentElement;
        var st = sc ? sc.scrollTop : 0;
        if (first) {
          con.innerHTML = "";
          rendered = [];
          items.forEach(function (it, i) {
            con.appendChild(makeLine(it, (i * 0.05).toFixed(2) + "s"));
            rendered.push(key(it));
          });
        } else {
          var head = 0;
          while (head < items.length && head < rendered.length && key(items[head]) === rendered[head]) head++;
          for (var i = items.length - 1; i >= head; i--) con.insertBefore(makeLine(items[i], false), con.firstChild);
          while (con.children.length > items.length) con.removeChild(con.lastChild);
          rendered = items.slice(0, con.children.length).map(key);
        }
        if (sc) sc.scrollTop = st;
      }
      fill(s.pool, true);
      var timer = setInterval(function () {
        if (document.hidden) return; // (b) no polling into a hidden tab
        D.api(true).then(function (d2) {
          var m2 = map(d2);
          s.pool = m2.pool; s.stats = m2.stats;
          fill(s.pool, false);
        }).catch(function () { /* keep last good tail; error panel is for initial load */ });
      }, 3000);
      root._brTimer = timer;
      root.querySelectorAll(".frow .pill").forEach(function (p) {
        p.addEventListener("click", function () {
          root.querySelectorAll(".frow .pill").forEach(function (x) { x.classList.remove("on"); });
          p.classList.add("on");
          filter = p.dataset.f;
          con.querySelectorAll(".line").forEach(function (l) {
            l.style.display = (filter === "all" || filter === l.dataset.lv || (filter === "err" && l.dataset.lv === "err")) ? "" : "none";
          });
        });
      });
    },
    teardown: function (root) { if (root._brTimer) clearInterval(root._brTimer); }
  };

  function map(d) {
    var a = d.audit_stats.actions;
    // m5 (v2.9.4): the handler distinguishes a missing log (first run not yet
    // logged) from an unreadable one (permissions); surface it honestly.
    var ls = d.log || { state: "unknown", lines: 0 };
    var logState = ls.state === "ok" ? "ok · " + ls.lines + " lines (tail-bounded read)"
      : ls.state === "missing" ? "missing - no run logged yet"
      : ls.state === "unreadable" ? "unreadable - check file permissions"
      : ls.state;
    return {
      logState: logState,
      pool: d.audit,
      eventAudit: d.event_audit || [],   // v3.0.4 per-index PRE/POST records
      source: d.read_source || "local-cache",                 // v3.0.6 audit-stream source
      bucketState: d.bucket_state || [],                      // v3.0.6 per-bucket inventory
      bsSource: (d.sources && d.sources.bucket_state) || "local-cache",
      stats: { lines: d.audit_stats.lines, warn: d.audit_stats.warn, error: d.audit_stats.error,
        actions: "run_start " + a.run_start + " · run_end " + a.run_end + " · rolled " + a.rolled,
        lastFlush: d.audit_stats.last_flush },
      guardLabel: d.guard.mode === "clustered" ? "clustered" : d.guard.mode === "standalone" ? "standalone + guard" : "guard unknown",
      guard: d.guard.mode + " — " + d.guard.detail,
      host: { disk: d.host.disk.pct + "% · " + d.host.disk.tb + " TB", home: d.host.splunk_home }
    };
  }
})();
