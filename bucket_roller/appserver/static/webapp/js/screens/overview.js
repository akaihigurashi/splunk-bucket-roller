/* calaguard · bucket roller — screen: overview (void swarm art).
   Ported from /tmp/opencode/sbr-concepts/void.html (THE visual source of
   truth): fixed stat blocks, sector labels, recent-events column, audit
   ticker. Mock data here (v2.9.0); v2.9.x swaps state() to the REST layer.
   Shell deviation (noted in report): the mockup has no nav band - the SPA
   shell keeps #nav on every route for navigation, and screens.css nudges the
   art header below it on this route only. */
(function () {
  "use strict";
  var esc = function (s) { return window.BR.esc(s); };

  var MOCK = {
    legacyDb: 97, runs: 24, failed: 0, pct: 7.2, movedGb: 41.2, totalGb: 573,
    remainingH: "11 h", pendingBuckets: 90,
    labels: [["_internal · 41 buckets", "left:64px;bottom:120px"], ["main · 28 buckets", "left:64px;top:56%"], ["colddb/ · 7 migrated", "right:64px;bottom:120px"]],
    recent: [
      ["08:31:42", "lv-ok", "OK", "br_20261210_083102_c91e", "run_end — outcome=ok; 2 buckets"],
      ["08:31:07", "lv-info", "INFO", "br_20261210_083102_c91e", "bucket_rolled — 1734618000_…_42 → colddb/"],
      ["08:12:55", "lv-info", "INFO", "br_20261210_081255_b7a3", "index_selected — _internal; dry_run=false"],
      ["06:12:03", "lv-warn", "WARN", "br_20261209_221208_a19d", "slow_roll — 41% above median, continuing"]
    ],
    audit: [
      ["08:31:42", "br_20261210_083102_c91e", "run completed — 2 buckets rolled from _internal"],
      ["08:31:07", "br_20261210_083102_c91e", "bucket 1734618000_…_42 verified in colddb/"],
      ["08:12:55", "br_20261210_081255_b7a3", "candidate scan — 41 legacy in _internal"],
      ["07:58:10", "—", "standalone check passed with override"]
    ]
  };

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.overview = {
    title: "calaguard · bucket roller — overview (void swarm)",
    fullBleed: true,
    mount: {},
    state: function () { return MOCK; },
    env: function () { return "splunk · standalone + guard"; },
    render: function (s) {
      return '<header>' +
        '<img src="logos/calaguard-logo-horizontal-on-dark.svg?v=2.9.0" alt="calaguard">' +
        '<span class="lbl">BUCKET ROLLER · OVERVIEW</span></header>' +
        '<div class="st s1"><div class="num" data-count="' + s.legacyDb + '">0</div><div class="cap">legacy buckets on the path · db/</div></div>' +
        '<div class="st s2"><div class="num" data-count="' + s.runs + '">0</div><div class="cap">runs recorded · ' + s.failed + ' failed</div></div>' +
        '<div class="st s3">' +
        '<svg viewBox="0 0 52 52" aria-hidden="true">' +
        '<circle class="ring-track" cx="26" cy="26" r="21" fill="none" stroke-width="4"/>' +
        '<circle class="ring-val" cx="26" cy="26" r="21" fill="none" stroke-width="4" transform="rotate(-90 26 26)"/></svg>' +
        '<div style="text-align:right"><div class="num" data-count="' + s.pct + '" data-dec="1" data-suffix="%">0%</div>' +
        '<div class="cap">volume migrated · ' + s.movedGb + ' of ' + s.totalGb + ' GB</div></div></div>' +
        '<div class="st s4"><div class="num">' + esc(s.remainingH) + '</div><div class="cap">est. remaining · ' + s.pendingBuckets + ' buckets</div></div>' +
        s.labels.map(function (l) { return '<span class="dlab" style="' + l[1] + '">' + esc(l[0]) + '</span>'; }).join("") +
        '<div id="recent"><div class="rh">recent events · last 24 h</div>' +
        s.recent.map(function (e, i) {
          return '<div class="ev" style="animation-delay:' + (0.9 + i * 0.25).toFixed(2) + 's"><span class="t">' + esc(e[0]) + '</span>  ' +
            '<span class="' + e[1] + '">' + esc(e[2]) + '</span>  <span class="r">' + esc(e[3]) + '</span>  ' + esc(e[4]) + '</div>';
        }).join("") + '</div>' +
        '<div id="audit"></div>';
    },
    init: function (root, s) {
      CalScene.countUps(root);
      CalScene.audit(root.querySelector("#audit"), s.audit, 3);
    }
  };
})();
