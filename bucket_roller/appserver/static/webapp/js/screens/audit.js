/* calaguard · bucket roller — screen: audit.
   Ported from /tmp/opencode/sbr-concepts/audit.html: live-tail console with
   level filter pills, stream stats, host panel. Mock data here (v2.9.0);
   v2.9.x state() comes from the REST layer (log tail) and the console
   refetches on the 3 s flush cadence. */
(function () {
  "use strict";
  var esc = function (s) { return window.BR.esc(s); };

  var MOCK = {
    pool: [
      ["08:31:42", "ok", "br_20261210_083102_c91e", "run completed — 2 buckets rolled from _internal"],
      ["08:31:07", "info", "br_20261210_083102_c91e", "bucket 1734618000_…_42 verified in colddb/ (checksum)"],
      ["08:30:55", "info", "br_20261210_083102_c91e", "rolling bucket 1734618000_1734621540_42 · 5.9 GB"],
      ["08:12:55", "info", "br_20261210_081255_b7a3", "candidate scan — 41 legacy in _internal"],
      ["07:58:10", "warn", "—", "standalone instance detected — guard active"],
      ["07:58:10", "ok", "—", "override accepted: --i-know-standalone"],
      ["07:44:31", "ok", "br_20261210_074431_d2f8", "run completed — 1 bucket rolled from main"],
      ["06:59:44", "info", "br_20261210_065944_e5c1", "run started — index _internal, cadence normal"],
      ["06:12:03", "warn", "br_20261209_221208_a19d", "slow roll — 41% above median duration, continuing"],
      ["05:47:18", "ok", "br_20261209_214731_f04b", "run completed — 3 buckets rolled from main"]],
    append: [
      ["08:34:10", "info", "br_20261210_083410_g12d", "run started — index _internal, cadence normal"],
      ["08:36:44", "ok", "br_20261210_083644_h38e", "run completed — 1 bucket rolled from _internal"],
      ["08:39:02", "info", "br_20261210_083902_j57c", "candidate scan — 28 legacy in main"]],
    stats: { lines: 148, warn: 6, error: 0, actions: "run_start 24 · run_end 24 · rolled 61", operator: "code — resolved from run_start", lastFlush: "08:31:42", retention: "90 d · rotated" },
    host: { disk: "62% · 1.1 TB", guard: "active · override logged", cadence: "normal" }
  };

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.audit = {
    title: "calaguard · bucket roller — audit",
    mount: { sceneOpacity: .45, trailsOpacity: .5 },
    state: function () { return MOCK; },
    env: function () { return "/opt/splunk/var/log/bucket_roller/audit.log"; },
    render: function (s) {
      return '<div class="cols" style="grid-template-columns:1.9fr 1fr">' +
        '<section class="panel" style="animation-delay:.05s"><div class="ph"><h2>Audit stream</h2><span class="sub">live tail · newest first</span><span class="right">flushing every 3 s</span></div>' +
        '<div class="frow"><button class="pill on" data-f="all">all</button><button class="pill" data-f="info">info</button><button class="pill" data-f="warn">warn</button><button class="pill" data-f="err">error</button>' +
        '<span class="sp">levels color-coded · guard refusals logged</span></div>' +
        '<div class="scroll"><div id="console"></div></div></section>' +
        '<div class="col">' +
        '<section class="panel stats" style="animation-delay:.15s"><div class="ph"><h2>Stream stats</h2><span class="sub">today · last 7 d actions</span></div>' +
        '<div class="kv"><span class="k">lines</span><span class="v">' + s.stats.lines + '</span></div>' +
        '<div class="kv"><span class="k">warn</span><span class="v">' + s.stats.warn + '</span></div>' +
        '<div class="kv"><span class="k">error</span><span class="v">' + s.stats.error + '</span></div>' +
        '<div class="kv"><span class="k">actions</span><span class="v">' + esc(s.stats.actions) + '</span></div>' +
        '<div class="kv"><span class="k">operator</span><span class="v">' + esc(s.stats.operator) + '</span></div>' +
        '<div class="kv"><span class="k">last flush</span><span class="v">' + esc(s.stats.lastFlush) + '</span></div>' +
        '<div class="kv"><span class="k">retention</span><span class="v">' + esc(s.stats.retention) + '</span></div>' +
        '<div class="hint" style="margin-top:10px">provenance keys (operator, requested_via, job_id) are additive since v2.2.0 — older events lack them, shown as (no run_start in window)</div></section>' +
        '<section class="panel stats" style="animation-delay:.25s"><div class="ph"><h2>Host</h2><span class="sub">standalone + guard</span></div>' +
        '<div class="kv"><span class="k">disk free</span><span class="v">' + esc(s.host.disk) + '</span></div>' +
        '<div class="kv"><span class="k">guard</span><span class="v">' + esc(s.host.guard) + '</span></div>' +
        '<div class="kv"><span class="k">cadence</span><span class="v">' + esc(s.host.cadence) + '</span></div></section>' +
        '</div></div>' +
        '<div class="foot" style="position:fixed;left:48px;bottom:14px;z-index:10">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · every bucket_roller:cli event lands here — refusals included</div>';
    },
    init: function (root, s) {
      var con = root.querySelector("#console");
      var reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
      function add(it, anim) {
        var d = document.createElement("div"); d.className = "line"; d.dataset.lv = it[1];
        if (!anim || reduced) { d.style.animation = "none"; d.style.opacity = 1; }
        d.innerHTML = '<span class="t">' + esc(it[0]) + '</span>  <span class="lv ' + it[1] + '">' + esc(it[1].toUpperCase()) + '</span>  <span class="r">' + esc(it[2]) + '</span>  ' + esc(it[3]);
        con.prepend(d); while (con.children.length > 40) con.lastChild.remove();
      }
      for (var i = s.pool.length - 1; i >= 0; i--) {
        add(s.pool[i], true);
        con.firstChild.style.animationDelay = ((s.pool.length - 1 - i) * 0.1).toFixed(2) + "s";
      }
      if (!reduced && s.append) {
        var ac = 0;
        var timer = setInterval(function () { add(s.append[ac % s.append.length], true); ac++; }, 3000);
        root._brTimer = timer;
      }
      root.querySelectorAll(".frow .pill").forEach(function (p) {
        p.addEventListener("click", function () {
          root.querySelectorAll(".frow .pill").forEach(function (x) { x.classList.remove("on"); });
          p.classList.add("on");
          var f = p.dataset.f;
          con.querySelectorAll(".line").forEach(function (l) {
            l.style.display = (f === "all" || l.dataset.lv === f || (f === "err" && l.dataset.lv === "err")) ? "" : "none";
          });
        });
      });
    },
    teardown: function (root) { if (root._brTimer) clearInterval(root._brTimer); }
  };
})();
