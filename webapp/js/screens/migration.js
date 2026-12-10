/* calaguard · bucket roller — screen: start migration.
   Ported from /tmp/opencode/sbr-concepts/migration.html. v2.9.1: guard verdict
   + candidate list come from the REST endpoint (filesystem scan = the CLI's
   authority); NO mock fallback. Side effects stay CLI/queue-only: the queue
   buttons print the exact SPL (the webapp never fires a migration itself). */
(function () {
  "use strict";
  var D = window.BRData;

  window.BRScreens = window.BRScreens || {};
  window.BRScreens.migration = {
    title: "calaguard · bucket roller — start migration",
    mount: { sceneOpacity: .5, trailsOpacity: .55 },
    load: function () { return D.api().then(map); },
    env: function (s) { return "splunk · " + s.guardLabel; },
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
        '<div class="ph"><h2>Candidate indexes</h2><span class="sub">legacy cold path · db/</span><span class="right">multi-select · volumes summed</span></div>' +
        '<div class="row head"><label><input type="checkbox" id="selall" aria-label="select all"></label><span>index</span><span>legacy</span><span style="text-align:right">pending</span><span></span></div>' +
        '<div id="idxrows"></div>' +
        '<div class="hint">informational list — system indexes (^_*) are never listed · dbinspect reports loaded buckets; the CLI filesystem scan (db/ + colddb/) is authoritative for what a run would do</div></section>' +
        '</div><div class="col">' +
        '<section class="panel" style="animation-delay:.1s"><div class="ph"><h2>Queue migration</h2><span class="sub">selection</span></div>' +
        '<div class="act"><div class="sel" id="selsum"></div>' +
        '<button class="btn ember" id="qbtn"></button>' +
        '<button class="btn ghost" id="drybtn">Dry run selection (--dry-run)</button>' +
        '<button class="btn ghost" id="testbtn">Test mode run (-test_mode true)</button>' +
        '<div class="meta">dry run previews the plan · changes nothing<br>test mode seeds synthetic legacy buckets · Splunk is NOT stopped<br>a REAL run flips -dry_run false deliberately — backup first</div></div></section>' +
        '<section class="panel" style="animation-delay:.18s"><div class="ph"><h2>Queue options</h2><span class="sub">one line each · defaults inline</span></div>' +
        '<pre class="blk">| brqueue -index &lt;name&gt; [-index &lt;name2&gt;] [-dry_run true|false]\n  [-roll_wait 10] [-test_mode true] [-test_buckets 3] [-test_events 200]</pre>' +
        '<div class="opts"><h4>core</h4><ul>' +
        '<li><code>-index &lt;name&gt;</code> — the index to migrate, repeat per index. Required.</li>' +
        '<li><code>-dry_run</code> — default <b>false: a REAL run</b>. Keep true until a backup exists.</li>' +
        '<li><code>-roll_wait 10</code> — max seconds for hot buckets to roll.</li></ul>' +
        '<h4>rehearsal (test mode)</h4><ul><li><code>-test_buckets 3</code> warm-bucket cycles (1–50) · <code>-test_events 200</code> per cycle (1–10000)</li></ul></div></section>' +
        '<section class="panel" style="animation-delay:.26s"><div class="ph"><h2>What a roll does</h2><span class="sub">per bucket</span></div>' +
        '<div class="opts"><ul><li>1 · scan candidate buckets in db/</li><li>2 · copy to colddb/ with checksum verify</li>' +
        '<li>3 · write audit row + run_id</li><li>4 · leave db/ entry for Splunk to drop</li></ul></div></section>' +
        '</div></div>' +
        '<div class="foot">© 2026 Calaguard · <a href="https://github.com/akaihigurashi/splunk-bucket-roller">github.com/akaihigurashi/splunk-bucket-roller</a> · the local log file (&lt;app&gt;/log/bucket_roller.log) remains the source of truth</div>';
    },
    init: function (root, s) {
      var rows = root.querySelector("#idxrows");
      s.indexes.forEach(function (ix, i) {
        var r = document.createElement("div"); r.className = "row";
        r.innerHTML = '<label><input type="checkbox" data-i="' + i + '" aria-label="' + window.BR.esc(ix[0]) + '"></label>' +
          '<span class="nm">' + window.BR.esc(ix[0]) + '</span><span class="lg">' + ix[1] + ' legacy</span><span class="gb">' + ix[2] + ' GB</span>' +
          '<span class="tag chip ' + ix[3] + '">' + window.BR.esc(ix[4]) + '</span>';
        rows.appendChild(r);
      });
      var cbs = Array.prototype.slice.call(rows.querySelectorAll("input[type=checkbox]"));
      var all = root.querySelector("#selall");
      var qbtn = root.querySelector("#qbtn"), selsum = root.querySelector("#selsum");
      var dry = root.querySelector("#drybtn"), test = root.querySelector("#testbtn");
      function spl() {
        var sel = cbs.filter(function (c) { return c.checked; }).map(function (c) { return "-index " + s.indexes[+c.dataset.i][0]; });
        return sel.join(" ");
      }
      function sync() {
        var sel = cbs.filter(function (c) { return c.checked; });
        var n = sel.length;
        var gb = sel.reduce(function (a, c) { return a + s.indexes[+c.dataset.i][2]; }, 0);
        var bk = sel.reduce(function (a, c) { return a + s.indexes[+c.dataset.i][1]; }, 0);
        qbtn.textContent = n ? "Queue selected (" + n + ") — " + gb.toFixed(1) + " GB" : "Queue selected (0)";
        qbtn.disabled = !n;
        selsum.innerHTML = n ? "<b>" + n + "</b> index" + (n > 1 ? "es" : "") + " · <b>" + bk + "</b> buckets · <b>" + gb.toFixed(1) + " GB</b> pending"
          : "no indexes selected — tick rows in the candidate table";
        all.checked = n === cbs.length; all.indeterminate = n > 0 && n < cbs.length;
      }
      cbs.forEach(function (c) { c.addEventListener("change", sync); });
      all.addEventListener("change", function () { cbs.forEach(function (c) { c.checked = all.checked; }); sync(); });
      // side effects stay CLI/queue-only: buttons hand the operator the SPL
      [qbtn, dry, test].forEach(function (b) {
        b.addEventListener("click", function () {
          var flags = b === dry ? " -dry_run true" : b === test ? " -test_mode true" : "";
          var cmd = "| brqueue" + (spl() ? " " + spl() : "") + flags;
          var meta = root.querySelector(".act .meta");
          meta.innerHTML = "copy into a Splunk Web search or the CLI: <b>" + window.BR.esc(cmd) + "</b><br>" +
            (b === qbtn ? "a REAL run flips -dry_run false deliberately — backup first" : b === dry ? "dry run previews the plan · changes nothing" : "test mode seeds synthetic legacy buckets · Splunk is NOT stopped");
        });
      });
      sync();
    }
  };

  function map(d) {
    // M1 (v2.9.3): server-side candidate policy is the single source of truth.
    var idx = d.indexes.slice()
      .sort(function (a, b) { return b.legacy_db - a.legacy_db; });
    var guard = d.guard;
    var verdict = guard.mode === "standalone" ? "STANDALONE" : guard.mode === "clustered" ? "CLUSTERED" : "UNKNOWN";
    var cls = guard.mode === "standalone" ? "err" : guard.mode === "clustered" ? "ok" : "warn";
    var body = guard.mode === "standalone"
      ? "This is a standalone instance. REAL migrations are REFUSED — the GUID suffix exists to give cluster peers a replication target, and without peers there is nothing to replicate to. Dry runs and test mode are unaffected."
      : guard.mode === "clustered"
        ? "Clustered instance: REAL migrations are allowed (the GUID suffix gives peers a replication target). One instance at a time."
        : "Guard verdict unavailable — run the CLI guard (brsetup -action cluster_check) before any REAL run.";
    var lastSkip = null;
    for (var i = 0; i < d.runs.length; i++) { if (d.runs[i].skipped && d.runs[i].skipped !== "none") { lastSkip = d.runs[i]; break; } }
    return {
      guardLabel: guard.mode === "clustered" ? "clustered" : guard.mode === "standalone" ? "standalone + guard" : "guard unknown",
      guard: {
        verdict: verdict, cls: cls, body: body,
        kvs: [
          ["cluster_check (live)", guard.mode + " — " + guard.detail, guard.mode === "standalone" ? "errv" : ""],
          ["escape hatch", "--i-know-standalone · CLI-only, queue path has no override", ""],
          ["skipped · last run", lastSkip ? lastSkip.skipped : "none in window", lastSkip ? "warnv" : ""]
        ],
        fn: "override + refusals recorded in /opt/splunk/var/log/bucket_roller/audit.log · zero-legacy picks appear in run_end as skipped_indexes (see run history)"
      },
      indexes: idx.map(function (r) {
        return [r.index, r.legacy_db + r.legacy_colddb, D.gb(r.pending_bytes), r.legacy_db + r.legacy_colddb > 0 ? "warn" : "ok", r.legacy_db + r.legacy_colddb > 0 ? "legacy present" : "clean"];
      })
    };
  }
})();
