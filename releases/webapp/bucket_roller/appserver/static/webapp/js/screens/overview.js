/* calaguard · bucket roller — screen: overview (void swarm art).
   Ported from /tmp/opencode/sbr-concepts/void.html (THE visual source of
   truth). v2.9.1: state comes from the app REST endpoint (real numbers);
   NO mock fallback - failures render the shell error panel. */
(function () {
  "use strict";
  var D = window.BRData;

  function chipClass(c) {
    return c === "ok" ? "lv-ok" : c === "warn" ? "lv-warn" : c === "err" ? "lv-warn" : "lv-info";
  }
  function chipText(c) {
    return c === "ok" ? "OK" : c === "warn" ? "WARN" : c === "err" ? "ERR" : "INFO";
  }

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.overview = {
    title: "calaguard · bucket roller — overview (void swarm)",
    fullBleed: true,
    // v3.0.0 B: the swarm is DATA - one block per real legacy/migrated bucket,
    // central scatter only; the ember trail appears only with a run in flight.
    mount: function (s) {
      return { counts: s.sceneCounts, inflight: s.inflight };
    },
    load: function () { return D.api().then(map); },
    env: function (s) { return s.env; },
    render: function (s) {
      // v2.9.2: the mockup's own art header (wordmark + label line) is NOT
      // rendered - the SPA shell's fixed #nav is the single chrome on every
      // route (shell deviation); stacking both showed two wordmarks live.
      return '<div class="st s1"><div class="num" data-count="' + s.legacyDb + '">0</div><div class="cap">legacy buckets on the path · db/</div></div>' +
        '<div class="st s2"><div class="num" data-count="' + s.runs + '">0</div><div class="cap">runs recorded · ' + s.failed + ' failed ' + s.sourceBadge + '</div></div>' +
        '<div class="st s3">' +
        '<svg viewBox="0 0 52 52" aria-hidden="true">' +
        '<circle class="ring-track" cx="26" cy="26" r="21" fill="none" stroke-width="4"/>' +
        '<circle class="ring-val" cx="26" cy="26" r="21" fill="none" stroke-width="4" transform="rotate(-90 26 26)"/></svg>' +
        '<div style="text-align:right"><div class="num" data-count="' + s.pct + '" data-dec="1" data-suffix="%">0%</div>' +
        '<div class="cap">volume migrated · ' + s.movedGb + ' of ' + s.totalGb + ' GB</div></div></div>' +
        '<div class="st s4"><div class="num">' + window.BR.esc(s.remainingH) + '</div><div class="cap">est. remaining · ' + s.pendingBuckets + ' buckets</div></div>' +
        (s.empty ? '<div id="emptymsg">no data yet — queue a run</div>' : "") +
        /* v3.0.9 browser-E2E F2: the per-index chips live in ONE contained
           strip (the mockup scattered them as fixed art annotations; live at
           1280x720 they floated unanchored in dead space). The bottom audit
           ticker is gone: it re-rendered the SAME newest-first audit pool the
           RECENT EVENTS card already shows (literal duplication on screen). */
        '<div id="idxlabs">' + s.labels.map(function (l) { return '<span class="dlab">' + window.BR.esc(l) + '</span>'; }).join("") + '</div>' +
        '<div id="recent"><div class="rh">recent events · last 24 h</div>' +
        s.recent.map(function (e, i) {
          return '<div class="ev" style="animation-delay:' + (0.9 + i * 0.25).toFixed(2) + 's"><span class="t">' + window.BR.esc(e[0]) + '</span>  ' +
            '<span class="' + e[1] + '">' + window.BR.esc(e[2]) + '</span>  <span class="r">' + window.BR.esc(e[3]) + '</span>  ' + window.BR.esc(e[4]) + '</div>';
        }).join("") + '</div>';
    },
    init: function (root, s) {
      CalScene.countUps(root);
    }
  };

  function map(d) {
    var idx = d.buckets || d.indexes; // v3.0.0: totals + scene see EVERY real
                                      // bucket; "indexes" is candidates-only
    var s = D.sums(idx);
    var totalBytes = s.pendingBytes + s.migratedBytes;
    var pct = totalBytes ? (s.migratedBytes * 100 / totalBytes) : 0;
    var durs = d.runs.map(function (r) { return r.duration_s; }).filter(function (x) { return x != null; });
    var avg = durs.length ? durs.reduce(function (a, b) { return a + b; }, 0) / durs.length : 0;
    var top = idx.slice().sort(function (a, b) { return b.legacy_db - a.legacy_db; }).slice(0, 2);
    // v3.0.9 F2: plain chip texts - the contained #idxlabs strip positions them.
    var labels = top.map(function (r) { return r.index + " · " + r.legacy_db + " buckets"; });
    labels.push("colddb/ · " + s.migrated + " migrated");
    return {
      env: "splunk · " + (d.guard.mode === "clustered" ? "clustered" : d.guard.mode === "standalone" ? "standalone + guard" : "guard unknown"),
      legacyDb: s.legacyDb,
      runs: d.runs.length,
      failed: d.runs.filter(function (r) { return r.status === "err"; }).length,
      sourceBadge: d.read_source === "index" ? '<span class="chip ok">INDEX</span>' : '<span class="chip warn">LOCAL CACHE</span>',
      pct: Math.round(pct * 10) / 10,
      movedGb: D.gb(s.migratedBytes),
      totalGb: D.gb(totalBytes),
      remainingH: durs.length ? Math.max(1, Math.round(avg * s.legacyDb / 3600)) + " h" : "-",
      pendingBuckets: s.legacyDb,
      labels: labels,
      // v3.0.0 B: scene inputs straight from the payload - no decorative field.
      sceneCounts: idx.map(function (r) {
        return { legacy: r.legacy_db, migrated: r.migrated,
                 pendingBytes: r.pending_bytes, migratedBytes: r.migrated_bytes };
      }),
      inflight: d.audit.some(function (a) { return /renamed \S+ -> /.test(a.msg); }),
      empty: (s.legacyDb + s.migrated) === 0,
      recent: d.audit.slice(0, 4).map(function (a) { return [a.t, chipClass(a.level), chipText(a.level), a.runid, a.msg]; })
    };
  }
})();
