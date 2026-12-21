/* calaguard · bucket_roller — "Start Migration" view logic (v1.4.0).
 *
 * LOADING MECHANISM (Splunk docs): inline <script> tags in Simple XML <html>
 * panels are stripped by the sanitizer (live-verified on the legacy app line,
 * Splunk 9.2.1). The documented way to run custom JS in a Simple XML view is
 * the root-element `script` attribute:
 *   Simple XML Reference (help.splunk.com, <dashboard>/<form> root element):
 *   "script — Comma-separated list of custom .js files to load. The files
 *    must be in a folder or subfolder of the appserver/static directory."
 * Hence: <form ... script="bucket_roller_start_migration.js"> and this file
 * at appserver/static/bucket_roller_start_migration.js.
 *
 * DISPATCH MECHANISM (same-origin Splunk REST, lab-proved CSRF contract):
 *   - Splunk Web exposes REST through /en-US/splunkd/__raw/... (plain
 *     /services/... 404s under the locale prefix — legacy live-verified).
 *   - POST /servicesNS/nobody/bucket_roller/search/jobs with the `search`
 *     parameter creates a search job and returns its sid. Citations:
 *     REST API User Manual "Namespace" (help.splunk.com): "For shared
 *     application resources, use `nobody` for the node"; REST API Reference
 *     "search/jobs": POST parameters include `search`; returned value: sid.
 *     Tutorial "Creating searches using the REST API": POST creates the job,
 *     GET /search/jobs/{sid} reports dispatchState (DONE when finished),
 *     GET /search/jobs/{sid}/results returns the rows (output_mode=json).
 *   - CSRF (lab-proved against appserver mrsparkle/lib/util.py
 *     checkRequestForValidFormKey, see legacy webapp/js/data.js): a non-GET
 *     through /splunkd/__raw as an "XHR" (X-Requested-With: XMLHttpRequest)
 *     needs the X-Splunk-Form-Key header equal to the
 *     splunkweb_csrf_token_<port> cookie (non-HttpOnly, readable here).
 *
 * The search dispatched is the app's own custom command:
 *   | brstart indexes=<csv>
 * (default/commands.conf). The command validates, refuses on lock/prerequisite
 * problems, spawns the migration detached and returns ONE status row.
 * This file shows that row honestly — no mock data anywhere.
 *
 * Brand rules honored: ONE accent-red CTA per view (#d8232a); every warning
 * or failed state pairs an icon with a word, never red alone; calm voice.
 */
(function () {
  "use strict";

  var RAW = "/en-US/splunkd/__raw";
  var NS = RAW + "/servicesNS/nobody/bucket_roller";
  var JOBS = NS + "/search/jobs";

  /* Migration candidates: distinct indexes (minus the always-exclude set and
   * any ^_ internal index) that carry at least one legacy bucket directory
   * (db_/rb_/tb_* WITHOUT a GUID suffix — exactly what a run would rename).
   * Quirks are the legacy-proven ones: dbinspect must be index-scoped-ish
   * (index=*) and run all-time (earliest_time=0) or rows vanish. dbinspect
   * lists LOADED buckets; the CLI's filesystem scan stays authoritative. */
  var GUID_RE = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}";
  var DBINSPECT_SPL =
    "| dbinspect index=* " +
    "| where NOT match(index, \"^_\") AND NOT match(index, \"^audit$\") " +
    "| where match(path, \"/(db|rb|tb)_[^/]+$\") " +
    "| where NOT match(path, \"/(db|rb|tb)_[^/]*_" + GUID_RE + "$\") " +
    "| stats count AS legacy_buckets BY index " +
    "| sort - legacy_buckets index";

  function esc(s) {
    return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;");
  }

  function ready(fn) {
    var tries = 0;
    (function poll() {
      /* Poll for the view wrapper (same pattern as the legacy app's setup.js:
         the html panel markup may materialize after this script runs). */
      var el = document.getElementById("br-start");
      if (el) { fn(el); return; }
      if (tries++ > 150) return; /* markup never appeared: stay honest */
      window.setTimeout(poll, 200);
    })();
  }

  function csrfHeaders() {
    var port = location.port || "8000";
    var m = document.cookie.match(new RegExp("(?:^|; )splunkweb_csrf_token_" + port + "=([^;]*)")) ||
            document.cookie.match(/(?:^|; )splunkweb_csrf_token_(\d+)=([^;]*)/);
    var key = m ? (m.length === 3 ? m[2] : m[1]) : "";
    return { "X-Requested-With": "XMLHttpRequest", "X-Splunk-Form-Key": key };
  }

  function setStatus(root, kind, icon, text) {
    var el = root.querySelector("#br-start-status");
    if (!el) return;
    el.className = "br-status br-" + kind;
    el.innerHTML = '<span class="br-icon">' + esc(icon) + "</span><span>" + esc(text) + "</span>";
  }

  function selectedNames(root) {
    var names = [];
    var boxes = root.querySelectorAll("input.br-idxcheck:checked");
    for (var i = 0; i < boxes.length; i++) names.push(boxes[i].value);
    return names;
  }

  function updateSummary(root) {
    var el = root.querySelector("#br-start-summary");
    var n = selectedNames(root).length;
    if (el) {
      el.textContent = n === 1 ? "1 index selected" : n + " indexes selected";
    }
    var cta = root.querySelector("#br-start-cta");
    if (cta) cta.disabled = (n === 0);
    var fb = root.querySelector("#br-start-fallback");
    if (fb) {
      var q = "| brstart indexes=" + (n ? selectedNames(root).join(",") : "");
      fb.href = "/app/search/search?q=" + encodeURIComponent(q);
    }
  }

  function renderList(root, rows) {
    var list = root.querySelector("#br-start-list");
    if (!list) return;
    if (!rows.length) {
      list.innerHTML = '<div class="br-muted">No index on this instance carries legacy ' +
        '(GUID-less) bucket directories right now — there is nothing to migrate. ' +
        'dbinspect lists loaded buckets; the CLI filesystem scan stays authoritative.</div>';
      updateSummary(root);
      return;
    }
    var html = "";
    for (var i = 0; i < rows.length; i++) {
      var name = rows[i].index;
      var n = rows[i].legacy_buckets;
      html += '<label class="br-idxrow">' +
        '<input type="checkbox" class="br-idxcheck" value="' + esc(name) + '" />' +
        '<span class="br-mono">' + esc(name) + "</span>" +
        '<span class="br-count">' + esc(n) + (n === 1 ? " legacy bucket" : " legacy buckets") + "</span>" +
        "</label>";
    }
    list.innerHTML = html;
    var boxes = list.querySelectorAll("input.br-idxcheck");
    for (var j = 0; j < boxes.length; j++) {
      boxes[j].addEventListener("change", function () { updateSummary(root); });
    }
    updateSummary(root);
  }

  function jobState(sid, done, fail) {
    /* GET /search/jobs/{sid} -> entries[0].content.dispatchState (DONE = finished).
       REST API tutorial "Creating searches using the REST API": poll the job. */
    var tries = 0;
    (function poll() {
      restGet(JOBS + "/" + encodeURIComponent(sid) + "?output_mode=json", function (j, err) {
        if (err) { fail(err); return; }
        /* Lab proof (p1 Splunk 9.4.16): job status returns `entry` singular where docs show `entries`; accept both. */
        var arr = j && (j.entry || j.entries);
        var st = arr && arr[0] && arr[0].content ? arr[0].content.dispatchState : null;
        if (st === "DONE") { done(); return; }
        /* FAILED is terminal too (lab-proven p1 9.4.16: a parse error ends the
           job in ms) — report it honestly instead of polling to the budget. */
        if (st === "FAILED") {
          fail("search job " + sid + " ended in state FAILED — check" +
               " <SPLUNK_HOME>/var/log/splunk/search_messages.log for the" +
               " dispatch error");
          return;
        }
        if (tries++ > 119) { fail("search job " + sid + " did not finish within ~60 s"); return; }
        window.setTimeout(poll, 500);
      });
    })();
  }

  function restGet(url, cb) {
    fetch(url, { credentials: "same-origin", headers: csrfHeaders() })
      .then(function (resp) {
        var ct = resp.headers.get("content-type") || "";
        if (resp.redirected || ct.indexOf("json") < 0) {
          cb(null, "session expired or non-JSON answer — reload the page / sign in again");
          return;
        }
        if (!resp.ok) { cb(null, "HTTP " + resp.status + " from " + url); return; }
        return resp.json().then(function (j) { cb(j, null); });
      })
      .catch(function (e) { cb(null, String(e && e.message || e)); });
  }

  function postJob(spl, cb) {
    /* POST /search/jobs with the search parameter -> {sid} (docs cited above).
       Form-encoded body + the lab-proved XHR CSRF headers. */
    var body = new URLSearchParams();
    body.append("search", spl);
    body.append("output_mode", "json"); // Splunk 9.4 defaults to text/xml; request JSON explicitly (lab-proven p1)
    /* v1.3.1 (review MINOR): dbinspect quirk (repo-documented, live-verified on
       Splunk 9.2/9.4 lab boxes): queries must be index-scoped and ALL-TIME or
       rows vanish — pin the window explicitly (earliest_time=0&latest_time=now,
       matching rest_csv() in bin/bucket_roller.sh). Harmless for the | brstart
       dispatch (maxinputs=0 command search consumes no events). */
    body.append("earliest_time", "0");
    body.append("latest_time", "now");
    var h = csrfHeaders();
    h["Content-Type"] = "application/x-www-form-urlencoded";
    h["Accept"] = "application/json";
    fetch(JOBS, {
      method: "POST", credentials: "same-origin", headers: h, body: body.toString()
    }).then(function (resp) {
      var ct = resp.headers.get("content-type") || "";
      if (resp.redirected || ct.indexOf("json") < 0) {
        cb(null, "session expired or non-JSON answer — reload the page / sign in again");
        return;
      }
      return resp.json().then(function (j) {
        if (!resp.ok) {
          /* Splunk error shape: {"messages":[{"type":"ERROR","text":"..."}]} */
          var m0 = j && j.messages && j.messages[0];
          var msg = (m0 && (m0.text || m0.type)) || ("HTTP " + resp.status);
          cb(null, String(msg));
          return;
        }
        cb(j && j.sid ? j : null, j && j.sid ? null : "no sid in job-creation response");
      });
    }).catch(function (e) { cb(null, String(e && e.message || e)); });
  }

  function showJobStatus(root, sid) {
    jobState(sid, function () {
      /* GET /search/jobs/{sid}/results?output_mode=json — the CSC's single
         status row (header line status,detail is the column names). */
      restGet(JOBS + "/" + encodeURIComponent(sid) + "/results?output_mode=json&count=10",
        function (j, err) {
          if (err) { setStatus(root, "fail", "(x)", "Status unavailable: " + err); return; }
          var rows = j && j.results ? j.results : [];
          if (!rows.length) {
            setStatus(root, "warn", "(!)",
              "The search job finished but returned no status row — check the search job " +
              "and the launcher log under $SPLUNK_HOME/var/log/bucket_roller for details.");
            return;
          }
          var r = rows[0];
          var detail = r.detail || "(no detail)";
          if (r.status === "launched") {
            setStatus(root, "ok", "(ok)", "launched: " + detail);
          } else if (r.status === "refused") {
            setStatus(root, "fail", "(x)", "refused: " + detail);
          } else {
            setStatus(root, "warn", "(!)", (r.status || "?") + ": " + detail);
          }
        });
    }, function (err) {
      setStatus(root, "fail", "(x)", "Dispatch problem: " + err);
    });
  }

  function init(root) {
    /* 1) load the candidate list */
    setStatus(root, "info", "(i)", "Loading migration candidates from dbinspect...");
    postJob(DBINSPECT_SPL, function (j, err) {
      if (err) {
        root.querySelector("#br-start-list").innerHTML =
          '<div class="br-status br-fail"><span class="br-icon">(x)</span>' +
          "<span>Could not load the candidate list: " + esc(err) + "</span></div>";
        return;
      }
      jobState(j.sid, function () {
        restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=500",
          function (res, rerr) {
            if (rerr) {
              root.querySelector("#br-start-list").innerHTML =
                '<div class="br-status br-fail"><span class="br-icon">(x)</span>' +
                "<span>Could not load the candidate list: " + esc(rerr) + "</span></div>";
              return;
            }
            renderList(root, (res && res.results) || []);
            setStatus(root, "info", "(i)", "Pick the indexes to migrate, then start. " +
              "The run stops Splunk mid-way and survives the restart by design.");
          });
      }, function (err) {
        root.querySelector("#br-start-list").innerHTML =
          '<div class="br-status br-fail"><span class="br-icon">(x)</span>' +
          "<span>Could not load the candidate list: " + esc(err) + "</span></div>";
      });
    });

    /* 2) the ONE red CTA: dispatch | brstart indexes=<csv> */
    var cta = root.querySelector("#br-start-cta");
    cta.disabled = true;
    cta.addEventListener("click", function () {
      var names = selectedNames(root);
      if (!names.length) {
        setStatus(root, "warn", "(!)", "Select at least one index first.");
        return;
      }
      cta.disabled = true;
      setStatus(root, "info", "(i)", "Dispatching | brstart indexes=" + names.join(",") + " ...");
      postJob("| brstart indexes=" + names.join(","), function (j, err) {
        if (err) {
          setStatus(root, "fail", "(x)", "Dispatch failed: " + err);
          cta.disabled = false;
          return;
        }
        showJobStatus(root, j.sid);
        /* keep the button busy until the job reports back */
        window.setTimeout(function () { cta.disabled = selectedNames(root).length === 0; }, 15000);
      });
    });

    updateSummary(root);
  }

  ready(function (root) { init(root); });
})();