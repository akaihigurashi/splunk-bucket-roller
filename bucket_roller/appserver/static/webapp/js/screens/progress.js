/* calaguard · bucket roller — screen: in flight (progress).
   Ported from /tmp/opencode/sbr-concepts/progress.html: gauge + verdict kvs,
   pending meter, in-flight bucket, flow. Mock data here (v2.9.0); v2.9.x
   state() comes from the REST layer (bucket stats + active run). */
(function () {
  "use strict";
  var esc = function (s) { return window.BR.esc(s); };

  var MOCK = {
    pct: 7.2, movedGb: 41.2, totalGb: 573, remainGb: 531.8,
    total: 97, migrated: 7, replicated: 7, pending: 90,
    runId: "br_20261210_083102_c91e",
    inflight: { bucket: "1734618000_1734621540_42", size: "5.9 GB", speed: "≈ 27 MB/s", finish: "3 min 42 s · 08:34:44" },
    flowDb: 90, flowColddb: 7
  };

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.progress = {
    title: "calaguard · bucket roller — in flight",
    mount: { push: 34, sceneOpacity: .5, trailsOpacity: .55, travel: { from: 0.4, to: 5.1, dur: 22 } },
    state: function () { return MOCK; },
    env: function (s) { return "run " + s.runId; },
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
        '<div class="kv"><span class="k">verdict (live)</span><span class="v"> (…) IN PROGRESS — complete = migrated AND present on ≥ 1 server</span></div>' +
        '<div class="kv"><span class="k">total / migrated / replicated</span><span class="v">' + s.total + ' · ' + s.migrated + ' · ' + s.replicated + '</span></div>' +
        '<div class="kv"><span class="k">pending</span><span class="v warnv">' + s.pending + ' buckets · ' + s.remainGb + ' GB remaining</span></div>' +
        '<div class="hint" style="margin-top:8px">replication trend reads the 10-min snapshot index (bucket_roller_snapshot · | collect) — expected_peers 1, the standalone honest default</div></div></section>' +
        '<section class="panel" style="animation-delay:.15s"><div class="ph"><h2>Pending volume</h2><span class="sub">remaining in db/</span></div>' +
        '<div class="meter"><i style="width:' + s.pct + '%"></i></div>' +
        '<div class="mlab"><span>0 GB</span><span>' + s.pct + '% moved · ' + s.remainGb + ' GB remain · ' + s.pending + ' buckets</span><span>' + s.totalGb + ' GB</span></div></section>' +
        '</div><div class="col">' +
        '<section class="panel" style="animation-delay:.1s"><div class="ph"><h2>In-flight bucket</h2><span class="sub">one at a time</span></div>' +
        '<div class="kv"><span class="k">bucket</span><span class="v">' + esc(s.inflight.bucket) + '</span></div>' +
        '<div class="kv"><span class="k">size</span><span class="v">' + esc(s.inflight.size) + '</span></div>' +
        '<div class="kv"><span class="k">speed</span><span class="v">' + esc(s.inflight.speed) + '</span></div>' +
        '<div class="kv"><span class="k">est. finish</span><span class="v">' + esc(s.inflight.finish) + '</span></div>' +
        '<div class="kv"><span class="k">run</span><span class="v">' + esc(s.runId) + '</span></div></section>' +
        '<section class="panel" style="animation-delay:.2s"><div class="ph"><h2>Flow</h2><span class="sub">this run · ' + s.flowColddb + ' buckets</span></div>' +
        '<div class="flow"><div><div class="n">' + s.flowDb + '</div><div class="l">db/ legacy</div></div>' +
        '<span class="arrow">──→</span>' +
        '<div><div class="n">' + s.flowColddb + '</div><div class="l">colddb/ migrated</div></div></div>' +
        '<div class="kv" style="margin-top:12px"><span class="k">verify</span><span class="v">checksum per bucket · audit row per roll</span></div></section>' +
        '</div></div>' +
        '<div class="foot">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · dbinspect reports what Splunk sees; numbers update after restart + peer replication</div>';
    },
    init: function (root) { CalScene.countUps(root); }
  };
})();
