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
    mount: { push: 34, sceneOpacity: .5, trailsOpacity: .55, travel: { from: 0.4, to: 5.1, dur: 22 } },
    load: function () { return D.api().then(map); },
    env: function (s) { return s.runId ? "run " + s.runId : "no run in window"; },
    render: function (s) {
      var off = (527.8 * (1 - s.pct / 100)).toFixed(1);
      return '<div class="cols" style="grid-template-columns:1.2fr 1fr"><div class="col">' +
        '<section class="panel" style="animation-delay:.05s"><div class="ph"><h2>Migration progress</h2><span class="sub">volume · db/ → colddb/</span></div>' +
        '<div class="gauge"><svg viewBox="0 0 210 210" aria-hidden="true">' +
        '<circle cx="105" cy="105" r="84" fill="none" stroke="rgba(194,179,191,.14)" stroke-width="10"/>' +
        '<circle cx="105" cy="105" r="84" fill="none" stroke="url(#gg)" stroke-width="10" stroke-linecap="round" transform="rotate(-90 105 105)" stroke-dasharray="527.8" stroke-dashoffset="' + off + '" style="animation:gsweep 1.8s cubic-bezier(.25,.8,.3,1) .5s backwards;filter:drop-shadow(0 0 10px rgba(255,138,61,.45))"/>' +
        '<defs><linearGradient id="gg" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#d8232a"/><stop offset="1" stop-color="#ff8a3d"/></linearGradient></defs></svg>' +
        '<div><div class="num" data-count="' + s.pct + '" data-dec="1" data-suffix="%">0%</div>' +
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
    init: function (root) { CalScene.countUps(root); }
  };

  function map(d) {
    // M1 (v2.9.3): server-side candidate policy is the single source; v3.0.0:
    // totals/scene read the FULL bucket scan, candidates table reads "indexes"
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
      flowDb: pending
    };
  }
})();
