/* calaguard · bucket roller — screen: setup.
   Ported from /tmp/opencode/sbr-concepts/setup.html. v2.9.1: index presence +
   guard + splunk_home from the REST endpoint; side effects stay CLI-only by
   design (buttons print the equivalent SPL, never fire writes from a browser
   session); NO mock fallback. */
(function () {
  "use strict";
  var D = window.BRData;

  // v3.0.2 (lab bug): one row renderer shared by render() and the post-action
  // refresh, so the table can flip to REAL server state without a manual reload
  function rowsHtml(rows) {
    return rows.map(function (r) {
      return '<tr><td class="id">' + window.BR.esc(r[0]) + '</td><td><span class="chip ' +
        (r[1] === "PRESENT" ? "ok" : "warn") + '">' + window.BR.esc(r[1]) +
        '</span></td><td>' + window.BR.esc(r[2]) + '</td></tr>';
    }).join("");
  }

  // the CLI's CSV lines ARE the authoritative state (index_exists is a REST
  // read, not a filesystem guess): step,result,detail -> {step: result}
  function actionRows(out) {
    var res = {};
    (out || "").split("\n").forEach(function (l) {
      var p = l.split(",");
      if (p.length >= 2 && p[0].trim() && p[0].trim() !== "step") res[p[0].trim()] = p[1].trim();
    });
    return res;
  }

  function applyActionState(root, s, act, j) {
    var tbody = root.querySelector("#idxbody");
    if (!tbody) return;
    var res = actionRows(j.output);
    var names = s.indexes.map(function (r) { return r[0]; });
    var touched = names.filter(function (n) { return res[n]; });
    if (touched.length) {
      // render the action's authoritative result FIRST (no fs-lag race: a
      // re-fetch could still see the pre-create filesystem for a moment)
      tbody.innerHTML = rowsHtml(s.indexes.map(function (r) {
        var v = res[r[0]];
        if (!v) return r;
        return [r[0], (v === "created" || v === "present") ? "PRESENT" : "MISSING", r[2]];
      }));
    }
    if (j.ok && !touched.length && (act === "create_indexes" || act === "status")) {
      // no authoritative rows came back: re-fetch fresh server state instead
      // (the server invalidated its scan cache on write actions - v3.0.2)
      D.api().then(function (d2) { tbody.innerHTML = rowsHtml(map(d2).indexes); })
        .catch(function () { /* keep what we have */ });
    }
  }

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.setup = {
    title: "calaguard · bucket roller — setup",
    mount: { sceneOpacity: .5, trailsOpacity: .55 },
    load: function () { return D.api().then(map); },
    env: function (s) { return "splunk · " + s.guardLabel; },
    render: function (s) {
      return '<div class="cols" style="grid-template-columns:1.25fr 1fr;align-items:start"><div class="col">' +
        '<section class="panel" style="animation-delay:.05s"><div class="ph"><h2>Indexes</h2><span class="sub">the app ships no index definitions</span><span class="right">create via your cluster process on indexer clusters</span></div>' +
        '<table class="runs"><thead><tr><th>index</th><th>state</th><th>role</th></tr></thead><tbody id="idxbody">' +
        rowsHtml(s.indexes) +
        '</tbody></table>' +
        '<div class="btnrow"><button class="btn ember" data-act="create_indexes">create_indexes</button>' +
        '<button class="btn ghost" data-act="status">status</button><button class="btn ghost" data-act="detect">detect</button></div>' +
        '<div class="statusline" id="sline"><span class="ic">(i)</span><span id="stxt">Result of the last action appears here.</span></div>' +
        '<div class="hint">the buttons EXECUTE server-side through the app REST endpoint (POST · admin role for create_indexes); the SPL reference below is documentation only</div></section>' +
        '<section class="panel" style="animation-delay:.14s"><div class="ph"><h2>Technical reference</h2><span class="sub">SPL commands · runtime paths</span></div>' +
        '<pre class="blk">| brsetup -action status\n| brsetup -action create_indexes\n| brsetup -action detect\n| brsetup -action cluster_check\n| brqueue -index &lt;name&gt; [-dry_run true|false] [-test_mode true]</pre>' +
        '<table class="runs paths"><thead><tr><th>path</th><th>contents</th></tr></thead><tbody>' +
        '<tr><td class="id">&lt;app&gt;/conf/</td><td>generated config — created on first run</td></tr>' +
        '<tr><td class="id">&lt;app&gt;/log/bucket_roller.log</td><td>local log — source of truth</td></tr>' +
        '<tr><td class="id">&lt;app&gt;/state/queue/</td><td>queued jobs (files); worker drains within seconds</td></tr>' +
        '<tr><td class="id">&lt;app&gt;/state/spool/</td><td>events awaiting delivery while Splunk is stopped</td></tr></tbody></table>' +
        '<div class="hint">worker: detached one-shot, auto-spawned on enqueue · nothing stays resident · no systemd unit, no cron</div></section>' +
        '</div><div class="col">' +
        '<section class="panel" style="animation-delay:.09s"><div class="ph"><h2>Instance settings</h2><span class="sub">read-only · guard + cadence</span></div>' +
        s.settings.map(function (k) { return '<div class="kv"><span class="k">' + window.BR.esc(k[0]) + '</span><span class="v ' + k[2] + '">' + window.BR.esc(k[1]) + '</span></div>'; }).join("") +
        '<div class="kv"><span class="k">version</span><span class="v">' + window.brVersion() + '</span></div></section>' +
        '<section class="panel" style="animation-delay:.18s"><div class="ph"><h2>Safety</h2><span class="sub">before a real run</span></div><ul class="tech">' +
        '<li>A real run <b>stops Splunk</b> on the instance during the rename phase — snapshot or backup first.</li>' +
        '<li>Renames have <b>no built-in undo</b>. Migrate one instance at a time.</li>' +
        '<li>Dry run (<code>-dry_run true</code>) previews the plan and changes nothing.</li>' +
        '<li>Test mode (<code>-test_mode true</code>) seeds synthetic legacy buckets; Splunk is not stopped.</li>' +
        '<li>Event delivery is best-effort: undelivered events spool under <code>&lt;app&gt;/state/spool/</code> and re-deliver on a later run.</li></ul></section>' +
        '</div></div>' +
        '<div class="foot">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · HEC remote forwarding is CLI-only (advanced)</div>';
    },
    init: function (root, s) {
      var sline = root.querySelector("#sline"), stxt = root.querySelector("#stxt");
      // v3.0.0: buttons EXECUTE - POST action endpoints run the same CLI code
      // paths server-side; pending/success/error render in place on the line.
      var peers = root.querySelectorAll("[data-act]");
      root.querySelectorAll("[data-act]").forEach(function (b) {
        b.addEventListener("click", function () {
          var act = b.dataset.act;
          peers.forEach(function (p) { p.disabled = true; });
          sline.classList.remove("done");
          sline.querySelector(".ic").textContent = "(…)";
          stxt.textContent = "running " + act + " …";
          D.post(act).then(function (j) {
            sline.classList.add("done");
            sline.querySelector(".ic").textContent = "(✓)";
            var out = (j.output || "").split("\n").filter(function (l) { return l.trim(); });
            // skip the CSV header line - the first DATA line is the honest detail
            var detail = out.filter(function (l) { return l !== "step,result,detail"; })[0] || out[0] || "";
            stxt.textContent = act + (j.ok ? " ok" : " failed") +
              (detail ? " · " + detail.slice(0, 200) : "");
            // v3.0.2 (lab bug): the index table must flip to REAL server state
            // right here - no manual reload, no stale MISSING after success.
            applyActionState(root, s, act, j);
          }).catch(function (e) {
            if (e.message === "session_expired") return;
            sline.classList.remove("done");
            sline.querySelector(".ic").textContent = "(✕)";
            stxt.textContent = e.message || String(e);
          }).then(function () { peers.forEach(function (p) { p.disabled = false; }); });
        });
      });
    }
  };

  function map(d) {
    var present = {};
    // v3.0.0: presence reads the FULL scan - a snapshot index with zero
    // legacy buckets is not a "candidate" but it IS present.
    (d.buckets || d.indexes).forEach(function (r) { present[r.index] = true; });
    var idxNames = ["bucket_roller", "bucket_roller_snapshot"];
    var roles = ["run events · sourcetype bucket_roller:cli", "10-min replication snapshots (| collect target)"];
    return {
      guardLabel: d.guard.mode === "clustered" ? "clustered" : d.guard.mode === "standalone" ? "standalone + guard" : "guard unknown",
      indexes: idxNames.map(function (n, i) { return [n, present[n] ? "PRESENT" : "MISSING", roles[i]]; }),
      settings: [
        ["cluster guard", d.guard.mode + " — " + d.guard.detail, d.guard.mode === "standalone" ? "warnv" : ""],
        ["cadence", "normal · auto roll-wait 10 s (CLI default)", ""],
        ["event ingestion", "best-effort · spooled while Splunk is stopped", ""],
        // v3.1.0 delivery-gap fix: stuck-spool visibility. A REAL run's own
        // restart can kill the cached session -> post-restart drains hit the
        // 401 wall and records wait here. Name the count + the restart-free
        // recovery (refresh session + bucket-roller --drain-spool). "—" when
        // the server predates the spool key (never a fabricated 0).
        ["spool pending",
          d.spool ? (d.spool.pending > 0
            ? d.spool.pending + " records awaiting delivery (session expired after a restart?) — refresh session (splunk login) + run bucket-roller --drain-spool"
            : "0 — nothing stuck") : "—",
          (d.spool && d.spool.pending > 0) ? "warnv" : ""],
        ["splunk_home", (d.host.splunk_home || "-") + " — resolved via the shared chain (app-relative / env / splunkd; never assumed)", ""],
        ["snapshot index", "bucket_roller_snapshot · scheduled 10 min", ""]
      ]
    };
  }
})();
