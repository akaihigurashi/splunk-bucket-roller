/* calaguard · bucket roller — screen: overview (§6.3 redesign, approved
   mockups /tmp/opencode/mockups/overview-v310-{cluster,standalone}.html).
   v3.1.0: the void-swarm art layout is REPLACED by the approved boxed state
   surface - KPI row, per-index table, last runs + recent events, standalone
   guard strip - adapted into the existing webapp architecture (panels/tables/
   chips from app.css + screens.css; the swarm stays as the dimmed backdrop
   like every other ops screen). §6.6: NO primary CTA here - pure state view,
   actions live in nav + migration screen. §6A.6: the restart catch-up card
   stays, at the TOP of the overview, ghost actions only. §6.9: 10 s poll via
   BRShell (hidden-tab pause + "live · updated HH:MM:SS" stamp are shell-
   level), in-place DOM updates when the evidence signature changes.

   HONESTY CONTRACT (user reject of the v3.0.9 overview, 2026-12-12): every
   figure is derived from ONE source family and labeled -
     * legacy/migrated counts + volumes: the live filesystem scan on THIS node
       (d.buckets; var/lib/splunk is index data, not app state) - never an
       index claim;
     * verified/unverified + verdicts: the §3 verification records
       (d.verify, index-only by construction); INDEX UNREACHABLE renders as
       such, never as fabricated zeros;
     * runs/audit/event-audit: d.read_source badge (INDEX vs LOCAL CACHE);
     * missing numbers render "—" / "n/a", never 0-invented (unavailable != 0);
     * the v3.0.9 contradiction family (legacy count vs est.-remaining buckets
       vs volume-%) is GONE: the extrapolated "est. remaining" KPI and the
       volume-% KPI do not ship - they could not be kept consistent by
       construction (avg-duration extrapolation + a 0/0 percentage). */
(function () {
  "use strict";
  var D = window.BRData;

  function num(v) { return Number(v) || 0; }
  function legacyLeft(r) { return num(r.legacy_db) + num(r.legacy_colddb); }

  function chipClass(c) {
    return c === "ok" ? "ok" : c === "warn" ? "warn" : c === "err" ? "err" : "";
  }
  function chipText(c) {
    return c === "ok" ? "OK" : c === "warn" ? "WARN" : c === "err" ? "ERR" : "INFO";
  }

  // color a count only when it is nonzero: red/amber on a ZERO is a false
  // alarm (Brand Book: red = alarm; zero mismatch is not an alarm).
  function bit(n, cls, zeroCls) {
    return '<span class="' + (n > 0 ? cls : (zeroCls || "dim")) + '">' + n + "</span>";
  }

  function srcBadge(src) {
    var idx = src === "index";
    return '<span class="chip ' + (idx ? "ok" : "warn") + '" title="' +
      (idx ? "read from the bucket_roller indexes" : "indexes unreachable - local fallback cache") +
      '">' + (idx ? "INDEX" : "LOCAL CACHE") + "</span>";
  }

  // local YYYY-MM-DD (the log timestamps are server-local wall clock)
  function todayStr() {
    var d = new Date();
    function p(n) { return ("0" + n).slice(-2); }
    return d.getFullYear() + "-" + p(d.getMonth() + 1) + "-" + p(d.getDate());
  }

  // run timestamp: relative from the epoch (start_ts, v3.1.0 additive payload
  // key) when present - honest across browser timezones; otherwise the
  // absolute server-local date+time. NEVER a client-side guess.
  function stampOf(r, nowMs) {
    if (!r) return "no runs in window";
    if (r.start_ts != null) {
      var s = Math.max(0, Math.round((nowMs - r.start_ts * 1000) / 1000));
      if (s < 60) return "just now";
      if (s < 3600) return Math.floor(s / 60) + " min ago";
      if (s < 86400) return Math.floor(s / 3600) + " h ago";
      // older than a day: absolute date+time, NEVER a "today" guess from the
      // log's date string (the run may well be from an earlier day).
      return (r.date ? r.date + " " : "") + (r.time || "--:--");
    }
    var head = r.date === todayStr() ? "today " : (r.date ? r.date + " " : "");
    return head + (r.time || "--:--");
  }

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.overview = {
    title: "calaguard · bucket roller — overview",
    // the swarm stays DATA (one block per real bucket) but dimmed behind the
    // boxed panels, like every other ops screen.
    mount: function (s) {
      return { counts: s.sceneCounts, inflight: s.inflight, sceneOpacity: .5, trailsOpacity: .55 };
    },
    load: function () { return D.api().then(map); },
    env: function (s) { return s.envLabel; },
    render: function (s) {
      var h = "";
      if (s.catchup.show) h += catchupHtml(s.catchup);   // §6A.6 top of Overview
      if (s.mode === "standalone") h += guardStrip();
      h += '<div class="kpis">' +
        '<section class="panel kpi"><div class="n" id="k1n">' + s.k1n + '</div>' +
        '<div class="l">legacy buckets remaining · db/ + colddb/</div>' +
        '<div class="sub mono" id="k1s">' + s.k1s + '</div></section>' +
        '<section class="panel kpi"><div class="n" id="k2n">' + s.k2n + '</div>' +
        '<div class="l">runs recorded · window 30 d</div>' +
        '<div class="sub" id="k2s">' + s.k2s + '</div></section>' +
        '<section class="panel kpi"><div class="n" id="k3n">' + s.k3n + '</div>' +
        '<div class="l" id="k3l">' + s.k3l + '</div>' +
        '<div class="sub" id="k3s">' + s.k3s + '</div></section>' +
        '<section class="panel kpi"><div class="n" id="k4n">' + s.k4n + '</div>' +
        '<div class="l">event audits · PRE → POST</div>' +
        '<div class="sub" id="k4s">' + s.k4s + '</div></section>' +
        '</div>';
      h += '<section class="panel" style="animation-delay:.08s"><div class="ph"><h2>Per-index buckets</h2>' +
        '<span class="sub">' + s.idxSrcLine + '</span></div>' +
        idxTable(s) + '</section>';
      h += '<div class="grid2">' +
        '<section class="panel" style="animation-delay:.16s"><div class="ph"><h2>Last runs</h2>' +
        '<span class="sub">newest first · top 5</span></div>' +
        '<div class="scroll"><table class="runs ovruns"><thead><tr><th>time</th><th>run</th><th>mode · status</th><th>renamed</th><th>events (pre → post)</th></tr></thead>' +
        '<tbody id="ovrunrows">' + runRows(s) + '</tbody></table></div></section>' +
        '<section class="panel" style="animation-delay:.22s"><div class="ph"><h2>Recent events</h2>' +
        '<span class="sub">newest log lines</span><span class="right">' + srcBadge(s.src) + '</span></div>' +
        '<table class="runs ovev"><tbody id="ovevrows">' + eventRows(s) + '</tbody></table></section>' +
        '</div>';
      h += '<div class="foot">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · ' +
        'every figure is derived from this node\u2019s filesystem + the index records \u2014 never fabricated · unavailable \u2260 0</div>';
      return h;
    },
    init: function (root, s) {
      // §6.9: 10 s poll; DOM writes only when the evidence signature moves.
      var sig = sigOf(s);
      window.BRShell.poll(10000, function () {
        return D.api(true).then(function (d2) {
          var s2 = map(d2);
          var next = sigOf(s2);
          if (next !== sig) {
            sig = next;
            for (var k in s2) if (Object.prototype.hasOwnProperty.call(s2, k)) s[k] = s2[k];
            refresh(root, s);
          }
          return d2;
        });
      });
    },
    teardown: function () { window.BRShell.stopPoll(); }
  };

  // ---------------------------------------------------------------- pieces --

  function guardStrip() {
    return '<section class="panel ovband" style="animation-delay:.02s"><span class="ic" aria-hidden="true">⚠</span>' +
      '<p><b>Guard: STANDALONE</b> — REAL migrations refused (no peers to replicate to). ' +
      'Dry runs and test mode unaffected. Evidence chain on the migration screen.</p></section>';
  }

  function idxTable(s) {
    var cols = s.mode === "clustered"
      ? ["index", "legacy left", "migrated", "verified ≥2", "unverified", "volume", "last run", "verdict"]
      : ["index", "legacy left", "migrated", "volume", "last run", "verdict"];
    var span = cols.length;
    var head = "<thead><tr>" + cols.map(function (c) { return "<th>" + c + "</th>"; }).join("") + "</tr></thead>";
    var body;
    if (!s.idxRows.length) {
      body = '<tr><td colspan="' + span + '" class="dim">no data yet — this node holds no legacy or migrated buckets and no runs in the 30 d window</td></tr>';
    } else {
      body = s.idxRows.map(function (r) { return idxRow(s, r); }).join("") +
        '<tr class="ovnote"><td colspan="' + span + '">' + s.idxNote + '</td></tr>';
    }
    return '<div class="scroll"><table class="runs ovidx">' + head + '<tbody id="ovidxrows">' + body + '</tbody></table></div>';
  }

  function idxRow(s, r) {
    var tds = ['<td class="mono">' + window.BR.esc(r.index) + '</td>',
      '<td>' + r.legacyLeft + '</td>',
      '<td>' + r.migrated + '</td>'];
    if (s.mode === "clustered") {
      tds.push('<td>' + r.verified + '</td>', '<td>' + r.unverified + '</td>');
    }
    tds.push('<td class="mono">' + r.gb + ' GB</td>',
      '<td class="' + (r.lastRun ? "" : "dim") + ' mono">' + window.BR.esc(r.lastRun || "—") + '</td>',
      '<td>' + r.verdict + '</td>');
    return "<tr>" + tds.join("") + "</tr>";
  }

  function runRows(s) {
    if (!s.runs.length) {
      return '<tr><td colspan="5" class="dim">no runs in the 30 d window</td></tr>';
    }
    return s.runs.map(function (r) {
      var modeChip = r.mode === "test" ? '<span class="chip">TEST</span>'
        : r.mode === "dry" ? '<span class="chip">DRY</span>' : '<span class="chip">REAL</span>';
      var stChip = '<span class="chip ' + chipClass(r.status) + '">' + chipText(r.status) + '</span>';
      var rid = r.run_id && r.run_id !== "-"
        ? '<a class="id rec-link" href="#/record/' + encodeURIComponent(r.run_id) + '" title="open the management record">' + window.BR.esc(r.run_id.slice(0, 8)) + '… ↗</a>'
        : '<span class="id">' + window.BR.esc(r.run_id || "-") + '</span>';
      return '<tr><td class="mono" title="' + window.BR.esc(r.date || "") + '">' + window.BR.esc(r.time || "--:--") + '</td>' +
        '<td>' + rid + '</td><td>' + modeChip + ' ' + stChip + '</td>' +
        '<td>' + (r.renamed == null ? '<span class="dim" title="dry preview / uncounted: nothing renamed, not measured">—</span>' : r.renamed) + '</td>' +
        '<td>' + eventsCell(r.ea) + '</td></tr>';
    }).join("");
  }

  // v3.0.4 event-count audit cell (same join as run history): no record ->
  // "(not recorded)"; delta null -> "count unavailable"; else PRE → POST (Δ).
  function eventsCell(ea) {
    if (!ea) return '<span class="dim">(not recorded)</span>';
    var cls = ea.verdict === "pass" ? "ok" : ea.verdict === "mismatch" ? "err" : "warn";
    if (ea.delta == null) return '<span class="chip ' + cls + '">' + window.BR.esc(ea.verdict.toUpperCase()) + '</span> count unavailable';
    return '<span class="chip ' + cls + '">' + window.BR.esc(ea.verdict.toUpperCase()) + '</span> ' +
      window.BR.esc(ea.before + " → " + ea.after + " (Δ " + ea.delta + ")");
  }

  function eventRows(s) {
    if (!s.events.length) return '<tr><td colspan="3" class="dim">no log lines in the window</td></tr>';
    return s.events.map(function (e) {
      return '<tr><td class="mono dim">' + window.BR.esc(e.t) + '</td>' +
        '<td><span class="chip ' + chipClass(e.level) + '">' + chipText(e.level) + '</span></td>' +
        '<td title="' + window.BR.esc(e.runid || "") + '">' + window.BR.esc(e.msg) + '</td></tr>';
    }).join("");
  }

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
    return '<section id="catchup">' +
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
      '</section>';
  }

  // in-place refresh for the poll (the boxed screen must not replay its panel
  // entry animation every 10 s; only the evidence-bearing nodes change).
  function refresh(root, s) {
    function setT(id, v) { var el = root.querySelector("#" + id); if (el) el.textContent = v; }
    function setH(id, v) { var el = root.querySelector("#" + id); if (el) el.innerHTML = v; }
    setT("k1n", s.k1n); setH("k1s", s.k1s);
    setT("k2n", s.k2n); setH("k2s", s.k2s);
    setT("k3n", s.k3n); setH("k3l", s.k3l); setH("k3s", s.k3s);
    setT("k4n", s.k4n); setH("k4s", s.k4s);
    setH("ovidxrows", s.idxRows.length
      ? s.idxRows.map(function (r) { return idxRow(s, r); }).join("") + '<tr class="ovnote"><td colspan="' + (s.mode === "clustered" ? 8 : 6) + '">' + s.idxNote + '</td></tr>'
      : '<tr><td colspan="' + (s.mode === "clustered" ? 8 : 6) + '" class="dim">no data yet — this node holds no legacy or migrated buckets and no runs in the 30 d window</td></tr>');
    setH("ovrunrows", runRows(s));
    setH("ovevrows", eventRows(s));
    var cu = root.querySelector("#catchup");
    var html = s.catchup && s.catchup.show ? catchupHtml(s.catchup) : "";
    if (cu) {
      if (html) cu.outerHTML = html;
      else cu.remove();
    } else if (html) {
      root.insertAdjacentHTML("afterbegin", html);
    }
  }

  function sigOf(s) {
    return JSON.stringify([s.k1n, s.k1s, s.k2n, s.k2s, s.k3n, s.k3l, s.k3s, s.k4n, s.k4s,
      s.idxRows, s.runs, s.events, s.catchup]);
  }

  // ------------------------------------------------------------ mapping --

  function map(d) {
    var idx = d.buckets || [];              // live FS scan on THIS node (see header)
    var sum = D.sums(idx);
    var runs = d.runs || [];                // newest first, 30 d window (group_runs)
    var evA = d.event_audit || [];
    var ver = d.verify || {};
    var vrecs = ver.records || [];
    var vsrc = ver.source === "index" ? "index" : "unavailable";
    var mode = d.guard && d.guard.mode === "clustered" ? "clustered"
      : d.guard && d.guard.mode === "standalone" ? "standalone" : "unknown";
    var nowMs = Date.now();

    // per-index joins: verification records + event audits + newest run
    var byVer = {}, byEv = {}, lastRun = {};
    vrecs.forEach(function (r) { (byVer[r.index || ""] = byVer[r.index || ""] || []).push(r); });
    evA.forEach(function (e) { (byEv[e.index || ""] = byEv[e.index || ""] || []).push(e); });
    runs.forEach(function (r) {
      (r.indexes || []).forEach(function (i) { if (!lastRun[i]) lastRun[i] = r; });
    });

    var rows = idx.filter(function (r) { return legacyLeft(r) + num(r.migrated) > 0; })
      .sort(function (a, b) {
        return (legacyLeft(b) - legacyLeft(a)) || (num(b.migrated) - num(a.migrated));
      })
      .map(function (r) {
        var vr = byVer[r.index] || [];
        var verified = 0, unverified = 0;
        if (mode === "clustered") {
          vr.forEach(function (v) {
            if (v.indexers_count != null && v.indexers_count >= 2) verified++;
            else unverified++;
          });
        }
        return {
          index: r.index,
          legacyLeft: legacyLeft(r),
          migrated: num(r.migrated),
          verified: verified,
          unverified: unverified,
          gb: D.gb(num(r.pending_bytes) + num(r.migrated_bytes)),
          lastRun: lastRun[r.index]
            ? lastRun[r.index].time + " (" + (lastRun[r.index].mode === "test" ? "test"
                : lastRun[r.index].mode === "dry" ? "dry" : "REAL") + ")"
            : null,
          verdict: verdictPill(mode, vr, byEv[r.index] || []),
        };
      });

    var k1Break = rows.filter(function (r) { return r.legacyLeft > 0; }).slice(0, 3)
      .map(function (r) { return r.index + ": <b>" + r.legacyLeft + "</b>"; }).join(" · ");
    var failed = runs.filter(function (r) { return r.status === "err"; }).length;
    var last = runs[0] || null;
    var pass = evA.filter(function (e) { return e.verdict === "pass"; }).length;
    var mismatch = evA.filter(function (e) { return e.verdict === "mismatch"; }).length;
    var unavail = evA.length - pass - mismatch;
    var verifiedN = 0, unverifiedN = 0;
    if (mode === "clustered") {
      vrecs.forEach(function (v) {
        if (v.indexers_count != null && v.indexers_count >= 2) verifiedN++;
        else unverifiedN++;
      });
    }

    return {
      mode: mode,
      envLabel: "splunk · " + (mode === "clustered" ? "clustered" : mode === "standalone" ? "standalone + guard" : "guard unknown"),
      src: d.read_source || "local-cache",
      k1n: sum.legacyDb + sum.legacyCold,
      k1s: k1Break || '<span class="dim">no legacy buckets on this node</span>',
      k2n: runs.length,
      k2s: bit(failed, "badv") + ' failed · last ' + (last ? (last.mode === "dry" ? "DRY " : "REAL ") : "") +
        window.BR.esc(stampOf(last, nowMs)) + ' ' + srcBadge(d.read_source),
      k3n: mode === "clustered" ? verifiedN : sum.migrated,
      k3l: mode === "clustered" ? "migrated · verified on ≥2 indexers" : "migrated · GUID-suffixed dirs",
      k3s: mode === "clustered"
        ? 'unverified: ' + bit(unverifiedN, "warnv") + ' · ' +
          (vsrc === "index" ? "proofs: index-sourced records" : '<span class="chip warn">INDEX UNREACHABLE</span> nothing measured yet')
        : 'replication check: <b>' + (mode === "standalone" ? "n/a — standalone" : "n/a — guard unknown") + '</b>',
      k4n: evA.length,
      k4s: bit(pass, "okv") + ' pass · ' + bit(mismatch, "badv") + ' mismatch · ' + bit(unavail, "warnv") + ' unavailable',
      idxRows: rows,
      idxSrcLine: "counts: live filesystem scan on this node · verified/unverified: §3 verification records",
      idxNote: rows.length && mode === "clustered" && vsrc !== "index"
        ? 'the verification indexes are unreachable — verified/unverified columns show what the records say, never fabricated zeros'
        : rows.length
          ? rows.length + " index(es) with legacy or migrated buckets · " +
            Math.max(0, idx.length - rows.length) + " clean (not shown) · counts come from the live filesystem scan, never fabricated · " +
            (mode === "clustered"
              ? "migrated dirs that predate the v3.1.0 verification registry carry no verify record — shown honestly, never back-filled"
              : "standalone has no replication verdict — shown as n/a, never as a fake 100%")
          : "",
      runs: runs.slice(0, 5).map(function (r) {
        return {
          run_id: r.run_id, time: r.time, date: r.date, mode: r.mode, status: r.status,
          renamed: r.renamed, ea: eventAgg(evA, r),
        };
      }),
      events: (d.audit || []).slice(0, 6).map(function (a) {
        return { t: a.t, level: a.level, runid: a.runid, msg: a.msg };
      }),
      // swarm inputs straight from the payload - no decorative field.
      sceneCounts: idx.map(function (r) {
        return { legacy: legacyLeft(r), migrated: num(r.migrated),
                 pendingBytes: num(r.pending_bytes), migratedBytes: num(r.migrated_bytes) };
      }),
      inflight: (d.audit || []).some(function (a) { return /renamed \S+ -> /.test(a.msg); }),
      catchup: catchupData(d),
    };
  }

  // per-index verdict: verification records first (the replication story),
  // event-audit fallback, honest "—" / "n/a" when neither exists.
  function verdictPill(mode, vr, ev) {
    if (vr.length) {
      var anyMismatch = false, allMatch = vr.length > 0;
      vr.forEach(function (v) {
        if (v.verdict === "mismatch") anyMismatch = true;
        if (v.verdict !== "match") allMatch = false;
      });
      if (anyMismatch) return '<span class="chip err">mismatch</span>';
      if (allMatch) return '<span class="chip ok">pass</span>';
      return '<span class="chip warn">pending</span>';
    }
    if (ev.length) {
      var w = ev[0].verdict;   // newest first
      if (w === "pass") return '<span class="chip ok">pass</span>';
      if (w === "mismatch") return '<span class="chip err">mismatch</span>';
      return '<span class="chip warn">unavailable</span>';
    }
    return mode === "clustered" ? '<span class="dim">—</span>' : '<span class="dim">n/a</span>';
  }

  // v3.0.4 per-run aggregate of the event-count audit records (same join as
  // run history): null numbers stay null (unavailable != 0); worst wins.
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
