/* calaguard · bucket roller — screen: start migration.
   Ported from /tmp/opencode/sbr-concepts/migration.html. v2.9.1: guard verdict
   + candidate list come from the REST endpoint (filesystem scan = the CLI's
   authority); NO mock fallback. Side effects stay CLI/queue-only: the queue
   buttons print the exact SPL (the webapp never fires a migration itself).

   v3.1.0 §6A.6 state 1: a REAL queue click opens the impact-confirmation
   dialog FIRST (restart ~1-2 min UI down; spool-first zero-loss; catch-up
   after; worker survives; tab can be closed) - ONE CTA "Start migration".
   O1 (§6.9): with 0 indexes selected the dry/test buttons disable like the
   queue button (the CM audit found them enabled at "(0)"). §6.9: 10 s poll
   refreshes candidates/guard (selection preserved by index name).

   v3.1.0 test-mode gap fix: rows come from the FULL scan - the union of the
   candidate list ("indexes") and "buckets" (every scanned index) - so a
   0-legacy scratch index (test mode's whole purpose: seed fixtures into an
   empty index) renders a selectable "0 legacy · clean" row. Dry run on a
   0-legacy pick stays honest (the CLI answers "would suffix 0 bucket(s) ...
   NOTHING was changed"); the REAL queue keeps its guard verdict + impact
   dialog + force flow unchanged. O1 holds: zero selection disables ALL
   three buttons. */
(function () {
  "use strict";
  var D = window.BRData;

  // pure selection math (v3.0.0: module-level so the harness can pin the unit
  // contract - s.indexes[i][2] is RAW BYTES, the display goes through D.gb;
  // lab bug: toFixed on raw bytes printed "10870754501.0 GB")
  function selStats(s, selIdxs) {
    var bk = 0, by = 0;
    selIdxs.forEach(function (i) { bk += Number(s.indexes[i][1]) || 0; by += Number(s.indexes[i][2]) || 0; });
    return { n: selIdxs.length, buckets: bk, gbText: D.gb(by) };
  }

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.migration = {
    title: "calaguard · bucket roller — start migration",
    mount: { sceneOpacity: .5, trailsOpacity: .55 },
    load: function () { return D.api().then(map); },
    env: function (s) { return "splunk · " + s.guardLabel; },
    selStats: selStats, // v3.0.0 harness hook: pins the selection unit contract
    render: function (s) {
      var g = s.guard;
      return '<div class="hero"><h1>Queue a GUID-suffix bucket migration</h1>' +
        '<p>The job runs as the splunk user (no sudo); the root worker path is only for documented edge cases. A failed run always ends with Splunk restarted.</p></div>' +
        '<section class="panel warnstrip" style="animation-delay:.02s"><span class="ic">(!)</span>' +
        '<p><b>Potentially dangerous:</b> a REAL run (dry run off) STOPS Splunk during the rename phase and renames live index data with no built-in undo. Take a backup or snapshot first. One instance at a time.</p></section>' +
        '<div class="cols" style="grid-template-columns:1.55fr 1fr"><div class="col">' +
        '<section class="panel red guard" style="animation-delay:.05s">' +
        '<div class="ph"><h2>Cluster guard</h2><span class="sub">verdict · required</span><span class="right chip ' + g.cls + '">' + window.BR.esc(g.verdict) + '</span></div>' +
        '<p>' + window.BR.esc(g.body) + '</p>' +
        g.kvs.map(function (k) { return '<div class="kv"><span class="k">' + window.BR.esc(k[0]) + '</span><span class="v ' + k[2] + '">' + window.BR.esc(k[1]) + '</span></div>'; }).join("") +
        '<div class="fn">' + window.BR.esc(g.fn) + '</div></section>' +
        '<section class="panel" style="animation-delay:.15s">' +
        '<div class="ph"><h2>Scanned indexes</h2><span class="sub">legacy cold path · db/ + colddb/</span><span class="right">multi-select · volumes summed</span></div>' +
        '<div class="row head"><label><input type="checkbox" id="selall" aria-label="select all"></label><span>index</span><span>legacy</span><span style="text-align:right">pending</span><span></span></div>' +
        '<div id="idxrows"></div>' +
        '<div class="hint">every scanned index is selectable — a 0-legacy row is valid for test mode (it seeds fixtures) and for dry run · ' +
        'system indexes (^_*) and service stores are never listed' +
        ' · dbinspect reports loaded buckets; the CLI filesystem scan (db/ + colddb/) is authoritative for what a run would do</div></section>' +
        '</div><div class="col">' +
        '<section class="panel" style="animation-delay:.1s"><div class="ph"><h2>Queue migration</h2><span class="sub">selection</span></div>' +
        '<div class="act"><div class="sel" id="selsum"></div>' +
        '<button class="btn ember" id="qbtn"></button>' +
        '<button class="btn ghost" id="drybtn">Dry run selection (--dry-run)</button>' +
        '<button class="btn ghost" id="testbtn">Test mode run (-test_mode true)</button>' +
        '<label class="force-row"><input type="checkbox" id="forcechk"> ' +
        '<span><b>Force past cluster guard</b> — REAL runs only. Bypasses the guard verdict ' +
        'for ANY membership; needs a second click to confirm. Audited loudly.</span></label>' +
        '<div class="meta">dry run previews the plan · changes nothing<br>test mode seeds synthetic legacy buckets · Splunk is NOT stopped on standalone; cluster members use a brief verified splunkd restart to seed fixtures (required, and the run recovers automatically)<br>a REAL run flips -dry_run false deliberately — backup first</div></div></section>' +
        '<section class="panel" style="animation-delay:.18s"><div class="ph"><h2>Queue options</h2><span class="sub">one line each · defaults inline</span></div>' +
        '<pre class="blk">| brqueue -index &lt;name&gt; [-index &lt;name2&gt;] [-dry_run true|false]\n  [-roll_wait 10] [-test_mode true] [-test_buckets 3] [-test_events 200]</pre>' +
        '<div class="opts"><h4>core</h4><ul>' +
        '<li><code>-index &lt;name&gt;</code> — the index to migrate, repeat per index. Required.</li>' +
        '<li><code>-dry_run</code> — default <b>false: a REAL run</b>. Keep true until a backup exists.</li>' +
        '<li><code>-roll_wait 10</code> — max seconds for hot buckets to roll.</li></ul>' +
        '<h4>rehearsal (test mode)</h4><ul><li><code>-test_buckets 3</code> warm-bucket cycles (1–50) · <code>-test_events 200</code> events per cycle (1–10000) — each event lands <b>individually</b> (v3.1.0: per-record oneshot delivery, one CLI call per event; large N is slow — keep it modest, or configure HEC for faster per-event POSTs)</li></ul></div></section>' +
        '<section class="panel" style="animation-delay:.26s"><div class="ph"><h2>What a roll does</h2><span class="sub">per bucket</span></div>' +
        '<div class="opts"><ul><li>1 · scan candidate buckets in db/</li><li>2 · copy to colddb/ with checksum verify</li>' +
        '<li>3 · write audit row + run_id</li><li>4 · leave db/ entry for Splunk to drop</li></ul></div></section>' +
        '</div></div>' +
        '<div class="foot">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · the local log file (&lt;app&gt;/log/bucket_roller.log) remains the source of truth</div>';
    },
    init: function (root, s) {
      var rows = root.querySelector("#idxrows");
      var cbs = [];
      function buildRows() {
        rows.innerHTML = "";
        cbs = [];
        if (!s.indexes.length) {
          // v3.1.0 honest empty state: this fires ONLY when the filesystem
          // scan found no candidate index at all - a 0-legacy index now
          // renders a selectable row, so "nothing to migrate" here would be
          // a false claim (test mode seeds exactly such an index).
          rows.innerHTML = '<div class="hint" style="margin:6px 0">no indexes scanned on this node (var/lib/splunk) — nothing to select yet</div>';
          return;
        }
        s.indexes.forEach(function (ix, i) {
          var r = document.createElement("div"); r.className = "row";
          r.innerHTML = '<label><input type="checkbox" data-i="' + i + '" aria-label="' + window.BR.esc(ix[0]) + '"></label>' +
            '<span class="nm">' + window.BR.esc(ix[0]) + '</span><span class="lg">' + ix[1] + ' legacy</span><span class="gb">' + D.gb(ix[2]) + ' GB</span>' +
            '<span class="tag chip ' + ix[3] + '">' + window.BR.esc(ix[4]) + '</span>';
          rows.appendChild(r);
        });
        cbs = Array.prototype.slice.call(rows.querySelectorAll("input[type=checkbox]"));
        cbs.forEach(function (c) { c.addEventListener("change", sync); });
      }
      var all = root.querySelector("#selall");
      var qbtn = root.querySelector("#qbtn"), selsum = root.querySelector("#selsum");
      var dry = root.querySelector("#drybtn"), test = root.querySelector("#testbtn");
      function sync() {
        var sel = cbs.filter(function (c) { return c.checked; });
        var st = selStats(s, sel.map(function (c) { return +c.dataset.i; }));
        var n = st.n;
        qbtn.textContent = n ? "Queue selected (" + n + ") — " + st.gbText + " GB" : "Queue selected (0)";
        qbtn.disabled = !n;
        // O1 (§6.9): dry/test disable with 0 selection too - an enabled button
        // that would queue "(0)" is an honest no-op waiting to confuse.
        dry.disabled = !n; test.disabled = !n;
        selsum.innerHTML = n ? "<b>" + n + "</b> index" + (n > 1 ? "es" : "") + " · <b>" + st.buckets + "</b> buckets · <b>" + st.gbText + " GB</b> pending"
          : "no indexes selected — tick rows in the scanned-index table";
        all.checked = n === cbs.length; all.indeterminate = n > 0 && n < cbs.length;
      }
      all.addEventListener("change", function () { cbs.forEach(function (c) { c.checked = all.checked; }); sync(); });
      // v3.0.0: the buttons EXECUTE - POST /bucket_roller/api action "queue"
      // runs bin/bucket-roller-enqueue server-side with the same allowlist +
      // guard policy the CLI enforces; refusals come back as JSON errors.
      var meta = root.querySelector(".act .meta");
      var forcechk = root.querySelector("#forcechk");
      var forceArmed = false;   // v3.0.3: force needs an explicit confirm click
      function selected() {
        return cbs.filter(function (c) { return c.checked; })
          .map(function (c) { return s.indexes[+c.dataset.i][0]; });
      }
      function doQueue(btn, sel) {
        var mode = btn === dry ? "dry run" : btn === test ? "test-mode run" : "REAL run";
        [qbtn, dry, test].forEach(function (p) { p.disabled = true; });
        meta.innerHTML = mode + " — queueing on the server…";
        var payload = { indexes: sel, dry_run: btn === dry, test_mode: btn === test };
        // v3.0.3: force rides the payload ONLY when selected (REAL button)
        if (btn === qbtn && forcechk && forcechk.checked) payload.force = true;
        D.post("queue", payload)
          .then(function (j) {
            // v3.1.0 F3 honesty: a 2xx body that says ok:false is a
            // refusal/failure (the queue handler's envelope: {ok, error,
            // ...}) - NEVER "queued (...)". Surface the server's error text
            // with the same convention as the .catch below.
            if (j && j.ok === false) {
              meta.innerHTML = "<b>refused/failed:</b> " +
                window.BR.esc(j.error || "server returned ok:false without an error text");
              return;
            }
            meta.innerHTML = "<b>" + window.BR.esc(j.job_id || "job") + "</b> queued (" +
              mode + ") — the worker drains it within seconds; watch run history / audit";
            // §6A.5: a successful REAL queue marks the run "known in flight" -
            // if splunkd then restarts mid-run, fetch failures route into the
            // restart banner instead of a bare error state.
            if (btn === qbtn) window.BRShell.markKnownRun(j.job_id || "", "real");
          }).catch(function (e) {
            if (e.message === "session_expired") return;
            meta.innerHTML = "<b>refused/failed:</b> " + window.BR.esc(e.message || String(e));
          }).then(function () {
            [qbtn, dry, test].forEach(function (p) { p.disabled = false; });
            sync();
          });
      }
      // §6A.6 state 1 - the impact dialog (ONE CTA "Start migration").
      var dialogEl = null;
      function closeDialog() {
        if (dialogEl) { dialogEl.remove(); dialogEl = null; }
      }
      function openDialog(sel, forceOn) {
        closeDialog();
        var st = selStats(s, sel.map(function (name) {
          for (var i = 0; i < s.indexes.length; i++) { if (s.indexes[i][0] === name) return i; }
          return -1;
        }).filter(function (i) { return i >= 0; }));
        dialogEl = document.createElement("div");
        dialogEl.className = "scrim";
        dialogEl.innerHTML = '<div class="dialog" role="dialog" aria-modal="true" aria-label="Start REAL migration?">' +
          '<h3>Start REAL migration?</h3>' +
          '<div class="rid mono">run plan · ' + st.buckets + ' legacy buckets · index ' + window.BR.esc(sel.join(", ")) +
          ' · guard: ' + window.BR.esc(s.guard.verdict) + '</div>' +
          '<ul class="impact">' +
          '<li><b>splunkd on this node will restart</b> — the web UI is unavailable for ~1–2 minutes.</li>' +
          '<li>Every record is spooled first and delivered with read-back confirmation — <b>nothing is lost, by design</b>.</li>' +
          '<li>After recovery this UI shows exactly what happened (catch-up panel) and verification runs on schedule.</li>' +
          '<li>You can close the tab — the run continues server-side; the worker survives the restart.</li>' +
          (forceOn ? '<li class="forcewarn"><b>FORCE armed:</b> this REAL run bypasses the cluster guard verdict — audited loudly.</li>' : "") +
          '</ul>' +
          '<div class="ctarow"><button class="btn ember" id="dlggo">Start migration</button>' +
          '<button class="btn ghost" id="dlgcancel">Cancel</button></div></div>';
        root.appendChild(dialogEl);
        dialogEl.querySelector("#dlggo").addEventListener("click", function () {
          closeDialog();
          doQueue(qbtn, sel);
        });
        dialogEl.querySelector("#dlgcancel").addEventListener("click", closeDialog);
        dialogEl.addEventListener("click", function (e) { if (e.target === dialogEl) closeDialog(); });
      }
      [qbtn, dry, test].forEach(function (b) {
        b.addEventListener("click", function () {
          var sel = selected();
          if (!sel.length) { meta.innerHTML = "tick at least one index first"; return; }
          if (b !== qbtn) { doQueue(b, sel); return; }
          // REAL: impact dialog FIRST (§6A.6 state 1). Force keeps its v3.0.3
          // arm-then-confirm flow: the dialog shows the armed state, the CTA
          // inside it IS the second (confirming) click.
          var forceOn = !!(forcechk && forcechk.checked);
          if (forceOn && !forceArmed) {
            forceArmed = true;
            meta.innerHTML = "<b>FORCE armed</b> — REAL run past the cluster guard; " +
              "click Queue again to confirm (verdict + evidence in the Cluster guard panel)";
            setTimeout(function () {
              if (forceArmed) {
                forceArmed = false;
                meta.innerHTML = "force confirmation expired — tick + click again to re-arm";
              }
            }, 10000);
            return;
          }
          openDialog(sel, forceOn);
        });
      });
      buildRows();
      sync();

      // §6.9: 10 s poll - candidates/guard refresh; the selection is preserved
      // by index NAME across a rebuild (a vanished index simply deselects).
      var sigLast = "";
      window.BRShell.poll(10000, function () {
        return D.api(true).then(function (d2) {
          var s2 = map(d2);
          var next = JSON.stringify([s2.indexes, s2.guard]);
          if (next !== sigLast) {
            sigLast = next;
            var keep = {};
            cbs.forEach(function (c) { if (c.checked) keep[s.indexes[+c.dataset.i][0]] = true; });
            s.indexes = s2.indexes; s.guard = s2.guard; s.guardLabel = s2.guardLabel;
            buildRows();
            cbs.forEach(function (c) {
              var nm = s.indexes[+c.dataset.i][0];
              if (keep[nm]) c.checked = true;
            });
            all.checked = false; all.indeterminate = false;
            sync();
          }
          return d2;
        });
      });
      sigLast = JSON.stringify([s.indexes, s.guard]);
    },
    teardown: function () { window.BRShell.stopPoll(); }
  };

  function map(d) {
    // v3.1.0 test-mode gap fix (single selection model): the screen must
    // offer EVERY scanned index, so rows are the UNION of the candidate list
    // ("indexes": rich legacy records) and the full filesystem scan
    // ("buckets"), deduped by name. build_payload derives "indexes" AS a
    // subset of "buckets", so in production the union IS the full scan -
    // a 0-legacy scratch index renders a selectable row. Test mode exists
    // precisely to seed fixtures into one, and dry run on it is honest
    // ("would suffix 0 bucket(s) ... NOTHING was changed"). Neither payload
    // field's semantics change for any other consumer.
    var rows = [], seen = {};
    (d.indexes || []).concat(d.buckets || []).forEach(function (r) {
      if (r && r.index && !seen[r.index]) { seen[r.index] = true; rows.push(r); }
    });
    var idx = rows.sort(function (a, b) { return (Number(b.legacy_db) || 0) - (Number(a.legacy_db) || 0); });
    var guard = d.guard;
    var verdict = guard.mode === "standalone" ? "STANDALONE" : guard.mode === "clustered" ? "CLUSTERED" : "UNKNOWN";
    var cls = guard.mode === "standalone" ? "err" : guard.mode === "clustered" ? "ok" : "warn";
    var body = guard.mode === "standalone"
      ? "This is a standalone instance. REAL migrations are REFUSED — the GUID suffix exists to give cluster peers a replication target, and without peers there is nothing to replicate to. Dry runs and test mode are unaffected."
      : guard.mode === "clustered"
        ? "Clustered instance: REAL migrations allowed (the GUID suffix gives peers a replication target). One instance at a time."
        : "Guard verdict unavailable — run the CLI guard (brsetup -action cluster_check) for the evidence chain. Bypass when you know the box: tick Force past cluster guard (REAL only, confirm click) or the CLI --force.";
    var lastSkip = null;
    for (var i = 0; i < d.runs.length; i++) { if (d.runs[i].skipped && d.runs[i].skipped !== "none") { lastSkip = d.runs[i]; break; } }
    return {
      guardLabel: guard.mode === "clustered" ? "clustered" : guard.mode === "standalone" ? "standalone + guard" : "guard unknown",
      guard: {
        verdict: verdict, cls: cls, body: body,
        kvs: [
          ["cluster_check (live)", guard.mode + " — " + guard.detail, guard.mode === "standalone" ? "errv" : ""],
          ["escape hatch", "--i-know-standalone · CLI-only (standalone verdicts); queue path: force=true (operator bypass, audited)", ""],
          ["skipped · last run", lastSkip ? lastSkip.skipped : "none in window", lastSkip ? "warnv" : ""]
        ],
        fn: "override + refusals recorded in " + (d.host && d.host.splunk_home ? d.host.splunk_home : "<SPLUNK_HOME>") + "/var/log/bucket_roller/audit.log · zero-legacy picks appear in run_end as skipped_indexes (see run history)"
      },
      indexes: idx.map(function (r) {
        // [1]/[2] are coerced NUMBERS - v3.0.0 lab bugs: a string-typed
        // legacy_db made [1] concatenate ("40"+4 -> "404") and a string
        // pending_bytes made sync()'s GB reduce concatenate; the GB display
        // string is formatted at render time through D.gb. v3.1.0: 0-legacy
        // rows are FIRST-CLASS selectable rows (chip "clean", lg column
        // reads "0 legacy") - test mode seeds fixtures into exactly these.
        var lg = (Number(r.legacy_db) || 0) + (Number(r.legacy_colddb) || 0);
        return [r.index, lg, Number(r.pending_bytes) || 0, lg > 0 ? "warn" : "ok", lg > 0 ? "legacy present" : "clean"];
      })
    };
  }
})();
