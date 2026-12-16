/* calaguard · bucket roller — screen: run history.
   Ported from /tmp/opencode/sbr-concepts/history.html. v2.9.1: runs grouped
   from the local log by the pure parser (br_logparse.group_runs); the spark
   lines are drawn from real per-run bucket counts; NO mock fallback. */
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
  window.BRScreens.history = {
    title: "calaguard · bucket roller — run history",
    load: function () { return D.api().then(map); },
    env: function (s) { return s.runs.length + " runs · " + s.failed + " failed"; },
    render: function (s) {
      return '<section class="panel" style="animation-delay:.05s"><div class="ph"><h2>Run cadence &amp; actions</h2><span class="sub">buckets per run · last 30 d</span><span class="right">' + window.BR.esc(s.median) + '</span></div>' +
        '<svg id="spark" viewBox="0 0 1200 120" preserveAspectRatio="none" aria-hidden="true">' +
        '<path class="ln" d="' + s.sparkLn + '"/><path class="ln2" d="' + s.sparkLn2 + '"/></svg>' +
        '<div class="legend"><span><i></i>buckets per run (newest → oldest)</span><span><i class="b"></i>cumulative run count</span></div></section>' +
        '<section class="panel" style="animation-delay:.15s;flex:1"><div class="ph"><h2>Runs</h2><span class="sub">newest first</span><span class="right">' + srcBadge(s.source) + '</span></div>' +
        '<div class="frow"><button class="pill on" data-f="all">all</button><button class="pill" data-f="ok">ok</button><button class="pill" data-f="warn">warn</button>' +
        '<span class="sp">30-day window · run ids group the log window</span></div>' +
        '<div class="scroll"><table class="runs"><thead><tr><th>time</th><th>run_id</th><th>duration</th><th>buckets</th><th>index</th><th>skipped (run_end)</th><th>mode · status</th><th>events (pre → post)</th></tr></thead><tbody id="tbody"></tbody></table></div>' +
        '<div class="hint">skipped_indexes=&lt;index&gt;:&lt;reason&gt; token from run_end · zero-legacy picks report nothing_to_migrate · pre-v2.7.1 events show (not recorded) · events column: v3.0.4 PRE/POST audit, Δ 0 = pass, mismatch flagged, unavailable grey · v3.1.3 BACKFILLED = settled per-dir verification verdicts joined per run (registry + verify_verdict records), not the run_end token — legacy-scope buckets are counted, never summed · TEST rows are synthetic rehearsals — nothing real was touched · DRY RUN rows are previews — NOTHING changed; REAL rows show the actual renamed count (or the refusal/error in the audit stream)</div></section>' +
        /* v3.0.9 browser-E2E F3: the footer was position:fixed over the scroll
           container and collided with table rows; it flows normally now (the
           .wrap flex column places it under the Runs panel). */
        '<div class="foot">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · runs grouped by run_id · 30-day window</div>';
    },
    init: function (root, s) {
      var tb = root.querySelector("#tbody");
      // v3.1.0 §6.2: every run row links to its Management Record; §6.9: the
      // table rebuilds on the 10 s poll when the evidence changes (the active
      // filter survives via closure).
      var activeFilter = "all";
      function applyFilter() {
        tb.querySelectorAll("tr").forEach(function (tr) {
          tr.style.display = (activeFilter === "all" || tr.dataset.lv === activeFilter) ? "" : "none";
        });
      }
      function fillRuns() {
        tb.innerHTML = "";
        s.runs.forEach(function (r) {
          var tr = document.createElement("tr"); tr.dataset.lv = r[5];
          var sk = r[6] && r[6] !== "none" ? r[6] : null;
          // v3.0.4 UX-honesty: DRY RUN vs REAL badge + the REAL run's actual
          // outcome (renamed=N). A dry preview reads "nothing changed", never
          // like a completed migration. v3.1.1 #1: TEST (synthetic rehearsal)
          // is its own label - a rehearsal is never a guessed REAL.
          var modeBadge = r[8] === "test"
            ? '<span class="chip">TEST</span> '
            : r[8] === "dry"
              ? '<span class="chip">DRY RUN</span> '
              : '<span class="chip">REAL</span> ';
          var outcomeTxt = r[8] === "test"
            ? ' <span class="dim">rehearsal — synthetic only</span>'
            : r[8] === "dry"
              ? ' <span class="dim">preview — nothing changed</span>'
              : (r[9] != null ? " renamed " + r[9] : "");
          // v3.0.4 event-count audit cell: chip + before → after (Δ). delta ==
          // null renders "count unavailable" - NEVER a fabricated 0.
          // v3.0.9 browser-E2E F4: an uncounted run (no audit record, e.g.
          // pre-v2.7.1) renders "(not recorded)" to match the footnote legend;
          // "—" stays reserved for genuinely N/A cells (e.g. skipped=none).
          // v3.1.3: the settled-verification BACKFILL cell takes precedence
          // when the run has registered buckets with honest per-dir verdicts
          // (the run_end token can never prove POST counts - replication had
          // not settled when the run ended).
          var bf = backfillCell(s, r);
          var ea = bf ? null : r[7];
          var eaChip = !ea ? "" : ea.verdict === "pass" ? "ok" : ea.verdict === "mismatch" ? "err" : "warn";
          var eaTxt = bf ? bf
            : !ea ? '<span class="dim">(not recorded)</span>'
            : ea.delta == null ? "count unavailable"
            : window.BR.esc(ea.before + " → " + ea.after + " (Δ " + ea.delta + ")");
          // v3.1.0 §6.2: the run_id cell links to the Management Record.
          var ridCell = r[1] && r[1] !== "-"
            ? '<a class="id rec-link" href="#/record/' + encodeURIComponent(r[1]) + '" title="open the management record">' + window.BR.esc(r[1]) + ' ↗</a>'
            : '<span class="id">' + window.BR.esc(r[1]) + '</span>';
          tr.innerHTML = '<td>' + window.BR.esc(r[0]) + '</td><td>' + ridCell + '</td><td>' + window.BR.esc(r[2]) + '</td><td>' + r[3] + '</td><td>' + window.BR.esc(r[4]) + '</td>' +
            '<td class="' + (sk ? "" : "dim") + '">' + window.BR.esc(sk || "—") + '</td>' +
            '<td>' + modeBadge + '<span class="chip ' + r[5] + '">' + window.BR.esc(r[5].toUpperCase()) + '</span>' + outcomeTxt + '</td>' +
            '<td>' + (ea ? '<span class="chip ' + eaChip + '">' + window.BR.esc(ea.verdict.toUpperCase()) + '</span> ' : '') + eaTxt + '</td>';
          tb.appendChild(tr);
        });
        applyFilter();
      }
      fillRuns();
      root.querySelectorAll(".frow .pill").forEach(function (p) {
        p.addEventListener("click", function () {
          root.querySelectorAll(".frow .pill").forEach(function (x) { x.classList.remove("on"); });
          p.classList.add("on");
          activeFilter = p.dataset.f;
          applyFilter();
        });
      });
      var sig = "";
      window.BRShell.poll(10000, function () {
        return D.api(true).then(function (d2) {
          var s2 = map(d2);
          // v3.1.3: the backfill summaries ride the signature too - verdicts
          // settle AFTER the run rows stop changing, and the events column
          // must refresh when they do.
          var next = JSON.stringify([s2.runs, s2.runVerify]);
          if (next !== sig) {
            sig = next;
            s.runs = s2.runs; s.source = s2.source; s.median = s2.median;
            s.runVerify = s2.runVerify;
            s.sparkLn = s2.sparkLn; s.sparkLn2 = s2.sparkLn2;
            fillRuns();
          }
          return d2;
        });
      });
      sig = JSON.stringify([s.runs, s.runVerify]);
    },
    teardown: function () { window.BRShell.stopPoll(); }
  };

  // v3.1.3 RUN-HISTORY BACKFILL cell: the run_verify payload (br_api joins the
  // §3.1 registry with the SETTLED verify_verdict/verify_count records) gives
  // an honest per-run summary the run_end token can never carry. Renders:
  //   >=1 honest per-dir verdict -> "N buckets · Δ<total>" + BACKFILLED marker
  //     (distinguishing it from the run-end token; mismatched buckets flip the
  //     chip and get named - never hidden inside a sum);
  //   ALL legacy-scope / never-measured -> honest "count unavailable" with the
  //     breakdown - NEVER a fabricated 0 (legacy-scope buckets are counted,
  //     never summed: their delta is a scope artifact, not data loss);
  //   TEST rows keep "(not recorded)" by design (synthetic rehearsals).
  // Returns null when the legacy run-end path should render instead.
  function backfillCell(s, r) {
    if (r[8] === "test") return null;
    var vs = s.runVerify ? s.runVerify[r[1]] : null;
    if (!vs || !vs.registered) return null;
    var bfChip = '<span class="chip" title="joined from the verification registry + settled per-dir verdict records - not the run_end token">BACKFILLED</span>';
    if (vs.measured >= 1) {
      var body = vs.measured + " buckets" +
        (vs.delta_sum != null ? " · Δ" + vs.delta_sum : "") +
        (vs.mismatched > 0 ? ' · <span class="badv">' + vs.mismatched + " mismatch</span>" : "");
      return '<span class="chip ' + (vs.mismatched > 0 ? "err" : "ok") + '">' +
        (vs.mismatched > 0 ? "MISMATCH" : "VERIFIED") + "</span> " + body + " " + bfChip;
    }
    // measured == 0: a REAL run-end token still renders when it measured
    // something (index-range evidence is honest too); only the placeholder
    // texts are replaced by the more descriptive honest state.
    if (r[7] && r[7].delta != null) return null;
    var parts = [];
    if (vs.legacy_pending) parts.push(vs.legacy_pending + " legacy scope");
    if (vs.not_measured) parts.push(vs.not_measured + " not yet measured");
    return '<span class="dim">count unavailable' +
      (parts.length ? " · " + parts.join(" · ") : "") + "</span>";
  }

  // v3.0.4: per-run aggregate of the event-count audit records (joined by
  // run_id). Null numbers stay null (unavailable != 0); worst verdict wins.
  function eventAgg(records, r) {
    if (!records || !records.length || !r.run_id) return null;
    var recs = records.filter(function (e) { return e.run_id === r.run_id; });
    if (!recs.length) return null;
    var worst = "pass", vb = 0, va = 0, ok = true;
    recs.forEach(function (e) {
      if (e.verdict === "mismatch") worst = "mismatch";
      else if (e.verdict !== "pass" && worst === "pass") worst = "unavailable";
      if (e.events_before == null || e.events_after == null || e.delta == null) ok = false;
      else { vb += Number(e.events_before); va += Number(e.events_after); }
    });
    if (!ok) return { verdict: "unavailable", before: null, after: null, delta: null };
    return { verdict: worst, before: vb, after: va, delta: va - vb };
  }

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
      runs: runs.map(function (r) { return [r.time, r.run_id, r.duration_str, r.buckets, (r.indexes || []).join(" ") || "-", r.status, r.skipped, eventAgg(d.event_audit, r), r.mode, r.renamed]; }),
      // v3.1.3 backfill: per-run settled-verification summaries (run_id keyed)
      runVerify: d.run_verify || {},
      failed: failed,
      source: d.read_source || "local-cache",
      median: (med != null ? "median " + Math.floor(med / 60) + " m " + ("0" + (med % 60)).slice(-2) + " s · " : "") + "oldest " + oldest,
      sparkLn: ln, sparkLn2: ln2
    };
  }
})();
