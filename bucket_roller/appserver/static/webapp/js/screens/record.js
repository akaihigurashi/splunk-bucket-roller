/* calaguard · bucket roller — screen: management record (§6.2,
   management-v310.html surface 2). A per-run document mirroring the audit
   chain in 8 sections (guard / selection / rename pairs / pre counts /
   replication proof / post counts+verdicts / delivery confirmation /
   anomalies) + the reproduce-SPL line. INDEX-DERIVED ONLY; sections that
   need the indexes render an honest "unavailable" note when they are down -
   never fake numbers. Print record = the ONE primary CTA (paper mode via
   print CSS); Export CSV / Export JSON are ghosts carrying the same
   index-derived fields. Reached from Run history rows + Proofs rows.
   §6.9: 10 s poll (re-renders when the evidence changes). */
(function () {
  "use strict";
  var D = window.BRData;

  function runIdFromHash() {
    var h = (location.hash || "").replace(/^#\/?/, "");
    return h.indexOf("record/") === 0 ? decodeURIComponent(h.slice("record/".length)) : "";
  }

  function fmtTs(t) {
    if (t == null) return "—";
    var d = new Date(t * 1000);
    function p(n) { return ("0" + n).slice(-2); }
    return d.getFullYear() + "-" + p(d.getMonth() + 1) + "-" + p(d.getDate()) + " " +
      p(d.getHours()) + ":" + p(d.getMinutes()) + ":" + p(d.getSeconds());
  }

  function num(v) {
    return v == null ? '<span class="dim">—</span>' : '<span class="mono">' + window.BR.esc(String(v)) + '</span>';
  }

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.record = {
    title: "calaguard · bucket roller — management record",
    mount: { sceneOpacity: .45, trailsOpacity: .5 },
    load: function () { return D.api().then(map); },
    env: function (s) { return s.run ? "run " + s.run.run_id.slice(0, 8) : "record"; },
    render: function (s) {
      var rid = s.run_id;
      return '<div class="crumb">Run history → <b>Management record</b> · run <span class="mono">' +
        window.BR.esc(rid || "(none)") + '</span> · <a class="chip" href="#/history">← back to history</a></div>' +
        '<div id="rbody">' + docHtml(s) + '</div>' +
        '<div class="ctarow no-print">' +
        '<button class="btn ember" id="prbtn">Print record</button>' +
        '<button class="btn ghost" id="csvbtn">Export CSV</button>' +
        '<button class="btn ghost" id="jsonbtn">Export JSON</button>' +
        '<span class="hint">Print renders this record as a paper document (light, no chrome). Exports carry the same index-derived fields. The record is a projection of the indexes — delete nothing from the app dir and the record survives.</span></div>';
    },
    init: function (root, s) {
      var pb = root.querySelector("#prbtn");
      if (pb) pb.addEventListener("click", function () { window.print(); });
      var cb = root.querySelector("#csvbtn");
      if (cb) cb.addEventListener("click", function () { download(ridCsv(s), "management-record-" + (s.run_id || "run") + ".csv", "text/csv"); });
      var jb = root.querySelector("#jsonbtn");
      if (jb) jb.addEventListener("click", function () { download(JSON.stringify(s.exportObj, null, 2), "management-record-" + (s.run_id || "run") + ".json", "application/json"); });
      // §6.9: 10 s poll; re-render only when the evidence signature changes.
      var sig = "";
      window.BRShell.poll(10000, function () {
        return D.api(true).then(function (d2) {
          var s2 = map(d2);
          var next = JSON.stringify([s2.sections, s2.source, s2.verifySource]);
          if (next !== sig) {
            sig = next;
            copyState(s, s2);
            var body = root.querySelector("#rbody");
            if (body) body.innerHTML = docHtml(s);
          }
          return d2;
        });
      });
      sig = JSON.stringify([s.sections, s.source, s.verifySource]);
    },
    teardown: function () { window.BRShell.stopPoll(); },
  };

  // in-place state copy for the poll refresh (the render closure keeps `s`)
  function copyState(dst, src) {
    ["run", "run_id", "sections", "source", "verifySource", "exportObj",
     "reproduceSpl", "window_str", "guard"].forEach(function (k) { dst[k] = src[k]; });
  }

  function download(text, name, mime) {
    var blob = new Blob([text], { type: mime });
    var url = URL.createObjectURL(blob);
    var a = document.createElement("a");
    a.href = url; a.download = name;
    document.body.appendChild(a);
    a.click();
    setTimeout(function () { URL.revokeObjectURL(url); a.remove(); }, 400);
  }

  function docHtml(s) {
    var r = s.run;
    var meta = '<div class="meta">' +
      '<div><span>Node</span>' + window.BR.esc(s.node) + '</div>' +
      '<div><span>Environment</span>' + window.BR.esc(s.envLabel) + '</div>' +
      '<div><span>Requested via</span>' + window.BR.esc(s.viaLabel) + '</div>' +
      '<div><span>Window</span>' + window.BR.esc(s.window_str) + '</div>' +
      '<div><span>Outcome</span>' + s.outcomeHtml + '</div>' +
      '<div><span>Indexes</span><span class="mono">' + window.BR.esc(s.indexesLabel) + '</span></div>' +
      '</div>';

    var secs = s.sections.map(function (sec, i) {
      return '<div class="numsec"><div class="t">' + (i + 1) + ' · ' + window.BR.esc(sec.title) + '</div>' +
        '<div class="v">' + sec.html + '</div></div>';
    }).join("");

    return '<div class="doc">' +
      '<h3>MANAGEMENT RECORD — bucket migration run</h3>' +
      '<div class="rid mono">run ' + window.BR.esc(s.run_id || "?") + ' · derived exclusively from index records · generated ' + fmtTs(Date.now() / 1000) + '</div>' +
      meta + secs +
      '<div class="spline mono">' + window.BR.esc(s.reproduceSpl) + '</div>' +
      '</div>';
  }

  function ridCsv(s) {
    var lines = ["section,field,value"];
    s.sections.forEach(function (sec, i) {
      (sec.rows || []).forEach(function (row) {
        lines.push([String(i + 1) + " " + sec.title.replace(/,/g, ";"), String(row[0]).replace(/,/g, ";"), String(row[1]).replace(/,/g, ";")].join(","));
      });
    });
    return lines.join("\n");
  }

  function map(d) {
    var rid = runIdFromHash();
    var runs = d.runs || [];
    var run = null;
    for (var i = 0; i < runs.length; i++) { if (runs[i].run_id === rid) { run = runs[i]; break; } }
    var v = d.verify || { records: [], source: "unavailable" };
    var recs = (v.records || []).filter(function (r) { return r.run_id === rid; });
    var idxOk = (d.sources && d.sources.audit_stream) === "index";
    var source = idxOk ? "index" : "local-cache";
    var verifySource = v.source || "unavailable";

    // rename pairs (§3): verify registry rows + snapshot_rename bucket_state
    // rows for this run (dedupe by bucket_new; registry is authoritative).
    var pairs = {}, pairOrder = [];
    recs.forEach(function (r) {
      if (r.bucket_new && !pairs[r.bucket_new]) {
        pairs[r.bucket_new] = { old: r.bucket_old, idx: r.index };
        pairOrder.push(r.bucket_new);
      }
    });
    (d.bucket_state || []).forEach(function (b) {
      if (b.run_id === rid && b.old_name && b.new_name && !pairs[b.new_name]) {
        pairs[b.new_name] = { old: b.old_name, idx: b.index };
        pairOrder.push(b.new_name);
      }
    });

    // §4 pre counts: per-bucket registry PRE + per-index event audit.
    var preSum = 0, preMeasured = 0;
    recs.forEach(function (r) { if (r.pre != null) { preSum += r.pre; preMeasured++; } });
    var ea = (d.event_audit || []).filter(function (e) { return e.run_id === rid; });

    // §5/§6 replication + verdicts.
    var n2 = 0, pendingPl = 0;
    recs.forEach(function (r) {
      if (r.indexers_count != null && r.indexers_count >= 2) n2++;
      else if (r.indexers_count != null) pendingPl++;
    });
    var match = 0, mismatch = 0, pend = 0;
    var mismRows = [];
    recs.forEach(function (r) {
      if (r.verdict === "match") match++;
      else if (r.verdict === "mismatch") { mismatch++; mismRows.push(r); }
      else pend++;
    });

    // §7 delivery: run_end tokens (None = token absent / pre-v3.1.0 run).
    var del = run && run.delivery;

    // §8 anomalies: the run's own WARN/ERROR flags (tracked across the whole
    // run window) + any run-attributable lines IN THE AUDIT TAIL (the tail is
    // bounded and most lines carry no run-id token - older anomalies point at
    // the reproduce-SPL line). Level values here are the console CHIPS
    // (warn/err), not the raw log levels.
    var warns = (d.audit || []).filter(function (a) {
      return a.runid === rid && (a.level === "warn" || a.level === "err");
    });

    var guard = d.guard || { mode: "unknown", detail: "-" };
    var node = (d.host && d.host.splunk_home) || "-";
    var envLabel = "guard " + guard.mode.toUpperCase() + (idxOk ? "" : " · audit stream: local cache");

    var sections = [];
    sections.push({
      title: "Guard", rows: [["verdict (live)", guard.mode], ["evidence", guard.detail]],
      html: 'Verdict <b>' + window.BR.esc(guard.mode.toUpperCase()) + '</b> — evidence chain: ' +
        window.BR.esc(guard.detail) + '. The verdict shown is the LIVE guard state; the run-time verdict ' +
        'rides the audit stream (reproduce-SPL below). REAL runs are refused on a standalone verdict ' +
        'without an audited bypass.',
    });
    sections.push({
      title: "Selection", rows: [["indexes", (run ? run.indexes : []).join(", ")], ["legacy buckets", run ? run.buckets : null]],
      html: run
        ? (run.indexes.length ? window.BR.esc(run.indexes.join(", ")) : "—") + ' · ' + num(run.buckets) +
          ' legacy buckets in scope. System indexes (^_*) are never listed; the selection was made at queue time.'
        : '<span class="dim">no run record for this id in the 30-day window — selection cannot be reconstructed (never fabricated).</span>',
    });
    sections.push({
      title: "Rename pairs",
      rows: pairOrder.map(function (bn) { return [pairs[bn].old || "?", bn + " (" + (pairs[bn].idx || "-") + ")"]; }),
      html: pairOrder.length
        ? '<table class="runs"><thead><tr><th>Old</th><th>New</th><th>Index</th></tr></thead><tbody>' +
          pairOrder.slice(0, 12).map(function (bn) {
            return '<tr><td class="mono">' + window.BR.esc(pairs[bn].old || "?") + '</td>' +
              '<td class="mono">' + window.BR.esc(bn) + '</td>' +
              '<td>' + window.BR.esc(pairs[bn].idx || "-") + '</td></tr>';
          }).join("") + '</tbody></table>' +
          (pairOrder.length > 12 ? '<div class="hint">… ' + (pairOrder.length - 12) + ' more pairs — full list in the CSV/JSON export</div>' : "")
        : '<span class="dim">no rename pairs recorded for this run' + (verifySource !== "index" ? ' (verification index unreachable)' : '') + '.</span>',
    });
    sections.push({
      title: "Pre-rename event counts",
      rows: ea.map(function (e) { return [e.index, "before=" + e.events_before + " after=" + e.events_after + " Δ" + e.delta + " " + e.verdict]; })
        .concat(recs.length ? [["per-bucket PRE total", preMeasured + " measured · " + preSum]] : []),
      html: (preMeasured || ea.length)
        ? 'Per-bucket counts measured <b>before</b> the restart window, session live: ' +
          (preMeasured ? '<b class="mono">' + preSum + '</b> events across ' + preMeasured + ' measured buckets (dbinspect, registered ranges).' : "per-bucket PRE unavailable") +
          (ea.length ? ' Per-index audit: ' + ea.map(function (e) {
            return window.BR.esc(e.index) + " " + (e.events_before == null ? "n/a" : e.events_before) + " → " + (e.events_after == null ? "n/a" : e.events_after) + " (" + window.BR.esc(e.verdict) + ")";
          }).join(" · ") : '')
        : '<span class="dim">no PRE counts recorded for this run (unavailable ≠ 0 — never fabricated).</span>',
    });
    sections.push({
      title: "Replication proof",
      rows: recs.filter(function (r) { return r.indexers_count != null; })
        .map(function (r) { return [r.bucket_new, r.indexers_count + " indexer(s)"]; }),
      html: verifySource !== "index"
        ? '<span class="dim">verification index unreachable — replication cannot be proven from here (honest empty).</span>'
        : recs.length
          ? '<b class="okv">' + n2 + '</b> of ' + recs.length + ' renamed buckets found on <b>≥2 indexers</b>' +
            (pendingPl ? ' · <span class="chip warn">' + pendingPl + ' below threshold / not yet settled</span>' : '') +
            '. Per-peer server lists ride the CLI verification pass; the scheduled stanzas measure the count.'
          : '<span class="dim">no verification targets registered for this run.</span>',
    });
    sections.push({
      title: "Post-replication counts & verdict",
      rows: mismRows.map(function (r) { return [r.bucket_new, "pre " + r.pre + " / post " + r.post + " Δ" + r.delta]; })
        .concat([["match", match], ["mismatch", mismatch], ["pending", pend]]),
      html: recs.length
        ? '<b class="okv">' + match + ' match (Δ0)</b> · ' +
          (mismatch ? '<b class="badv">' + mismatch + ' mismatch</b>' : '0 mismatch') +
          ' · ' + pend + ' pending' +
          (mismRows.length ? '. Mismatch records: ' + mismRows.map(function (r) {
            return '<span class="mono">' + window.BR.esc(r.bucket_new) + '</span> (' + window.BR.esc(r.index || "-") +
              ', pre ' + (r.pre == null ? "?" : r.pre) + ' / post ' + (r.post == null ? "?" : r.post) + ') — flagged for follow-up, this record is exportable.';
          }).join("") : '')
        : '<span class="dim">no verdicts yet — verification runs on schedule (≤5 min), via the CLI, or via “Run verification now” on Proofs.</span>',
    });
    sections.push({
      title: "Delivery confirmation",
      rows: del ? [["claimed (spooled)", del.spooled], ["confirmed landed", del.delivered],
                   ["drained later", del.drained], ["unconfirmed at end", del.unconfirmed]] : [],
      html: del
        ? 'Records claimed this run: <b class="mono">' + (del.spooled == null ? "—" : del.spooled) + '</b> · confirmed landed by read-back: <b class="mono okv">' +
          (del.delivered == null ? "—" : del.delivered) + '</b>' +
          (del.unconfirmed ? ' · <span class="chip warn">' + del.unconfirmed + ' unconfirmed at run end</span>' : '') +
          ' · spooled at run end: <b class="mono">' + (del.spooled == null ? "—" : Math.max(0, (del.spooled || 0) - (del.delivered || 0))) + '</b>. (Counts are verified landings — never rc=0 promises.)'
        : '<span class="dim">no delivery accounting in this run record (pre-v3.1.0 run, or the run_end tokens are outside the parsed window).</span>',
    });
    sections.push({
      title: "Anomalies",
      rows: warns.map(function (a) { return [a.level, a.msg]; }),
      html: (run && (run.warned || run.errored)) || warns.length
        ? (warns.length
            ? ((run && run.errored) ? '<b class="badv">ERROR-grade</b> ' : (run && run.warned) ? '<b class="warnv">WARN</b> ' : '') +
              warns.length + ' run-attributable line(s) in the audit tail: ' +
              warns.slice(0, 6).map(function (a) { return window.BR.esc(a.level.toUpperCase()) + ": " + window.BR.esc(a.msg); }).join(" · ") +
              (warns.length > 6 ? ' …' : '') +
              ((run && (run.warned || run.errored)) ? ' The run record flags warn/error activity — the full stream rides the reproduce-SPL line.' : '')
            : ((run && run.errored) ? '<b class="badv">The run record flags ERROR-grade activity.</b> ' : '<b class="warnv">The run record flags WARN activity.</b> ') +
              'The specific lines carry no run-id token or sit outside the bounded audit tail — the reproduce-SPL below carries the full stream.')
        : '<span class="okv">no WARN/ERROR records for this run in the parsed window.</span>',
    });

    var outcomeHtml = run
      ? '<b class="' + (run.status === "ok" ? "okv" : run.status === "warn" ? "warnv" : "badv") + '">' + window.BR.esc(run.status.toUpperCase()) + '</b>' +
        (run.renamed != null ? ' · renamed=<b class="mono">' + run.renamed + '</b>' : '') +
        (run.skipped && run.skipped !== "none" ? ' · skipped=' + window.BR.esc(run.skipped) : "")
      : '<span class="dim">unknown (no run record)</span>';

    var window_str = run
      ? (run.date || "-") + " " + run.time + (run.duration_s != null ? " → +" + run.duration_str : "")
      : "—";

    return {
      run_id: rid, run: run, sections: sections,
      source: source, verifySource: verifySource,
      node: node, envLabel: envLabel,
      viaLabel: run ? ((run.via || "-") + (run.user ? " · user " + run.user : "") + (run.job_id ? " · job " + run.job_id : "")) : "—",
      window_str: window_str,
      outcomeHtml: outcomeHtml,
      indexesLabel: run ? ((run.indexes || []).join(", ") || "—") : "—",
      reproduceSpl: 'index=bucket_roller "' + rid + '" OR index=bucket_roller_snapshot "' + rid + '" | sort _time',
      exportObj: {
        run_id: rid, run: run, guard: guard, source: source, verify_source: verifySource,
        sections: sections.map(function (s2) { return { title: s2.title, rows: s2.rows }; }),
      },
    };
  }
})();
