/* calaguard · bucket roller — screen: in flight (progress).
   Ported from /tmp/opencode/sbr-concepts/progress.html. v2.9.1: totals from
   the filesystem scan, in-flight bucket from the log tail (honest empty state
   when no run is rolling); NO mock fallback. */
(function () {
  "use strict";
  var D = window.BRData;

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.progress = {
    title: "calaguard · bucket roller — in flight",
    load: function () { return D.api().then(map); },
    env: function (s) { return s.runId ? "run " + s.runId : "no run in window"; },
    render: function (s) {
      var off = (527.8 * (1 - s.pct / 100)).toFixed(1);
      return stepperHtml(s.lifecycle) +
        '<div class="cols" style="grid-template-columns:1.2fr 1fr"><div class="col">' +
        '<section class="panel" style="animation-delay:.05s"><div class="ph"><h2>Migration progress</h2><span class="sub">volume · db/ → colddb/</span></div>' +
        '<div class="gauge"><svg viewBox="0 0 210 210" aria-hidden="true">' +
        '<circle cx="105" cy="105" r="84" fill="none" stroke="rgba(194,179,191,.14)" stroke-width="10"/>' +
        '<circle cx="105" cy="105" r="84" fill="none" stroke="url(#gg)" stroke-width="10" stroke-linecap="round" transform="rotate(-90 105 105)" stroke-dasharray="527.8" stroke-dashoffset="' + off + '" style="animation:gsweep 1.8s cubic-bezier(.25,.8,.3,1) .5s backwards;filter:drop-shadow(0 0 10px rgba(255,138,61,.45))"/>' +
        '<defs><linearGradient id="gg" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#d8232a"/><stop offset="1" stop-color="#ff8a3d"/></linearGradient></defs></svg>' +
        // v3.1.2: the scene engine (and its KPI count-up animation) is GONE -
        // the gauge number renders its FINAL value directly (no "0%" placeholder
        // ever shown; the poll below keeps it current in place).
        '<div><div class="num">' + Number(s.pct).toLocaleString("en-US", { minimumFractionDigits: 1, maximumFractionDigits: 1 }) + '%</div>' +
        '<div class="cap">of volume migrated</div>' +
        '<div class="sub">' + s.movedGb + ' GB of ' + s.totalGb + ' GB crossed over.<br>' + s.migrated + ' of ' + s.total + ' legacy buckets verified in colddb/.</div></div></div>' +
        '<style>@keyframes gsweep{from{stroke-dashoffset:527.8}to{stroke-dashoffset:' + off + '}}</style>' +
        '<div style="margin-top:18px">' +
        // m6 (v2.9.4) copy honesty: these counts come from the FILESYSTEM scan
        // (GUID suffix in colddb/), not from any replication query - the old
        // copy claimed "present on >= 1 server" / a snapshot-index source the
        // webapp never reads. Replicated == migrated by construction, so the
        // redundant third column is gone rather than implied-verified.
        '<div class="kv"><span class="k">verdict</span><span class="v">filesystem scan — complete once GUID-suffixed in colddb/</span></div>' +
        '<div class="kv"><span class="k">total / migrated</span><span class="v">' + s.total + ' · ' + s.migrated + '</span></div>' +
        '<div class="kv"><span class="k">pending</span><span class="v warnv">' + s.pending + ' buckets · ' + s.remainGb + ' GB remaining</span></div>' +
        '<div class="hint" style="margin-top:8px">counts are the db/ vs colddb/ filesystem scan; peer replication is NOT queried from the webapp — expected_peers 1, the standalone honest default</div></div></section>' +
        '<section class="panel" style="animation-delay:.15s"><div class="ph"><h2>Pending volume</h2><span class="sub">remaining in db/</span></div>' +
        '<div class="meter"><i style="width:' + s.pct + '%"></i></div>' +
        '<div class="mlab"><span>0 GB</span><span>' + s.pct + '% moved · ' + s.remainGb + ' GB remain · ' + s.pending + ' buckets</span><span>' + s.totalGb + ' GB</span></div></section>' +
        '</div><div class="col">' +
        '<section class="panel" style="animation-delay:.1s"><div class="ph"><h2>In-flight bucket</h2><span class="sub">last rename in the log tail</span></div>' +
        '<div class="kv"><span class="k">bucket</span><span class="v">' + window.BR.esc(s.inflight.bucket) + '</span></div>' +
        '<div class="kv"><span class="k">run</span><span class="v">' + window.BR.esc(s.runId || "-") + '</span></div>' +
        '<div class="hint" style="margin-top:8px">the CLI logs one "renamed &lt;b&gt; -&gt; &lt;b&gt;_&lt;guid&gt;" line per bucket (guid_append); size/speed/est-finish were mockup fiction and are gone - the log carries no such fields</div></section>' +
        '<section class="panel" style="animation-delay:.2s"><div class="ph"><h2>Flow</h2><span class="sub">filesystem scan</span></div>' +
        '<div class="flow"><div><div class="n">' + s.flowDb + '</div><div class="l">db/ legacy</div></div>' +
        '<span class="arrow">──→</span>' +
        '<div><div class="n">' + s.migrated + '</div><div class="l">colddb/ migrated</div></div></div>' +
        '<div class="kv" style="margin-top:12px"><span class="k">verify</span><span class="v">checksum per bucket · audit row per roll</span></div></section>' +
        '</div></div>' +
        '<div class="foot">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · dbinspect reports what Splunk sees; numbers update after restart + peer replication</div>';
    },
    init: function (root) {
      // §6.9: 5 s poll - fast state changes during a run. The stepper rebuilds
      // only when its evidence signature changes; the gauge numbers update in
      // place (no sweep re-animation).
      var sig = "";
      window.BRShell.poll(5000, function () {
        return D.api(true).then(function (d2) {
          var s2 = map(d2);
          var next = JSON.stringify(s2.lifecycle);
          if (next !== sig) {
            sig = next;
            var el = root.querySelector("#lifecycle");
            var html = stepperHtml(s2.lifecycle);
            if (el) el.outerHTML = html;
          }
          var nums = root.querySelectorAll(".gauge .num");
          if (nums.length) nums[0].textContent = s2.pct + "%";
          var subs = root.querySelectorAll(".gauge .sub");
          if (subs.length) {
            subs[0].innerHTML = s2.movedGb + " GB of " + s2.totalGb + " GB crossed over.<br>" +
              s2.migrated + " of " + s2.total + " legacy buckets verified in colddb/.";
          }
          return d2;
        });
      });
    },
    teardown: function () { window.BRShell.stopPoll(); }
  };

  // §6A.7 state 4 - the run lifecycle as a visible state machine (never "it
  // just happened"). Steps come from the CLI lifecycle state file / the §6A.2
  // anchor records; the current step is highlighted; the downtime band renders
  // to scale. Honesty note: evidence-rebuilt, never from memory.
  var STEPS = ["queued", "running", "restarting", "recovering", "draining", "verifying", "complete"];
  function stepperHtml(lc) {
    lc = lc || {};
    var tr = lc.transitions || [];
    if (!tr.length && !(lc.anchors || []).length) {
      return '<section class="panel" id="lifecycle" style="animation-delay:.02s"><div class="ph"><h2>Migration lifecycle</h2><span class="sub">restart visibility · §6A</span></div>' +
        '<div class="hint" style="margin:0">no lifecycle recorded yet — the stepper fills from the first non-dry run (queued → running → restarting → recovering → draining → verifying → complete). Dry-run previews never announce a lifecycle.</div></section>';
    }
    // group transitions by run: show the NEWEST run with any transitions.
    var runId = "";
    for (var i = tr.length - 1; i >= 0; i--) { if (tr[i].run_id) { runId = tr[i].run_id; break; } }
    var mine = runId ? tr.filter(function (t) { return t.run_id === runId; }) : tr;
    var byState = {};
    mine.forEach(function (t) {
      if (!byState[t.state] || t.ts > byState[t.state].ts) byState[t.state] = t;
    });
    var cur = lc.current && lc.current.state ? lc.current.state : "";
    var curIdx = STEPS.indexOf(cur);
    // v3.1.1 §4: "aborted" is the honest TERMINAL state for runs that ended
    // early (error / operator refusal / early exit) - the CLI exit trap emits
    // it. It is NOT a step of the sequence: it renders as an extra terminal
    // marker, and steps that never ran stop claiming "awaits".
    var aborted = cur === "aborted";
    var band = lc.downtime;
    function hhmmss(ts) {
      if (ts == null) return "";
      var d = new Date(ts * 1000);
      function p(n) { return ("0" + n).slice(-2); }
      return p(d.getHours()) + ":" + p(d.getMinutes()) + ":" + p(d.getSeconds());
    }
    var stepsHtml = STEPS.map(function (st, i) {
      var t = byState[st];
      var cls = "step";
      if (t) {
        if (i < curIdx || (curIdx < 0 && st === "complete") || aborted) cls += " done";
        else if (i === curIdx) cls += (st === "restarting" && band && band.end_ts == null) ? " down" : " active";
        else cls += " done";
      }
      var detail = t ? hhmmss(t.ts) + (t.detail ? "<br>" + window.BR.esc(t.detail) : "")
                     : (i > curIdx && !aborted ? "awaits" : "");
      return '<div class="' + cls + '"><b>' + (i + 1) + " " + st + '</b><span class="mono">' + detail + '</span></div>';
    }).join("");
    if (aborted) {
      var at = byState["aborted"];
      stepsHtml += '<div class="step down"><b>⏹ aborted</b><span class="mono">' +
        (at ? hhmmss(at.ts) + (at.detail ? "<br>" + window.BR.esc(at.detail) : "")
            : "run ended before a terminal state") + '</span></div>';
    }
    var bandHtml = "";
    if (band && band.begin_ts != null) {
      var label = band.seconds != null
        ? "splunkd down " + (band.seconds >= 60 ? Math.floor(band.seconds / 60) + " m " + ("0" + Math.round(band.seconds % 60)).slice(-2) + " s" : Math.round(band.seconds) + " s")
        : "splunkd down — still down (band open)";
      // to-scale bar: the down interval against the whole recorded window.
      var first = mine.length ? mine[0].ts : band.begin_ts;
      var last = Math.max(band.end_ts || Date.now() / 1000, first + 1);
      var pct = Math.max(2, Math.min(100, Math.round(((band.end_ts || last) - band.begin_ts) * 100 / Math.max(1, last - first))));
      bandHtml = '<div class="downband">⏻ ' + window.BR.esc(label) + " (" + hhmmss(band.begin_ts) +
        (band.end_ts != null ? " → " + hhmmss(band.end_ts) : " → …") + ')' +
        '<div class="bandbar"><i style="width:' + pct + '%"></i></div></div>';
    }
    return '<section class="panel" id="lifecycle" style="animation-delay:.02s"><div class="ph"><h2>Migration lifecycle</h2>' +
      '<span class="sub">run ' + window.BR.esc(runId ? runId.slice(0, 8) : "?") + '</span>' +
      '<span class="right mono">' + (lc.source === "state-file" ? "state file" : lc.source === "index-records" ? "index records (rebuild)" : "-") + '</span></div>' +
      '<div class="tl">' + stepsHtml + '</div>' + bandHtml +
      '<p class="hint" style="margin-top:12px">States are persisted by the CLI (the process that owns the stop window — it survives the splunkd restart) and mirrored into index records (restart_begin / recovery_observed / drain_complete / verify_cycle), so this stepper is rebuilt from evidence after any crash or downtime — not from memory.</p></section>';
  }

  function map(d) {
    // M1 (v2.9.3): server-side candidate policy is the single source; v3.0.0:
    // totals read the FULL bucket scan, candidates table reads "indexes"
    var s = D.sums(d.buckets || d.indexes);
    var total = s.legacyDb + s.legacyCold + s.migrated;
    var pending = s.legacyDb + s.legacyCold;
    var totalBytes = s.pendingBytes + s.migratedBytes;
    var pct = totalBytes ? (s.migratedBytes * 100 / totalBytes) : 0;
    var run = null;
    // M4 (v2.9.3): the old /rolling bucket ... GB/ regex matched NOTHING the
    // CLI writes. The real per-bucket line is guid_append's
    // "renamed <b> -> <b>_<guid>" (bucket-roller:892); newest-first tail scan
    // gives the last renamed bucket honestly (no invented size/speed/est).
    var inflight = { bucket: "(no bucket in flight)" };
    for (var i = 0; i < d.audit.length; i++) {
      var m = d.audit[i].msg.match(/renamed (\S+) -> /);
      if (m) { inflight = { bucket: m[1] }; if (d.audit[i].runid !== "-") run = d.audit[i].runid; break; }
    }
    // run stays null when the renamed line predates run ids: "-" is honest;
    // substituting the newest run id would misattribute an old rename.
    return {
      pct: Math.round(pct * 10) / 10,
      movedGb: D.gb(s.migratedBytes), totalGb: D.gb(totalBytes),
      remainGb: D.gb(s.pendingBytes),
      total: total, migrated: s.migrated,
      pending: pending,
      runId: run,
      inflight: inflight,
      flowDb: pending,
      lifecycle: d.lifecycle || {},   // §6A.7 stepper evidence
    };
  }
})();
