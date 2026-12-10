/* calaguard · bucket roller — screen: run history.
   Ported from /tmp/opencode/sbr-concepts/history.html: cadence spark, filter
   pills, runs table with skipped_indexes column. Mock data here (v2.9.0);
   v2.9.x state() comes from the REST layer (runs parsed from the local log). */
(function () {
  "use strict";
  var esc = function (s) { return window.BR.esc(s); };

  var MOCK = {
    runs: [
      ["08:31", "br_20261210_083102_c91e", "3 m 41 s", 2, "_internal", "ok"],
      ["08:12", "br_20261210_081255_b7a3", "1 m 08 s", 1, "_internal", "ok"],
      ["07:44", "br_20261210_074431_d2f8", "4 m 02 s", 1, "main", "ok"],
      ["06:59", "br_20261210_065944_e5c1", "7 m 55 s", 2, "_internal", "ok"],
      ["06:12", "br_20261209_221208_a19d", "5 m 12 s", 1, "main", "warn"],
      ["05:47", "br_20261209_214731_f04b", "3 m 58 s", 3, "main", "ok"],
      ["22:31", "br_20261209_143102_c77e", "2 m 44 s", 1, "os_linux", "ok"],
      ["21:58", "br_20261209_135844_b2c9", "3 m 21 s", 1, "_internal", "ok"],
      ["21:12", "br_20261209_131207_d88a", "4 m 37 s", 2, "_internal", "ok"],
      ["20:44", "br_20261209_124431_e91f", "6 m 03 s", 1, "summary", "warn"],
      ["19:58", "br_20261209_115802_a4d2", "3 m 12 s", 1, "main", "ok"],
      ["19:12", "br_20261209_111244_b67c", "2 m 58 s", 1, "os_linux", "ok"],
      ["18:44", "br_20261209_104431_c83e", "3 m 49 s", 2, "_internal", "ok"],
      ["17:58", "br_20261209_095807_d19b", "4 m 15 s", 1, "main", "ok"],
      ["17:12", "br_20261209_091244_e54a", "3 m 06 s", 1, "_internal", "ok"],
      ["16:44", "br_20261208_224431_f71c", "5 m 41 s", 2, "main", "warn"],
      ["15:58", "br_20261208_215802_a93d", "3 m 33 s", 1, "_internal", "ok"],
      ["15:12", "br_20261208_211244_b28e", "2 m 49 s", 1, "tsidxcollections", "ok"],
      ["14:44", "br_20261208_204431_c64f", "3 m 57 s", 2, "_internal", "ok"],
      ["13:58", "br_20261208_195807_d90a", "3 m 18 s", 1, "main", "ok"],
      ["13:12", "br_20261208_191244_e35b", "4 m 26 s", 2, "os_linux", "ok"],
      ["12:44", "br_20261207_224431_f82c", "3 m 44 s", 1, "_internal", "ok"],
      ["11:58", "br_20261207_215802_a17d", "3 m 02 s", 1, "summary", "ok"],
      ["11:12", "br_20261207_211244_b93e", "4 m 51 s", 3, "main", "ok"]],
    skipped: { br_20261209_124431_e91f: "summary:nothing_to_migrate", br_20261208_224431_f71c: "main:nothing_to_migrate" },
    median: "median 3 min 42 s · oldest 2026-11-02"
  };

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.history = {
    title: "calaguard · bucket roller — run history",
    mount: { sceneOpacity: .5, trailsOpacity: .55 },
    state: function () { return MOCK; },
    env: function (s) {
      var failed = s.runs.filter(function (r) { return r[5] === "err"; }).length;
      return s.runs.length + " runs · " + failed + " failed";
    },
    render: function (s) {
      return '<section class="panel" style="animation-delay:.05s"><div class="ph"><h2>Run cadence &amp; actions</h2><span class="sub">events by action over time · last 7 d</span><span class="right">' + esc(s.median) + '</span></div>' +
        '<svg id="spark" viewBox="0 0 1200 120" preserveAspectRatio="none" aria-hidden="true">' +
        '<path class="ln" d="M 10,86 C 90,60 150,96 220,74 S 350,40 430,62 S 560,92 640,70 S 770,34 850,58 S 980,88 1060,64 S 1160,42 1190,52"/>' +
        '<path class="ln2" d="M 10,102 C 130,96 250,104 370,98 S 610,92 730,100 S 970,94 1090,99 S 1160,96 1190,98"/></svg>' +
        '<div class="legend"><span><i></i>buckets rolled per run</span><span><i class="b"></i>events by action (run_start · run_end · bucket_rolled)</span></div></section>' +
        '<section class="panel" style="animation-delay:.15s;flex:1"><div class="ph"><h2>Runs</h2><span class="sub">newest first</span></div>' +
        '<div class="frow"><button class="pill on" data-f="all">all</button><button class="pill" data-f="ok">ok</button><button class="pill" data-f="warn">warn</button>' +
        '<span class="sp">30-day window · row links resolve to audit entries</span></div>' +
        '<div class="scroll"><table class="runs"><thead><tr><th>time</th><th>run_id</th><th>duration</th><th>buckets</th><th>index</th><th>skipped (run_end audit)</th><th>status</th></tr></thead><tbody id="tbody"></tbody></table></div>' +
        '<div class="hint">skipped_indexes=&lt;index&gt;:&lt;reason&gt; token from run_end · zero-legacy picks report nothing_to_migrate · pre-v2.7.1 events show (not recorded)</div></section>' +
        '<div class="foot" style="position:fixed;left:48px;bottom:14px;z-index:10">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · runs grouped by run_id · 30-day window</div>';
    },
    init: function (root, s) {
      var tb = root.querySelector("#tbody");
      s.runs.forEach(function (r) {
        var tr = document.createElement("tr"); tr.dataset.lv = r[5];
        var sk = s.skipped[r[1]];
        tr.innerHTML = '<td>' + esc(r[0]) + '</td><td class="id">' + esc(r[1]) + '</td><td>' + esc(r[2]) + '</td><td>' + r[3] + '</td><td>' + esc(r[4]) + '</td>' +
          '<td class="' + (sk ? "" : "dim") + '">' + esc(sk || "—") + '</td>' +
          '<td><span class="chip ' + r[5] + '">' + esc(r[5].toUpperCase()) + '</span></td>';
        tb.appendChild(tr);
      });
      root.querySelectorAll(".frow .pill").forEach(function (p) {
        p.addEventListener("click", function () {
          root.querySelectorAll(".frow .pill").forEach(function (x) { x.classList.remove("on"); });
          p.classList.add("on");
          var f = p.dataset.f;
          tb.querySelectorAll("tr").forEach(function (tr) { tr.style.display = (f === "all" || tr.dataset.lv === f) ? "" : "none"; });
        });
      });
    }
  };
})();
