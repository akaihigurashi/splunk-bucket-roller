/* Bucket Roller - "Start Migration" view logic (Calaguard app).
 *
 * Loaded by start_migration.xml. Wires:
 *   - fat warning modal (blocking; must be clicked away before the CTA works)
 *   - Splunk base dir input ($SPLUNK_HOME, default /opt/splunk)
 *   - index multi-select populated from a `| dbinspect` search
 *   - dry-run checkbox
 *   - ONE accent-red CTA ("Queue Migration") that dispatches
 *     `| bucket_roller_queue -index ... [-dry_run true] [-splunk_home ...]`
 *     via splunkjs/mvc
 *   - job status panel reading recent bucket_roller:cli events for the job_id
 *
 * NOTE: this integration cannot be runtime-tested outside a live Splunk Web
 * instance (see docs/app.md). It degrades gracefully: if splunkjs is
 * missing it shows an explanatory message instead of throwing.
 *
 * Brand rules honored: single accent-red CTA per view; warnings/failures use
 * icon + word (never color alone); hairline cards, no heavy shadows.
 */
(function () {
  "use strict";

  function ready(fn) {
    // wait for the view markup to exist (html panels inject asynchronously)
    var tries = 0;
    (function poll() {
      var el = document.getElementById("br-start-migration");
      if (el && window.splunkjs && window.splunkjs.mvc) { fn(el); return; }
      if (tries++ > 100) {
        if (el) {
          el.innerHTML =
            '<div class="br-status br-warn"><span class="br-icon">(!)</span>' +
            '<span>Splunk Web framework (splunkjs) not available on this page; ' +
            "the queue search command still works from a plain search: " +
            '<code class="br-mono">| bucket_roller_queue -index &lt;name&gt;</code></span></div>';
        }
        return;
      }
      window.setTimeout(poll, 200);
    })();
  }

  function esc(s) {
    return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;");
  }

  // --- fat warning modal: blocking, must be clicked away (independent of
  // splunkjs - pure DOM, so it also works in the degraded no-framework path) ---
  function initModal() {
    var tries = 0;
    (function poll() {
      var overlay = document.getElementById("br-modal-overlay");
      var dismiss = document.getElementById("br-modal-dismiss");
      var btn = document.getElementById("br-queue-btn");
      if (overlay && dismiss) {
        overlay.style.display = "flex";          // show the blocking modal
        dismiss.addEventListener("click", function () {
          overlay.style.display = "none";        // clicked away
          // CTA only enabled after ack; v2.6.0 composes with the test-mode
          // index gating in init() (refreshCta) when that is loaded.
          if (btn) {
            btn.dataset.acked = "1";
            if (window.__brRefreshCta) window.__brRefreshCta(); else btn.disabled = false;
          }
        });
        return;
      }
      if (tries++ > 100) {
        // Markup missing (view degraded): say so loudly (icon + word, never
        // color alone) and point at the plain-SPL fallback. The CTA stays
        // disabled - the ack cannot be given through a modal that never rendered.
        var statusBox = document.getElementById("br-status");
        if (statusBox) {
          statusBox.className = "br-status br-warn";
          statusBox.innerHTML =
            '<span class="br-icon">(!)</span><span>The warning dialog could not be ' +
            "loaded, so queueing here stays disabled. Use the plain search instead: " +
            '<code class="br-mono">| bucket_roller_queue -index &lt;name&gt; [-dry_run true]</code>."';
        }
        return;
      }
      window.setTimeout(poll, 100);
    })();
  }

  function init(root) {
    var mvc = window.splunkjs.mvc;
    var sel = root.querySelector("#br-index-select");
    var dryRun = root.querySelector("#br-dry-run");
    var testMode = root.querySelector("#br-test-mode");
    var testBuckets = root.querySelector("#br-test-buckets");
    var testEvents = root.querySelector("#br-test-events");
    var btn = root.querySelector("#br-queue-btn");
    var splunkHome = root.querySelector("#br-splunk-home");
    var statusBox = root.querySelector("#br-status");
    var resultsBox = root.querySelector("#br-job-results");

    function setStatus(kind, icon, text) {
      // icon + word always; color is secondary (brand rule)
      statusBox.className = "br-status br-" + kind;
      statusBox.innerHTML =
        '<span class="br-icon">' + esc(icon) + "</span><span>" + esc(text) + "</span>";
    }

    // --- populate index options from dbinspect -------------------------------
    var idxSearch = new mvc.SearchManager({
      managerId: "br_index_options",
      search: '| dbinspect index=* | search NOT index="_*" | stats count by index | sort index',
      earliest_time: "-15m",
      latest_time: "now",
      cancelOnUnload: true
    }, {});
    idxSearch.on("search:done", function () {
      try {
        var rows = idxSearch.results().data().val() || [];
        sel.innerHTML = "";
        rows.forEach(function (row) {
          var name = row[0];
          if (!name || name === "index") return;
          var opt = document.createElement("option");
          opt.value = name;
          opt.textContent = name;
          sel.appendChild(opt);
        });
        if (!sel.options.length) {
          sel.innerHTML = '<option value="">(no indexes found)</option>';
        }
      } catch (e) {
        sel.innerHTML = '<option value="">(could not load indexes)</option>';
      }
    });
    idxSearch.start();

    // --- v2.6.0 test mode: CTA gating (index mandatory) ---------------------
    // The checkbox ALSO has a pure-CSS fallback in application.css
    // (#br-test-mode:checked ~ .br-test-fields) for Splunk builds that strip
    // <script> from Simple XML; this JS adds the index-mandatory CTA gating.
    function selectedIndexes() {
      return Array.prototype.slice.call(sel.selectedOptions).map(function (o) { return o.value; })
        .filter(function (v) { return v; });
    }
    function refreshCta() {
      if (!btn) return;
      var acked = btn.dataset.acked === "1";
      var tmOn = !!(testMode && testMode.checked);
      var noIdx = tmOn && selectedIndexes().length === 0;
      btn.disabled = !acked || noIdx;
      if (noIdx && acked) {
        setStatus("warn", "(!)", "Test mode requires at least one index: the tool never creates indexes and never picks a default. Select an index above.");
      }
    }
    window.__brRefreshCta = refreshCta;
    if (sel) sel.addEventListener("change", refreshCta);
    if (testMode) testMode.addEventListener("change", refreshCta);

    // --- THE one CTA: queue the migration -----------------------------------
    btn.addEventListener("click", function () {
      // The modal keeps this disabled until acked; double-check anyway.
      if (btn.disabled) return;
      var selected = selectedIndexes();
      if (!selected.length) {
        setStatus("warn", "(!)", "Select at least one index first.");
        return;
      }
      var home = splunkHome ? String(splunkHome.value || "").trim() : "";
      if (!home) {
        setStatus("warn", "(!)", "Splunk base dir is required (e.g. /opt/splunk).");
        return;
      }
      btn.disabled = true;
      setStatus("info", "(i)", "Queueing migration job...");

      var parts = selected.map(function (n) {
        return '-index "' + n.replace(/(["\\$`])/g, "\\$1") + '"';
      });
      if (dryRun.checked) parts.push("-dry_run true");
      // v2.6.0 test mode: seed synthetic data instead of migrating.
      if (testMode && testMode.checked) {
        var tb = parseInt(testBuckets ? testBuckets.value : "", 10);
        if (!(tb >= 1)) tb = 3; if (tb > 50) tb = 50;
        var te = parseInt(testEvents ? testEvents.value : "", 10);
        if (!(te >= 1)) te = 200; if (te > 10000) te = 10000;
        parts.push("-test_mode true", "-test_buckets " + tb, "-test_events " + te);
      }
      parts.push('-splunk_home "' + home.replace(/(["\\$`])/g, "\\$1") + '"');
      var spl = "| bucket_roller_queue " + parts.join(" ");

      var q = new mvc.SearchManager({
        managerId: "br_queue_job_" + Date.now(),
        search: spl,
        earliest_time: "-5m",
        latest_time: "now",
        cancelOnUnload: true
      }, {});

      q.on("search:fail", function () {
        btn.disabled = false;
        setStatus("fail", "(x)", "Queue search failed. Check that the app is installed " +
          "and the bucket_roller_queue search command is registered (commands.conf).");
      });

      q.on("search:done", function () {
        btn.disabled = false;
        var jobId = null;
        try {
          var rows = q.results().data().val() || [];
          rows.forEach(function (row) {
            var id = row && row[0];
            if (id && id !== "job_id" && /^[0-9]+-[0-9]+-[0-9a-f]+$/.test(String(id))) {
              jobId = String(id);
            }
          });
        } catch (e) { /* rows unreadable; report below */ }

        if (!jobId) {
          setStatus("fail", "(x)", "Job was NOT queued (the index may have been rejected by " +
            "the allowlist, or the worker/state dir is not writable by the splunk user).");
          return;
        }
        setStatus("ok", "(ok)", "Job queued: " + jobId + ". The worker (splunk user) picks it up within its poll interval.");
        resultsBox.innerHTML =
          '<p class="br-mono">job_id: ' + esc(jobId) + "</p>" +
          '<p><a href="' + window.location.origin + '/app/bucket_roller/run_history">Run History</a> · ' +
          '<a href="' + window.location.origin + '/app/bucket_roller/migration_progress">Migration Progress</a></p>' +
          '<div id="br-job-status"></div>';
        watchJob(jobId);
      });

      q.start();
    });

    // --- job status panel: recent events for this job_id ---------------------
    function watchJob(jobId) {
      var host = document.getElementById("br-job-status");
      if (!host) return;
      var sm = new mvc.SearchManager({
        managerId: "br_job_status_" + jobId,
        search: 'index=bucket_roller sourcetype=bucket_roller:cli | spath | spath input=event | search job_id="' + jobId +
                '" | table _time level action message | sort -_time',
        earliest_time: "-24h@h",
        latest_time: "now",
        cancelOnUnload: true
      }, {});
      sm.on("search:done", function () {
        try {
          var rows = sm.results().data().val() || [];
          var html = '<h3>Job events</h3><table class="br-table"><tr><th>time</th><th>level</th><th>action</th><th>message</th></tr>';
          rows.forEach(function (r) {
            if (!r[0] || r[0] === "_time") return;
            html += "<tr><td class=\"br-mono\">" + esc(r[0]) + "</td><td>" + esc(r[1]) + "</td><td>" +
              esc(r[2]) + "</td><td>" + esc(r[3]) + "</td></tr>";
          });
          html += "</table>";
          if (rows.length <= 1) {
            html = '<p class="br-status br-warn"><span class="br-icon">(!)</span><span>No job events indexed yet ' +
              "(HEC logging must be configured; the worker log is the fallback source of truth).</span></p>";
          }
          host.innerHTML = html;
        } catch (e) {
          host.innerHTML = '<p class="br-status br-warn"><span class="br-icon">(!)</span><span>Could not read job events.</span></p>';
        }
      });
      sm.start();
    }
  }

  initModal();
  ready(function (root) { init(root); });
})();
