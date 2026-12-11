/* calaguard · bucket roller — screen: run history.
   Ported from /tmp/opencode/sbr-concepts/history.html. v2.9.1: runs grouped
   from the local log by the pure parser (br_logparse.group_runs); the spark
   lines are drawn from real per-run bucket counts; NO mock fallback. */
(function () {
  "use strict";
  var D = window.BRData;

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.history = {
    title: "calaguard · bucket roller — run history",
    mount: { sceneOpacity: .5, trailsOpacity: .55 },
    load: function () { return D.api().then(map); },
    env: function (s) { return s.runs.length + " runs · " + s.failed + " failed"; },
    render: function (s) {
      return '<section class="panel" style="animation-delay:.05s"><div class="ph"><h2>Run cadence &amp; actions</h2><span class="sub">buckets per run · last 30 d</span><span class="right">' + window.BR.esc(s.median) + '</span></div>' +
        '<svg id="spark" viewBox="0 0 1200 120" preserveAspectRatio="none" aria-hidden="true">' +
        '<path class="ln" d="' + s.sparkLn + '"/><path class="ln2" d="' + s.sparkLn2 + '"/></svg>' +
        '<div class="legend"><span><i></i>buckets per run (newest → oldest)</span><span><i class="b"></i>cumulative run count</span></div></section>' +
        '<section class="panel" style="animation-delay:.15s;flex:1"><div class="ph"><h2>Runs</h2><span class="sub">newest first</span></div>' +
        '<div class="frow"><button class="pill on" data-f="all">all</button><button class="pill" data-f="ok">ok</button><button class="pill" data-f="warn">warn</button>' +
        '<span class="sp">30-day window · run ids group the log window</span></div>' +
        '<div class="scroll"><table class="runs"><thead><tr><th>time</th><th>run_id</th><th>duration</th><th>buckets</th><th>index</th><th>skipped (run_end)</th><th>status</th></tr></thead><tbody id="tbody"></tbody></table></div>' +
        '<div class="hint">skipped_indexes=&lt;index&gt;:&lt;reason&gt; token from run_end · zero-legacy picks report nothing_to_migrate · pre-v2.7.1 events show (not recorded)</div></section>' +
        '<div class="foot" style="position:fixed;left:48px;bottom:14px;z-index:10">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · runs grouped by run_id · 30-day window</div>';
    },
    init: function (root, s) {
      var tb = root.querySelector("#tbody");
      s.runs.forEach(function (r) {
        var tr = document.createElement("tr"); tr.dataset.lv = r[5];
        var sk = r[6] && r[6] !== "none" ? r[6] : null;
        tr.innerHTML = '<td>' + window.BR.esc(r[0]) + '</td><td class="id">' + window.BR.esc(r[1]) + '</td><td>' + window.BR.esc(r[2]) + '</td><td>' + r[3] + '</td><td>' + window.BR.esc(r[4]) + '</td>' +
          '<td class="' + (sk ? "" : "dim") + '">' + window.BR.esc(sk || "—") + '</td>' +
          '<td><span class="chip ' + r[5] + '">' + window.BR.esc(r[5].toUpperCase()) + '</span></td>';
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

  function map(d) {
    var runs = d.runs; // newest first
    var failed = runs.filter(function (r) { return r.status === "err"; }).length;
    var durs = runs.map(function (r) { return r.duration_s; }).filter(function (x) { return x != null; }).sort(function (a, b) { return a - b; });
    var med = durs.length ? durs[Math.floor(durs.length / 2)] : null;
    var oldest = runs.length ? runs[runs.length - 1].date : "-";
    // spark: x spread newest→oldest, y from buckets per run (ln) + cumulative count (ln2)
    var n = Math.max(runs.length, 2);
    var maxB = Math.max.apply(null, runs.map(function (r) { return r.buckets; }).concat([1]));
    var pt = function (i, v) { return [(10 + i * (1180 / (n - 1))).toFixed(0), (100 - v * 70).toFixed(0)]; };
    var ln = "", ln2 = "";
    runs.forEach(function (r, i) {
      var a = pt(i, r.buckets / maxB); var b = pt(i, (i + 1) / n);
      ln += (i ? " L " : "M ") + a[0] + "," + a[1];
      ln2 += (i ? " L " : "M ") + b[0] + "," + b[1];
    });
    if (!runs.length) ln = "M 10,100 L 1190,100", ln2 = "M 10,110 L 1190,110";
    return {
      runs: runs.map(function (r) { return [r.time, r.run_id, r.duration_str, r.buckets, (r.indexes || []).join(" ") || "-", r.status, r.skipped]; }),
      failed: failed,
      median: (med != null ? "median " + Math.floor(med / 60) + " m " + ("0" + (med % 60)).slice(-2) + " s · " : "") + "oldest " + oldest,
      sparkLn: ln, sparkLn2: ln2
    };
  }
})();
