/* calaguard · bucket roller — screen: proofs (§6.1, management-v310.html
   surface 1). Every row is an INDEX RECORD, not a claim: a bucket counts as
   migrated only when verification found it on >= threshold indexers AND its
   post-replication count equals its pre-rename count. Unmeasured rows stay
   honestly pending - nothing is ever faked. Data: br_api "verify" (registry
   join of bucket_roller verify_target + bucket_roller:verify_* records).
   ONE primary CTA ("Run verification now" -> POST verify_now); exports and
   everything else are ghost/honest text (§6.6). §6.9: 10 s poll + immediate
   re-poll after the CTA and after any restart-recovery. */
(function () {
  "use strict";
  var D = window.BRData;

  // filter state lives in the module closure: it survives the 10 s polls
  // (DOM refresh skips when the data signature is unchanged) and resets only
  // when the route is left (teardown).
  var filt = { run: "", verdict: "all", index: "" };

  function hhmm(t) {
    if (t == null) return "--:--";
    var d = new Date(t * 1000);
    function p(n) { return ("0" + n).slice(-2); }
    return p(d.getHours()) + ":" + p(d.getMinutes());
  }

  function shortId(id) {
    return id ? String(id).slice(0, 8) : "-";
  }

  function srcBadge(source) {
    if (source === "index") {
      return '<span class="chip ok" title="read from the bucket_roller indexes">INDEX</span>';
    }
    return '<span class="chip warn" title="the indexes are unreachable - proofs are index-only by construction; nothing is fabricated while they are down">INDEX UNREACHABLE</span>';
  }

  // v3.1.3 legacy-scope delta suppression (owner: "delta=-1/-3 on pending rows
  // looks like data loss"): a pre-v3.1.2 registration stored the CO-RANGE SUM
  // as pre_count, so the per-dir post minus it is a SCOPE ARTIFACT (br_verify
  // LEGACY_SCOPE_NOTE). Match the note robustly (case-insensitive substring
  // "superseded scope") and render "n/a · legacy scope" instead of any number.
  // Match / mismatch / other-pending rendering is UNCHANGED.
  function isLegacyScope(r) {
    return String((r && r.note) || "").toLowerCase().indexOf("superseded scope") >= 0;
  }

  function verdictPill(r) {
    if (r.verdict === "match") return '<span class="chip ok">match · Δ' + (r.delta == null ? "?" : r.delta) + '</span>';
    if (r.verdict === "mismatch") return '<span class="chip err">MISMATCH · Δ' + (r.delta == null ? "?" : r.delta) + '</span>';
    if (r.verdict === "pending") {
      if (isLegacyScope(r)) {
        return '<span class="chip warn" title="' + window.BR.esc(r.note || "") + '">pending · n/a · legacy scope</span>';
      }
      return '<span class="chip warn">pending</span>';
    }
    return '<span class="chip warn">not yet measured</span>';
  }

  function matches(r) {
    if (filt.run && (r.run_id || "") !== filt.run) return false;
    if (filt.index && (r.index || "") !== filt.index) return false;
    if (filt.verdict === "all") return true;
    if (filt.verdict === "pending") {
      return r.verdict === "pending" || r.verdict == null;
    }
    return r.verdict === filt.verdict;
  }

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.proofs = {
    title: "calaguard · bucket roller — proofs",
    load: function () { return D.api().then(map); },
    env: function (s) { return s.records.length + " proof rows"; },
    render: function (s) {
      var k = s.kpis;
      // v3.1.0 placement leg: on a MEMBER node the placement KPI is the
      // cluster-ACKNOWLEDGMENT aggregate (k/n) - per-indexer replica counts
      // are only measurable on the master node, so "N/total on >=2 indexers"
      // would sit at 0 forever there and misread as failure. Master-mode /
      // unknown-record states keep the original card untouched.
      var kpiPl = k.ackTotal > 0
        ? '<section class="panel kpi"><div class="n ' + (k.acked >= k.ackTotal ? "okv" : "warnv") + '">' +
          k.acked + '<span class="of">/' + k.ackTotal + '</span></div>' +
          '<div class="l">CLUSTER-ACKED (member node)</div>' +
          '<div class="sub">cluster master acknowledged · replica counts are master-side (README)</div></section>'
        : '<section class="panel kpi"><div class="n">' + k.n2 + '<span class="of">/' + k.total + '</span></div>' +
          '<div class="l">buckets on ≥2 indexers</div><div class="sub">threshold measured per bucket · stanza or CLI pass</div></section>';
      return '<div class="hero"><h1>Proofs — replication &amp; count verification</h1>' +
        '<p>Every row below is an index record, not a claim. A bucket counts as migrated only when it is ' +
        'found on at least two indexers <i>and</i> its post-replication event count equals its pre-rename count. ' +
        'Unmeasured rows stay honestly pending until a live window measures them — nothing is ever faked.</p></div>' +
        '<div class="kpis">' +
        kpiPl +
        '<section class="panel kpi"><div class="n okv">' + k.match + '</div>' +
        '<div class="l">count match · Δ0</div><div class="sub">pre = post, per bucket</div></section>' +
        '<section class="panel kpi"><div class="n badv">' + k.mismatch + '</div>' +
        '<div class="l">mismatch — act now</div><div class="sub">row linked to the management record</div></section>' +
        '<section class="panel kpi"><div class="n warnv">' + k.pending + '</div>' +
        '<div class="l">pending verification</div><div class="sub">auto-runs on the next window (≤5 min cron)</div></section>' +
        '</div>' +
        '<section class="panel" style="animation-delay:.1s"><div class="ph"><h2>Per-bucket proofs</h2>' +
        '<span class="sub">source: bucket_roller_snapshot · registry: bucket_roller</span>' +
        '<span class="right">' + srcBadge(s.source) + '</span></div>' +
        '<div class="frow" id="pfilters">' +
        '<select id="frun" aria-label="filter by run"><option value="">all runs</option>' +
        s.runOptions.map(function (o) { return '<option value="' + window.BR.esc(o.id) + '"' + (o.id === filt.run ? ' selected' : '') + '>' + window.BR.esc(o.label) + '</option>'; }).join("") + '</select>' +
        '<span class="pill' + (filt.verdict === "all" ? " on" : "") + '" data-v="all">all</span>' +
        '<span class="pill' + (filt.verdict === "match" ? " on" : "") + '" data-v="match">match</span>' +
        '<span class="pill' + (filt.verdict === "mismatch" ? " on" : "") + '" data-v="mismatch">mismatch</span>' +
        '<span class="pill' + (filt.verdict === "pending" ? " on" : "") + '" data-v="pending">pending</span>' +
        '<select id="fidx" aria-label="filter by index"><option value="">all indexes</option>' +
        s.indexOptions.map(function (o) { return '<option value="' + window.BR.esc(o) + '"' + (o === filt.index ? ' selected' : '') + '>' + window.BR.esc(o) + '</option>'; }).join("") + '</select>' +
        '<span class="sp mono">live poll · 10 s</span></div>' +
        '<div id="pbody">' + (s.source === "index" ? proofsTable(s) : unavailablePanel()) + '</div>' +
        '<div class="ctarow"><button class="btn ember" id="vnow">Run verification now</button>' +
        '<span class="hint" id="vnowmeta">' + window.BR.esc(s.ctaHint) + '</span></div></section>' +
        '<div class="foot">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · proofs are a projection of the indexes — delete nothing and the record survives</div>';
    },
    init: function (root, s) {
      var self = this;
      function wire() {
        root.querySelectorAll("#pfilters .pill").forEach(function (p) {
          p.addEventListener("click", function () {
            filt.verdict = p.dataset.v;
            refreshBody();
          });
        });
        var fr = root.querySelector("#frun"), fi = root.querySelector("#fidx");
        if (fr) fr.addEventListener("change", function () { filt.run = fr.value; refreshBody(); });
        if (fi) fi.addEventListener("change", function () { filt.index = fi.value; refreshBody(); });
        var vb = root.querySelector("#vnow"), vm = root.querySelector("#vnowmeta");
        if (vb) vb.addEventListener("click", function () {
          vb.disabled = true;
          vm.innerHTML = "dispatching the verification stanzas…";
          D.post("verify_now").then(function (j) {
            // honest per-stanza state: refusals defer to the cron backstop.
            var dispatched = (j.dispatched || []).length;
            var refused = (j.refused || []).length;
            vm.innerHTML = "<b>" + window.BR.esc(j.note || "dispatched") + "</b>" +
              (dispatched ? " · " + dispatched + " stanza(s) live" : "") +
              (refused ? " · " + refused + " refused (cron backstop)" : "");
            repoll();   // §6.9: immediate re-poll after "Run verification now"
          }).catch(function (e) {
            if (e.message === "session_expired") return;
            vm.innerHTML = "<b>refused/failed:</b> " + window.BR.esc(e.message || String(e)) +
              " — the ≤5-min cron cycle still runs the full pass";
          }).then(function () { vb.disabled = false; });
        });
      }
      function refreshBody() {
        var body = root.querySelector("#pbody");
        if (body) body.innerHTML = s.source === "index" ? proofsTable(s) : unavailablePanel();
      }
      function repoll() {
        D.api(true).then(function (d2) {
          var s2 = map(d2);
          // mutate the screen state in place; the poll tick keeps using `s`.
          s.records = s2.records; s.kpis = s2.kpis; s.source = s2.source;
          s.runOptions = s2.runOptions; s.indexOptions = s2.indexOptions;
          refreshBody();
          var env = document.querySelector("#nav .env");
          if (env) env.textContent = window.BRScreens.proofs.env(s) + " · " + window.brVersion();
        }).catch(function () { /* BRShell routes the failure (banner/stale) */ });
      }
      wire();
      // §6.9: 10 s poll; the signature check inside keeps DOM churn at zero
      // when nothing changed (no focus theft from the selects).
      var sig = "";
      window.BRShell.poll(10000, function () {
        return D.api(true).then(function (d2) {
          var s2 = map(d2);
          var next = JSON.stringify([s2.records, s2.source]);
          if (next !== sig) {
            sig = next;
            s.records = s2.records; s.kpis = s2.kpis; s.source = s2.source;
            s.runOptions = s2.runOptions; s.indexOptions = s2.indexOptions;
            refreshBody();
          }
          return d2;
        });
      });
      sig = JSON.stringify([s.records, s.source]);
    },
    teardown: function () {
      window.BRShell.stopPoll();
      filt = { run: "", verdict: "all", index: "" };
    },
  };

  function proofsTable(s) {
    if (!s.records.length) {
      // v3.1.0 placement leg: an honest "no cluster detected" note ONLY when
      // the role probe KNOWS standalone (never a guess - unknown/member/master
      // roles keep the pending/targets-yet wording).
      var roleNote = s.nodeRole === "standalone"
        ? '<div class="hint" style="margin:6px 0">no cluster detected on this node — placement proof is N/A here ' +
          '(the counts leg still verifies post-replication event counts). See the README ' +
          '"Placement proof &amp; cluster topology" section.</div>'
        : "";
      return roleNote + '<div class="hint" style="margin:6px 0">no verification targets yet — they register when a REAL run renames buckets (the §3.1 registry), and the scheduled verification pass measures them. A dry run or a clean box honestly shows nothing here.</div>';
    }
    var rows = s.records.filter(matches);
    if (!rows.length) {
      return '<div class="hint" style="margin:6px 0">no rows match the current filter (all runs / ' + window.BR.esc(filt.verdict) + ' / ' + window.BR.esc(filt.index || "all indexes") + ").</div>";
    }
    return '<div class="scroll"><table class="runs proofs"><thead><tr>' +
      '<th>Bucket (old → new)</th><th>Index</th><th>Replicated on</th>' +
      '<th>Pre events</th><th>Post events</th><th>Verdict</th><th>Verified · via</th><th></th>' +
      '</tr></thead><tbody>' +
      rows.map(function (r) {
        var repl;
        if (r.indexers_count == null && r.cluster_ack != null) {
          // v3.1.0 placement leg: MEMBER-mode record - the honest member-side
          // proof is the cluster ACKNOWLEDGMENT (local peer/buckets map); the
          // per-indexer replica count is only measurable on the master node,
          // so indexers_count is null and NO placement-pending is claimed.
          repl = (r.cluster_ack
                ? '<span class="chip ok">CLUSTER-ACKED</span>'
                : '<span class="chip err">NOT ACKED</span>') +
            '<div class="twoof mono">' + (r.search_state ? window.BR.esc(r.search_state) : "—") +
            " · " + (r.status ? window.BR.esc(r.status) : "—") + '</div>' +
            '<div class="dim">member node · replica counts are master-side (README)</div>';
        } else {
          var peers = (r.peers_found || []).map(function (p) {
            return '<span class="peer mono">' + window.BR.esc(p) + '</span>';
          }).join("");
          repl = peers
            ? peers + '<div class="twoof mono">' + r.peers_found.length + ' peer(s) listed</div>'
            : '<span class="dim">per-peer list: CLI pass only</span>';
          if (r.indexers_count != null) {
            repl += '<div class="twoof mono">' + r.indexers_count + ' indexer(s) found · need ≥ ' + (r.threshold == null ? 2 : r.threshold) + '</div>';
          }
        }
        var pre = r.pre == null ? '<span class="dim">—</span>' : '<span class="mono">' + r.pre + '</span>';
        var post = r.post == null ? '<span class="dim">— not yet measured</span>' : '<span class="mono' + (r.verdict === "mismatch" ? " badv" : "") + '">' + r.post + '</span>';
        var ver = r.verified_at != null
          ? '<span class="mono">' + hhmm(r.verified_at) + ' · ' + window.BR.esc(r.via || "-") + '</span>'
          : '<span class="dim mono">queued · next window or UI access</span>';
        var recLink = r.run_id
          ? '<a class="chip" href="#/record/' + encodeURIComponent(r.run_id) + '" title="management record for this run">record ↗</a>'
          : "";
        return '<tr><td class="mono">' + window.BR.esc(r.bucket_old || "?") +
          '<div class="dim">→ ' + window.BR.esc(r.bucket_new || "-") + '</div></td>' +
          '<td>' + window.BR.esc(r.index || "-") + '</td>' +
          '<td>' + repl + '</td><td>' + pre + '</td><td>' + post + '</td>' +
          '<td>' + verdictPill(r) + '</td><td>' + ver + '</td><td>' + recLink + '</td></tr>';
      }).join("") + '</tbody></table></div>' +
      (s.notes && s.notes.length ? '<div class="hint">notes: ' + s.notes.map(window.BR.esc).join(" · ") + '</div>' : "");
  }

  function unavailablePanel() {
    return '<section class="panel warnstrip" style="margin:6px 0"><span class="ic">(!)</span>' +
      '<p><b>The verification indexes are unreachable right now.</b> Proofs are index-only by construction — ' +
      'the filesystem can never prove replication or post-replication counts — so this screen honestly shows ' +
      'nothing until <span class="mono">bucket_roller</span> / <span class="mono">bucket_roller_snapshot</span> ' +
      'answer again. The ≤5-min verification cycle keeps running; nothing is lost.</p></section>';
  }

  function map(d) {
    var v = d.verify || { records: [], source: "unavailable", error: "no verify payload" };
    var recs = v.records || [];
    var k = { total: recs.length, n2: 0, match: 0, mismatch: 0, pending: 0,
              // v3.1.0 placement leg: member-mode aggregate - acked buckets /
              // records carrying a cluster-ack proof (indexers_count null).
              acked: 0, ackTotal: 0 };
    recs.forEach(function (r) {
      if (r.indexers_count != null && r.indexers_count >= 2) k.n2++;
      if (r.cluster_ack != null) { k.ackTotal++; if (r.cluster_ack) k.acked++; }
      if (r.verdict === "match") k.match++;
      else if (r.verdict === "mismatch") k.mismatch++;
      else k.pending++;   // pending + not-yet-measured both count as pending work
    });
    var runIds = {}, indexes = {}, notes = [];
    recs.forEach(function (r) {
      if (r.run_id) runIds[r.run_id] = true;
      if (r.index) indexes[r.index] = true;
      if (r.note) notes.push(r.note);
    });
    var runs = d.runs || [];
    var runOptions = Object.keys(runIds).map(function (id) {
      return { id: id, label: "run " + shortId(id) };
    });
    // newest runs first when the records carry no run id ordering hint
    if (runs.length) {
      var known = {};
      runOptions.forEach(function (o) { known[o.id] = true; });
      runs.forEach(function (r) {
        if (r.run_id && !known[r.run_id]) { runOptions.push({ id: r.run_id, label: "run " + shortId(r.run_id) }); known[r.run_id] = true; }
      });
    }
    // dedupe notes (the same stanza note repeats per row)
    var uniqNotes = [];
    notes.forEach(function (n) { if (uniqNotes.indexOf(n) < 0) uniqNotes.push(n); });
    return {
      records: recs, kpis: k, source: v.source || "unavailable",
      nodeRole: v.node_role || "",
      runOptions: runOptions,
      indexOptions: Object.keys(indexes).sort(),
      notes: uniqNotes.slice(0, 3),
      ctaHint: "Needs a live session on this node — which is why verification also fires automatically the moment a run ends, and on schedule (≤5 min cron). Mismatch rows carry a link to the management record for follow-up.",
    };
  }
})();
