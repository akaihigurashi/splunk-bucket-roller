/* calaguard · bucket roller — screen: overview (void swarm art).
   Ported from /tmp/opencode/sbr-concepts/void.html (THE visual source of
   truth). v2.9.1: state comes from the app REST endpoint (real numbers);
   NO mock fallback - failures render the shell error panel.

   v3.1.0 §6A.6 (restart catch-up) + §6.9 (dynamic): the stats refresh on a
   10 s poll WITHOUT re-running the count-up animations (poll updates write
   textContent in place), and when a restart window closed recently (or one
   is in flight) a catch-up card appears: down interval, renamed count,
   records confirmed vs claimed, pending verification, mismatch flag + ghost
   actions. §6.6: overview carries NO primary CTA - pure state surface. */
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
        }).join("") + '</div>' +
        catchupHtml(s.catchup);
    },
    init: function (root, s) {
      CalScene.countUps(root);
      // §6.9: 10 s poll - in-place text updates (no count-up re-animation,
      // no swarm remount); the catch-up card replaces when its evidence changes.
      window.BRShell.poll(10000, function () {
        return D.api(true).then(function (d2) {
          var s2 = map(d2);
          updateStats(root, s2);
          var cu = root.querySelector("#catchup");
          var html = catchupHtml(s2.catchup);
          if (cu) {
            if (html) cu.outerHTML = html;
            else cu.remove();
          } else if (html) {
            root.insertAdjacentHTML("beforeend", html);
          }
          return d2;
        });
      });
    },
    teardown: function () { window.BRShell.stopPoll(); }
  };

  // §6A.6 state 3 - "what happened while you were away". GHOST actions only
  // (§6.6: overview carries no primary CTA). Data = lifecycle + run records +
  // verify records; every number is index/log-derived or an honest "—".
  function catchupHtml(c) {
    if (!c || !c.show) return "";
    var band = c.down_label
      ? '<div class="downband">⏻ splunkd down <b class="mono">' + window.BR.esc(c.down_label) + '</b>' +
        (c.down_range ? ' (' + window.BR.esc(c.down_range) + ')' : '') +
        ' · UI unreachable · spool active the whole time · ' +
        (c.lost_label ? '<span class="okv">' + window.BR.esc(c.lost_label) + '</span>' : '<span class="dim">delivery accounting: see run record</span>') + '</div>'
      : "";
    return '<div id="catchup" class="card">' +
      '<h1>Restart window · run <span class="mono">' + window.BR.esc(c.run_id || "?") + '</span>' +
      (c.state ? ' · <span class="chip ' + (c.in_flight ? "warn" : "ok") + '">' + window.BR.esc(c.state) + '</span>' : "") + '</h1>' +
      band +
      '<div class="kvgrid">' +
      '<div class="c"><b>' + (c.renamed == null ? "—" : c.renamed) + '</b><span>renamed</span></div>' +
      '<div class="c"><b>' + (c.confirmed_label || "—") + '</b><span>records confirmed / claimed</span></div>' +
      '<div class="c"><b class="' + (c.pending_verify ? "warnv" : "") + '">' + (c.pending_verify == null ? "—" : c.pending_verify) + '</b><span>pending verification</span></div>' +
      '<div class="c"><b class="' + (c.mismatch ? "badv" : "") + '">' + (c.mismatch == null ? "—" : c.mismatch) + '</b><span>count mismatch' + (c.mismatch ? " — act" : "") + '</span></div>' +
      '</div>' +
      '<div class="ctarow"><a class="btn ghost" href="#/record/' + encodeURIComponent(c.run_id || "") + '">Open Management Record</a>' +
      '<a class="btn ghost" href="#/proofs">Open Proofs</a>' +
      '<span class="hint">Catch-up reads the index records + the CLI lifecycle state file (it survives the restart); ' +
      'local-cache fallback is labeled if indexes are unreachable. Every timestamp is an audited record, not a guess.</span></div>' +
      '</div>';
  }

  // in-place stat refresh for the poll (the art screen must not re-run its
  // entry animations every 10 s).
  function updateStats(root, s2) {
    function setNum(sel, val, suffix) {
      var el = root.querySelector(sel);
      if (el) el.textContent = val + (suffix || "");
    }
    var nums = root.querySelectorAll(".st .num");
    if (nums.length >= 4) {
      nums[0].textContent = s2.legacyDb;
      nums[1].textContent = s2.runs;
      nums[2].textContent = s2.pct + "%";
      if (nums[3]) nums[3].textContent = s2.remainingH;
    }
    var caps = root.querySelectorAll(".st .cap");
    if (caps.length >= 4) {
      caps[1].innerHTML = "runs recorded · " + s2.failed + " failed " + s2.sourceBadge;
      caps[2].textContent = "volume migrated · " + s2.movedGb + " of " + s2.totalGb + " GB";
      caps[3].textContent = "est. remaining · " + s2.pendingBuckets + " buckets";
    }
    var labs = root.querySelector("#idxlabs");
    if (labs) labs.innerHTML = s2.labels.map(function (l) { return '<span class="dlab">' + window.BR.esc(l) + '</span>'; }).join("");
    var rec = root.querySelector("#recent");
    if (rec) {
      rec.innerHTML = '<div class="rh">recent events · last 24 h</div>' +
        s2.recent.map(function (e) {
          return '<div class="ev" style="animation:none;opacity:1"><span class="t">' + window.BR.esc(e[0]) + '</span>  ' +
            '<span class="' + e[1] + '">' + window.BR.esc(e[2]) + '</span>  <span class="r">' + window.BR.esc(e[3]) + '</span>  ' + window.BR.esc(e[4]) + '</div>';
        }).join("");
    }
  }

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
      recent: d.audit.slice(0, 4).map(function (a) { return [a.t, chipClass(a.level), chipText(a.level), a.runid, a.msg]; }),
      catchup: catchupData(d),
    };
  }

  // §6A.6 catch-up evidence: show when a restart window closed within the last
  // 30 min OR one is in flight. Numbers come from the run record + lifecycle +
  // verify records; missing = "—" (never fabricated).
  var CATCHUP_FRESH_S = 30 * 60;
  function catchupData(d) {
    var lc = d.lifecycle || {};
    var band = lc.downtime;
    var cur = lc.current;
    var show = false;
    if (band) {
      if (band.end_ts == null) show = true;                       // open band
      else if (Date.now() / 1000 - band.end_ts <= CATCHUP_FRESH_S) show = true;
    }
    if (!show && lc.in_flight && cur && cur.state !== "queued") show = true;
    if (!show) return { show: false };

    // the run the window belongs to: lifecycle run_id, else newest REAL run.
    var runId = (cur && cur.run_id) || "";
    var run = null;
    var runs = d.runs || [];
    for (var i = 0; i < runs.length; i++) {
      if (runId && runs[i].run_id === runId) { run = runs[i]; break; }
    }
    if (!run) {
      for (var j = 0; j < runs.length; j++) {
        if (runs[j].mode === "real") { run = runs[j]; break; }
      }
    }
    runId = runId || (run && run.run_id) || "";
    var del = run && run.delivery;
    var vrecs = ((d.verify || {}).records || []).filter(function (r) {
      return runId && r.run_id === runId;
    });
    var pendingV = 0, mismatch = 0;
    vrecs.forEach(function (r) {
      if (r.verdict === "mismatch") mismatch++;
      else if (r.verdict !== "match") pendingV++;
    });
    var down_label = null, down_range = null;
    if (band && band.seconds != null) {
      down_label = band.seconds >= 60
        ? Math.floor(band.seconds / 60) + " m " + ("0" + Math.round(band.seconds % 60)).slice(-2) + " s"
        : Math.round(band.seconds) + " s";
    } else if (band && band.begin_ts != null) {
      down_label = "still down";
    }
    if (band && band.begin_ts != null) {
      down_range = new Date(band.begin_ts * 1000).toTimeString().slice(0, 8) +
        (band.end_ts != null ? " → " + new Date(band.end_ts * 1000).toTimeString().slice(0, 8) : " → …");
    }
    return {
      show: true,
      run_id: runId,
      state: cur && cur.state ? cur.state : null,
      in_flight: !!lc.in_flight,
      down_label: down_label,
      down_range: down_range,
      renamed: run ? run.renamed : null,
      confirmed_label: del && del.delivered != null
        ? del.delivered + (del.spooled != null ? "/" + del.spooled : "")
        : null,
      lost_label: del && del.delivered != null && !del.unconfirmed
        ? (del.unconfirmed === 0 ? "0 records lost — " + del.delivered + "/" + (del.spooled == null ? "?" : del.spooled) + " confirmed landed by read-back" : null)
        : null,
      pending_verify: vrecs.length ? pendingV : null,
      mismatch: vrecs.length ? mismatch : null,
    };
  }
})();
