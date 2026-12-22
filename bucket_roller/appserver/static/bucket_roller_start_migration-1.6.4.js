/* calaguard · bucket_roller — "Start Migration" view logic (v1.6.4).
 *
 * v1.6.3 SINGLE-INDEX ENFORCEMENT (owner order post-truncation-incident:
 * "only allow the migration of ONE index at a time"): the candidate list is
 * SINGLE-select (radio inputs, name=br-idx — checking a second moves the
 * selection, never two), selectedNames() can never return >1, and the
 * summary says "one index per run by design". The SERVER enforces the same
 * rule (brstart mode=session / brcapture refuse multi-index argv) — the UI
 * is not the trust boundary. Step 2's verdict rendering also surfaces the
 * v1.6.3 partial-capture FAIL rows (a requested index with 0 PRE rows).
 *
 * v1.5.5 (customer incident 2026-12-22, bn747t): init() binds ALL click
 * handlers FIRST (each null-guarded) before the candidate-list dispatch —
 * v1.5.4 bound them LAST, after an unguarded #br-start-cta deref, so any
 * throw/missing element there killed every handler binding silently (dead
 * "Test ingestion now" button, clean console). ready() now reports an
 * expired poll budget visibly instead of dying silently.
 *
 * v1.5.0 adds the SESSION MODE flow (zero credentials): step 1 dispatches
 * the brcapture PRE-capture pipeline (| dbinspect ... | brcapture ... |
 * collect) as the logged-in user's session and then | brstart ...
 * mode=session (detached rename-only spawn); step 2 dispatches the brverify
 * POST-verify pipeline. Both commands make NO network call — the dbinspect
 * rows arrive on their stdin because splunkd ran dbinspect server-side AS
 * THIS USER; that is the whole channel. See the session section in the view.
 *
 * LOADING MECHANISM (Splunk docs): inline <script> tags in Simple XML <html>
 * panels are stripped by the sanitizer (live-verified on the legacy app line,
 * Splunk 9.2.1). The documented way to run custom JS in a Simple XML view is
 * the root-element `script` attribute:
 *   Simple XML Reference (help.splunk.com, <dashboard>/<form> root element):
 *   "script — Comma-separated list of custom .js files to load. The files
 *    must be in a folder or subfolder of the appserver/static directory."
 * Hence: <form ... script="bucket_roller_start_migration-1.6.4.js"> and this file
 * at appserver/static/bucket_roller_start_migration-1.6.4.js.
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

  /* v1.6.4: scan/bind replace the one-shot ready() poll — Simple XML can
   * re-render the html panel AFTER this script first runs, replacing the
   * DOM nodes and silently wiping one-shot binds (the dead-button class,
   * lab-proven on p1, evidence 165-form-vs-dashboard-verdict.txt). The
   * MutationObserver in boot() re-binds whenever #br-start re-materializes;
   * the per-node data-br-bound guard keeps binding idempotent. */
  function bind(root) {
    if (root.getAttribute("data-br-bound") === "1") return;
    root.setAttribute("data-br-bound", "1");
    init(root);
  }

  function scan() {
    var el = document.getElementById("br-start");
    if (el) bind(el);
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
    /* v1.6.3: ONE index per run by design — the radio markup already makes
     * this structural; the cap is the belt to the server-side braces. */
    return names.slice(0, 1);
  }

  var sessionBusy = false;   /* v1.5.0: a session action is in flight */
  /* v1.5.0: the index(es) step 1 captured + renamed. Step 2 verifies THESE —
   * the legacy list above only offers indexes carrying GUID-LESS bucket dirs,
   * and the session rename CONSUMES exactly those (GUID appended), so after
   * step 1 the index legitimately disappears from the list and could never be
   * re-picked for step 2. Mirrored in sessionStorage so a page reload /
   * reconnect during the restart window does not lose the transaction. */
  var sessionSelection = [];
  try { sessionSelection = JSON.parse(window.sessionStorage.getItem("br_session_selection") || "[]"); } catch (e) { sessionSelection = []; }
  function rememberSession(names) {
    sessionSelection = names.slice();
    try { window.sessionStorage.setItem("br_session_selection", JSON.stringify(sessionSelection)); } catch (e) { /* private mode etc. */ }
  }
  function forgetSession() {
    sessionSelection = [];
    try { window.sessionStorage.removeItem("br_session_selection"); } catch (e) { /* ignore */ }
  }

  function updateSummary(root) {
    var el = root.querySelector("#br-start-summary");
    var n = selectedNames(root).length;
    if (el) {
      el.textContent = n === 1
        ? "1 index selected — one index per run by design"
        : "0 indexes selected — one index per run by design";
    }
    var cta = root.querySelector("#br-start-cta");
    if (cta) cta.disabled = (n === 0);
    /* v1.5.0: the session-mode buttons act on the SAME selection; they stay
       disabled while a session action is in flight (sessionBusy). Step 2 also
       stays enabled once step 1 has run (sessionSelection) — after the rename
       the index no longer appears in the legacy list, so the CURRENT
       selection may legitimately be empty (p1 lab truth, gate G2). */
    var s1 = root.querySelector("#br-session-start");
    var s2 = root.querySelector("#br-session-verify");
    if (s1) s1.disabled = sessionBusy || (n === 0);
    if (s2) s2.disabled = sessionBusy || (n === 0 && sessionSelection.length === 0);
    var fb = root.querySelector("#br-start-fallback");
    if (fb) {
      var q = "| brstart indexes=" + (n ? selectedNames(root).join(",") : "");
      fb.href = "/app/search/search?q=" + encodeURIComponent(q);
    }
  }

  function listFail(root, msg) {
    /* v1.5.5: honest candidate-list failure — guarded, never throws, never
     * takes the (already bound) click handlers down with it. */
    var list = root.querySelector("#br-start-list");
    if (!list) return;
    list.innerHTML =
      '<div class="br-status br-fail"><span class="br-icon">(x)</span>' +
      "<span>Could not load the candidate list: " + esc(msg) + "</span></div>";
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
      /* v1.6.3: SINGLE-select — radio inputs sharing name=br-idx; checking
       * a second index MOVES the selection (never two). */
      html += '<label class="br-idxrow">' +
        '<input type="radio" name="br-idx" class="br-idxcheck" value="' + esc(name) + '" />' +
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

  function jobState(sid, done, fail, onState) {
    /* GET /search/jobs/{sid} -> entries[0].content.dispatchState (DONE = finished).
       REST API tutorial "Creating searches using the REST API": poll the job.
       v1.5.2 (lab incident 2026-12-21, p1): optional onState(state) fires ONLY on
       dispatchState TRANSITIONS (QUEUED -> PARSING -> RUNNING -> DONE), never on
       every poll — a deadlocked search queue parks jobs in QUEUED and the user
       deserves feedback instead of silence. Existing 3-arg call sites unaffected. */
    var tries = 0;
    var lastState = null;
    (function poll() {
      restGet(JOBS + "/" + encodeURIComponent(sid) + "?output_mode=json", function (j, err) {
        if (err) { fail(err); return; }
        /* Lab proof (p1 Splunk 9.4.16): job status returns `entry` singular where docs show `entries`; accept both. */
        var arr = j && (j.entry || j.entries);
        var st = arr && arr[0] && arr[0].content ? arr[0].content.dispatchState : null;
        if (st && onState && st !== lastState) { lastState = st; onState(st); }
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
    /* v1.5.2 (lab incident 2026-12-21, p1): POST /search/jobs via splunkweb can
       HANG — the job never reaches splunkd (deadlocked search queue) and without
       a client-side timeout the button sat on "Running…" forever. Abort after
       30 s and name the suspect. AbortController guard: browsers without it keep
       the pre-v1.5.2 behaviour byte-for-byte. */
    var ctrl = typeof AbortController === "function" ? new AbortController() : null;
    var timer = window.setTimeout(function () { if (ctrl) ctrl.abort(); }, 30000);
    var opts = {
      method: "POST", credentials: "same-origin", headers: h, body: body.toString()
    };
    if (ctrl) opts.signal = ctrl.signal;
    fetch(JOBS, opts).then(function (resp) {
      window.clearTimeout(timer);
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
    }).catch(function (e) {
      window.clearTimeout(timer);
      if (e && e.name === "AbortError") {
        cb(null, "server did not answer within 30 s — splunkweb/splunkd may be wedged; " +
                 "check the node (splunk status, splunkd.log)");
        return;
      }
      cb(null, String(e && e.message || e));
    });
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

  /* ======================================================================
   * v1.5.0 SESSION MODE (zero credentials) — step 1: PRE capture + session
   * rename; step 2: POST verify. Channel: every search step runs as the
   * logged-in user's session (the dbinspect pipeline below executes
   * server-side as this user); the brcapture/brverify commands make NO
   * network call and hold NO credential. Brand: aubergine interface buttons;
   * the red migration CTA stays this view's ONE accent.
   * ==================================================================== */

  var SESSION_SOURCETYPE = "bucket_roller:session_snapshot";

  function dbinspectPipeline(names, tail) {
    /* Mirrors v1.4.0's exact dbinspect query (take_eventcount_snapshot in
     * bin/bucket_roller.sh) as a search pipeline. rec_index rides along
     * because `collect` RENAMES a result field named `index` on metadata
     * collision (the census rec_index pattern). */
    return "| dbinspect index=" + names.join(",") +
      " | eval local=replace(bucketId,\"^[^~]+~([0-9]+)~.*\",\"\\\\1\")" +
      " | eval rec_index=mvindex(split(bucketId,\"~\"),0)" +
      " | table rec_index,bucketId,startEpoch,local,eventCount,state,path" +
      " | " + tail;
  }

  function sessionRunId() {
    /* Deterministic per invocation: UTC timestamp to the millisecond. */
    return "run_" + new Date().toISOString().replace(/[^0-9A-Za-z]/g, "");
  }

  function setSessionStatus(root, kind, icon, text) {
    var el = root.querySelector("#br-session-status");
    if (!el) return;
    el.className = "br-status br-" + kind;
    el.innerHTML = '<span class="br-icon">' + esc(icon) + "</span><span>" + esc(text) + "</span>";
  }

  function confirmIndexedCapture(root, names, runId, tries) {
    /* If `collect` consumed the rows, the capture job's results come back
     * EMPTY — confirm the capture through the index instead (the rows land
     * as sourcetype bucket_roller:session_snapshot). Bounded poll; the
     * timeout is honest ("pending — check the audit log"), never a guess. */
    /* Explicit `search ` prefix — lab truth (p1 bisect, Splunk 9.4.16,
     * 2026-12-21): the REST /search/jobs dispatch REJECTS a bare
     * field-start search ("Unknown search command 'index'"); a leading
     * `search ` fixes it. Pipe-leading pipelines are unaffected. */
    var spl = "search index=bucket_roller sourcetype=" + SESSION_SOURCETYPE +
      " run_id=" + runId + " earliest=0 | stats count as n";
    postJob(spl, function (j, err) {
      if (err) {
        setSessionStatus(root, "warn", "(!)",
          "Capture dispatched (run_id=" + runId + ") but the index confirmation " +
          "failed: " + err + " — check the SESSION_CAPTURE audit line below.");
        sessionBusy = false; updateSummary(root);
        return;
      }
      jobState(j.sid, function () {
        restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=10",
          function (res, rerr) {
            var rows = (res && res.results) || [];
            var n = rows.length ? parseInt(rows[0].n, 10) : 0;
            if (rerr || !rows.length || !(n > 0)) {
              if (tries > 0) {
                window.setTimeout(function () { confirmIndexedCapture(root, names, runId, tries - 1); }, 2000);
                return;
              }
              setSessionStatus(root, "warn", "(!)",
                "Capture dispatched (run_id=" + runId + "); the index confirmation is still pending — " +
                "check the SESSION_CAPTURE audit line below or search " + SESSION_SOURCETYPE + ".");
              sessionBusy = false; updateSummary(root);
              return;
            }
            setSessionStatus(root, "ok", "(ok)",
              "PRE captured: " + n + " bucket rows indexed (run_id=" + runId + ").");
            sessionBusy = false; updateSummary(root);
          });
      }, function (err2) {
        setSessionStatus(root, "warn", "(!)",
          "Capture dispatched (run_id=" + runId + "); index confirmation problem: " + err2);
        sessionBusy = false; updateSummary(root);
      });
    });
  }

  function launchSessionRename(root, names) {
    /* The detached spawn: | brstart indexes=<csv> mode=session — validates,
     * tests the run lock, spawns bucket_roller.sh --session detached (survives
     * the splunkd restart by design). */
    var spl = "| brstart indexes=" + names.join(",") + " mode=session";
    postJob(spl, function (j, err) {
      if (err) {
        setSessionStatus(root, "fail", "(x)", "Session rename dispatch failed: " + err);
        sessionBusy = false; updateSummary(root);
        return;
      }
      jobState(j.sid, function () {
        restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=10",
          function (res, rerr) {
            var rows = (res && res.results) || [];
            if (!rerr && rows.length) {
              var r = rows[0];
              if (r.status === "launched") {
                setSessionStatus(root, "ok", "(ok)",
                  "launched: " + (r.detail || "") + " — Splunk now stops for the rename window; " +
                  "this browser will drop and reconnect. After SPLUNK_START appears in the timeline, run step 2 (Verify).");
              } else if (r.status === "refused") {
                setSessionStatus(root, "fail", "(x)", "rename refused: " + (r.detail || "(no detail)"));
              } else {
                setSessionStatus(root, "warn", "(!)", (r.status || "?") + ": " + (r.detail || ""));
              }
            } else {
              setSessionStatus(root, "warn", "(!)",
                "Session rename dispatched but the status line is unavailable" +
                (rerr ? " (" + rerr + ")" : "") + " — splunkd may already be restarting; " +
                "after the reconnect, watch the timeline below (SPLUNK_STOP → SPLUNK_START).");
            }
            sessionBusy = false; updateSummary(root);
          });
      }, function (err2) {
        /* Transport failure while polling: most likely splunkd is already in
         * the restart window (the spawn survives it) — honest uncertainty,
         * never a fabricated launched/refused. */
        setSessionStatus(root, "warn", "(!)",
          "Session rename dispatched; status unknown (" + err2 + ") — splunkd may be " +
          "restarting already. After the reconnect, watch the timeline below.");
        sessionBusy = false; updateSummary(root);
      });
    });
  }

  function sessionStart(root) {
    var names = selectedNames(root);
    if (!names.length) {
      setSessionStatus(root, "warn", "(!)", "Select at least one index first (the list above).");
      return;
    }
    rememberSession(names);   /* step 2 verifies THESE after the rename consumes their legacy dirs */
    sessionBusy = true; updateSummary(root);
    var runId = sessionRunId();
    setSessionStatus(root, "info", "(i)",
      "Step 1/2 — capturing PRE eventcounts for the selected index as your session (run_id=" + runId + ")…");
    var spl = dbinspectPipeline(names,
      "brcapture indexes=" + names.join(",") + " run_id=" + runId +
      " | collect index=bucket_roller sourcetype=" + SESSION_SOURCETYPE);
    postJob(spl, function (j, err) {
      if (err) {
        setSessionStatus(root, "fail", "(x)", "PRE capture dispatch failed: " + err);
        sessionBusy = false; updateSummary(root);
        return;
      }
      jobState(j.sid, function () {
        restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=5000",
          function (res, rerr) {
            var rows = (res && res.results) || [];
            if (!rerr && rows.length && rows[0].status === "refused") {
              setSessionStatus(root, "fail", "(x)", "capture refused: " + (rows[0].detail || "(no detail)"));
              sessionBusy = false; updateSummary(root);
              return;
            }
            if (!rerr && rows.length && typeof rows[0].run_id !== "undefined") {
              /* collect passed the rows through — status straight from them. */
              setSessionStatus(root, "ok", "(ok)",
                "PRE captured: " + rows.length + " bucket rows (run_id=" + rows[0].run_id + ") — launching the session rename…");
              launchSessionRename(root, names);
              return;
            }
            /* rows empty/consumed by collect: confirm via the index. */
            setSessionStatus(root, "info", "(i)",
              "PRE capture dispatched — confirming in the index…");
            confirmIndexedCapture(root, names, runId, 5);
          });
      }, function (err2) {
        setSessionStatus(root, "fail", "(x)", "PRE capture job problem: " + err2);
        sessionBusy = false; updateSummary(root);
      });
    });
  }

  function sessionVerify(root) {
    var names = selectedNames(root);
    var viaSession = false;
    if (!names.length && sessionSelection.length) {
      /* The rename consumed the legacy dirs, so step 1's index no longer
       * appears in the list — verify step 1's transaction instead. */
      names = sessionSelection.slice();
      viaSession = true;
    }
    if (!names.length) {
      setSessionStatus(root, "warn", "(!)", "Select the index(es) to verify first (the list above).");
      return;
    }
    sessionBusy = true; updateSummary(root);
    setSessionStatus(root, "info", "(i)",
      "Step 2/2 — verifying as your session (POST dbinspect vs the latest incomplete PRE run" +
      (viaSession ? " for step 1's index(es) " + names.join(", ") + " — the rename consumed their legacy dirs, so they no longer appear in the list" : "") + ")…");
    var spl = dbinspectPipeline(names, "brverify indexes=" + names.join(","));
    postJob(spl, function (j, err) {
      if (err) {
        setSessionStatus(root, "fail", "(x)", "Verify dispatch failed: " + err);
        sessionBusy = false; updateSummary(root);
        return;
      }
      jobState(j.sid, function () {
        restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=5000",
          function (res, rerr) {
            if (rerr) {
              setSessionStatus(root, "fail", "(x)", "Verify results unavailable: " + rerr);
              sessionBusy = false; updateSummary(root);
              return;
            }
            var rows = (res && res.results) || [];
            if (!rows.length) {
              setSessionStatus(root, "warn", "(!)",
                "Verify finished but returned no rows — check the search job / audit log.");
              sessionBusy = false; updateSummary(root);
              return;
            }
            if (rows[0].status === "refused") {
              setSessionStatus(root, "fail", "(x)", "verify refused: " + (rows[0].detail || "(no detail)"));
              sessionBusy = false; updateSummary(root);
              return;
            }
            /* v1.6.3: brverify emits verdict=FAIL rows for partial-capture
             * (a requested index contributed 0 PRE rows — empty index or
             * input truncation). They FAIL the verdict and their reason is
             * surfaced here, never a silent PASS on a captured subset. */
            var tally = { MATCH: 0, NOTE: 0, MISMATCH: 0, MISSING: 0, FAIL: 0 };
            var partialDetails = [];
            for (var i = 0; i < rows.length; i++) {
              if (typeof tally[rows[i].verdict] !== "undefined") tally[rows[i].verdict]++;
              if (rows[i].verdict === "FAIL" && rows[i].detail) partialDetails.push(rows[i].detail);
            }
            var verdict = (tally.MISMATCH + tally.MISSING + tally.FAIL) > 0 ? "FAIL" : "PASS";
            setSessionStatus(root, verdict === "PASS" ? "ok" : "fail",
              verdict === "PASS" ? "(ok)" : "(x)",
              "verified — verdict " + verdict + ": MATCH=" + tally.MATCH +
              " · NOTE=" + tally.NOTE + " (legacy hot buckets, never FAIL) · MISMATCH=" + tally.MISMATCH +
              " · MISSING=" + tally.MISSING +
              (tally.FAIL > 0 ? " · PARTIAL-CAPTURE=" + tally.FAIL : "") +
              ". PARITY_DETAIL statements are in the audit log — see Movements/Parity." +
              (partialDetails.length ? " " + partialDetails.join(" ") : ""));
            forgetSession();   /* transaction complete — step 2 is done */
            sessionBusy = false; updateSummary(root);
          });
      }, function (err2) {
        setSessionStatus(root, "fail", "(x)", "Verify job problem: " + err2);
        sessionBusy = false; updateSummary(root);
      });
    });
  }

  /* ======================================================================
   * v1.5.0 INGESTION SELF-TEST (zero credentials) — "Test ingestion now".
   * Dispatches | brprobe (preflight checks + writes ONE INGEST_PROBE audit
   * line), renders the check rows, then CONFIRMS IN THE LOGGED-IN USER'S
   * SESSION that the marker line reached index=bucket_roller (bounded ~240s
   * auto-rechecks for monitor latency). No credentials anywhere: brprobe runs
   * as the splunk user (filesystem stat + local `splunk btool` + its own
   * script), and the confirmation search runs as THIS user via the same-origin
   * REST dispatch above. The marker is matched JS-side (substring of the
   * detail field) — robust to Splunk tokenizing the hyphenated node GUID
   * inside it, and independent of the job time window.
   * ==================================================================== */

  var probeBusy = false;

  function setProbeStatus(root, kind, icon, text) {
    var el = root.querySelector("#br-probe-status");
    if (!el) return;
    el.className = "br-status br-" + kind;
    el.innerHTML = '<span class="br-icon">' + esc(icon) + "</span><span>" + esc(text) + "</span>";
  }

  function reenableProbe(root) {
    var b = root.querySelector("#br-probe-run");
    if (b) b.disabled = false;
  }

  function renderProbeRows(root, rows) {
    var box = root.querySelector("#br-probe-results");
    if (!box) return;
    if (!rows.length) { box.style.display = "none"; return; }
    var html = '<div class="br-muted" style="margin-bottom:6px">Preflight checks (brprobe) — each row names the exact fix command on FAIL:</div>';
    for (var i = 0; i < rows.length; i++) {
      var r = rows[i];
      var st = String(r.status || "?").toUpperCase();
      var cls = st === "OK" ? "ok" : (st === "FAIL" ? "fail" : "warn");
      var icon = st === "OK" ? "(ok)" : (st === "FAIL" ? "(x)" : "(!)");
      html += '<div class="br-probe-row">' +
        '<span class="br-probe-check">' + esc(r.check || "?") + "</span>" +
        '<span class="br-probe-st ' + cls + '">' + icon + " " + esc(st) + "</span>" +
        '<span class="br-probe-detail">' + esc(r.detail || "") + "</span>" +
        "</div>";
    }
    box.innerHTML = html;
    box.style.display = "block";
  }

  function extractMarker(rows) {
    for (var i = 0; i < rows.length; i++) {
      if (rows[i].check === "probe_write") {
        var m = /marker=(\S+)/.exec(rows[i].detail || "");
        if (m) return m[1];
      }
    }
    return "";
  }

  function preflightFailNames(rows) {
    var bad = [];
    for (var i = 0; i < rows.length; i++) {
      if (String(rows[i].status || "").toUpperCase() === "FAIL") bad.push(rows[i].check);
    }
    return bad;
  }

  function confirmIngestion(root, marker, tries, hadFails) {
    /* Verify in the logged-in user's session: the probe line must appear as
     * index=bucket_roller sourcetype=bucket_roller:audit action=INGEST_PROBE.
     * Bounded auto-rechecks (~3s x `tries`) for monitor latency. The marker is
     * matched JS-side; the search is all-time (postJob pins earliest_time=0)
     * with newest-first sort, so this probe's line (the newest marker) is the
     * match regardless of the window. */
    /* Explicit `search ` prefix — same lab truth as the capture confirm
     * (p1 bisect 2026-12-21: bare field-start searches are rejected by the
     * REST dispatch with "Unknown search command 'index'"). */
    /* `fields ...` is LOAD-BEARING, not cosmetic (p1 lab truth, gate G3,
     * 2026-12-21): Splunk's search optimizer (transforms CAN_OPTIMIZE=True)
     * MATERIALIZES an extracted field only where the SPL references it. The
     * action=INGEST_PROBE filter references `action`, but nothing referenced
     * `detail` — so rows[i].detail was undefined on every event and the
     * marker match could NEVER hit, no matter how fast visibility was. Any
     * SPL here that consumes an extracted field must name it (fields/eval/
     * where) or the optimizer drops it. */
    var spl = "search index=bucket_roller sourcetype=bucket_roller:audit action=INGEST_PROBE" +
      " | sort - _time | fields action detail _time host sourcetype";
    /* v1.5.5: same exit-path contract as probeRun — a synchronous throw out
     * of postJob must also clear probeBusy + reenable (all async exits below
     * already do). Timings/verdicts unchanged. */
    try {
      postJob(spl, function (j, err) {
        if (err) {
          setProbeStatus(root, "warn", "(!)",
            "Probe line written, but the ingestion confirmation search failed: " + err +
            " — re-run Test ingestion, or check index=bucket_roller action=INGEST_PROBE manually.");
          probeBusy = false; reenableProbe(root);
          return;
        }
        jobState(j.sid, function () {
          restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=100",
            function (res, rerr) {
              var rows = (res && res.results) || [];
              var hit = null;
              for (var i = 0; i < rows.length; i++) {
                if ((rows[i].detail || "").indexOf(marker) >= 0) { hit = rows[i]; break; }
              }
              if (hit) {
                setProbeStatus(root, "ok", "(ok)",
                  "Ingestion CONFIRMED in your session — the probe line reached index=bucket_roller. " +
                  "_time=" + (hit._time || "?") + " · host=" + (hit.host || "?") +
                  " · sourcetype=" + (hit.sourcetype || "?") + " · marker=" + marker +
                  ". The audit path (file → monitor stanza → index → search) works on this node.");
                probeBusy = false; reenableProbe(root);
                return;
              }
              if (tries > 0) {
                window.setTimeout(function () { confirmIngestion(root, marker, tries - 1, hadFails); }, 3000);
                return;
              }
              /* Timeout: written but not visible in ~240s. Two honest branches
               * (p1 lab truth, Splunk 9.4.16, gates G3/G4): preflight FAILED -> the
               * monitor config is the suspect (restart forces the reload); all
               * checks OK -> the config IS right and search VISIBILITY simply
               * lags ingestion on a sparse/idle index (hot-bucket flush cycling;
               * lab-observed up to ~300 s) -> wait and re-run. Never a fabricated PASS. */
              if (hadFails) {
                setProbeStatus(root, "fail", "(x)",
                  "Ingestion NOT confirmed within ~240s — the probe line was written to the audit log " +
                  "but has not appeared in index=bucket_roller yet, and a preflight row above is FAIL. " +
                  "Fix the failing check first (its detail names the exact command); if the config is " +
                  "now correct, note that a running splunkd does NOT pick up regenerated monitor " +
                  "stanzas — restart splunkd to force the reload, then re-run Test ingestion.");
              } else {
                setProbeStatus(root, "fail", "(x)",
                  "Ingestion NOT confirmed within ~240s — the probe line was written and EVERY preflight " +
                  "check is OK, so the monitor config is right. On a sparse/idle index, search " +
                  "visibility can lag ingestion by a couple of minutes (hot-bucket flush cycling; " +
                  "lab-observed up to ~300 s on the idle p1 node): wait " +
                  "another ~60 s and " +
                  "re-run Test ingestion. If it still fails, check index=bucket_roller " +
                  "sourcetype=bucket_roller:audit action=INGEST_PROBE manually.");
              }
              probeBusy = false; reenableProbe(root);
            });
        }, function (err2) {
          setProbeStatus(root, "warn", "(!)",
            "Probe line written; ingestion confirmation job problem: " + err2 +
            " — check index=bucket_roller action=INGEST_PROBE manually.");
          probeBusy = false; reenableProbe(root);
        });
      });
    } catch (e) {
      setProbeStatus(root, "warn", "(!)",
        "Probe line written; ingestion confirmation dispatch raised: " + String(e && e.message || e) +
        " — check index=bucket_roller action=INGEST_PROBE manually.");
      probeBusy = false; reenableProbe(root);
    }
  }

  function probeRun(root) {
    if (probeBusy) return;
    probeBusy = true;
    var b = root.querySelector("#br-probe-run");
    if (b) b.disabled = true;
    setProbeStatus(root, "info", "(i)", "Running ingestion preflight + writing a probe line…");
    var box = root.querySelector("#br-probe-results");
    if (box) { box.style.display = "none"; box.innerHTML = ""; }
    /* v1.5.5 (customer incident 2026-12-22, bn747t): EVERY exit path must
     * clear probeBusy + reenable the button. All async exits below already
     * do; the missing class was a SYNCHRONOUS throw out of postJob (e.g. a
     * browser without URLSearchParams) — it left probeBusy stuck true and
     * the button disabled forever, reading as a dead button, clean console. */
    try {
      postJob("| brprobe", function (j, err) {
        if (err) {
          setProbeStatus(root, "fail", "(x)", "brprobe dispatch failed: " + err);
          probeBusy = false; reenableProbe(root);
          return;
        }
        jobState(j.sid, function () {
          restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=50",
            function (res, rerr) {
              if (rerr) {
                setProbeStatus(root, "fail", "(x)", "brprobe results unavailable: " + rerr);
                probeBusy = false; reenableProbe(root);
                return;
              }
              var rows = (res && res.results) || [];
              renderProbeRows(root, rows);
              if (!rows.length) {
                setProbeStatus(root, "warn", "(!)", "brprobe returned no rows — check the search job.");
                probeBusy = false; reenableProbe(root);
                return;
              }
              var fails = preflightFailNames(rows);
              var marker = extractMarker(rows);
              if (!marker) {
                /* The probe line was NOT written (probe_write failed or absent):
                 * nothing to confirm. Name the failing check(s) + fix. */
                setProbeStatus(root, fails.length ? "fail" : "warn",
                  fails.length ? "(x)" : "(!)",
                  (fails.length ? "Preflight FAIL on " + fails.join(", ") + " — " : "brprobe did not write a probe line — ") +
                  "see the rows above for the exact fix command(s); re-run after fixing.");
                probeBusy = false; reenableProbe(root);
                return;
              }
              if (fails.length) {
                setProbeStatus(root, "info", "(i)",
                  "Preflight FAIL on " + fails.join(", ") + " (see rows) — probe line written; " +
                  "confirming ingestion anyway…");
              } else {
                setProbeStatus(root, "info", "(i)",
                  "Preflight OK — probe line written; confirming it reached index=bucket_roller in " +
                  "your session (~240s)…");
              }
              confirmIngestion(root, marker, 80, fails.length > 0);  /* ~240s bounded (80 x 3s) */
            });
        }, function (err2) {
          setProbeStatus(root, "fail", "(x)", "brprobe job problem: " + err2);
          probeBusy = false; reenableProbe(root);
        }, function (st) {
          /* v1.5.2 (lab incident 2026-12-21, p1): the node's search queue can be
             deadlocked (base_max_searches slots exhausted by zombie QUEUED/PARSING
             jobs) — the probe job then parks in QUEUED and silent polling read as
             "the button does nothing". Surface the state on transitions. */
          if (st === "QUEUED" || st === "PARSING") {
            setProbeStatus(root, "warn", "(!)",
              "search job dispatched but " + st + " behind other searches" +
              " (dispatchState=" + st + ") — node may cap concurrent searches;" +
              " close extra bucket_roller tabs");
          }
        });
      });
    } catch (e) {
      setProbeStatus(root, "fail", "(x)", "brprobe dispatch raised: " + String(e && e.message || e));
      probeBusy = false; reenableProbe(root);
    }
  }

  function init(root) {
    /* v1.5.5 (customer incident 2026-12-22, bn747t): bind ALL click handlers
     * FIRST, each null-guarded. v1.5.4 bound them LAST — after an unguarded
     * `cta.disabled = true` deref of #br-start-cta and after dispatch code
     * that can throw — so any throw/missing element before step 4 killed
     * every handler binding silently (dead "Test ingestion now" button,
     * clean console). The candidate list now loads AFTER binding and may
     * fail honestly without preventing any handler binding. */

    /* 1) the ONE red CTA: dispatch | brstart indexes=<csv> */
    var cta = root.querySelector("#br-start-cta");
    if (cta) {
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
    }

    /* 2) v1.5.0 session-mode buttons (same selection; aubergine interface
     *    actions — the red CTA above stays the view's ONE accent). */
    var scta = root.querySelector("#br-session-start");
    if (scta) scta.addEventListener("click", function () { sessionStart(root); });
    var vcta = root.querySelector("#br-session-verify");
    if (vcta) vcta.addEventListener("click", function () { sessionVerify(root); });

    /* 3) v1.5.0 ingestion self-test (aubergine interface button; NOT tied to
     *    the index selection — the probe takes no arguments and proves the
     *    audit-ingestion path for the whole node). */
    var pcta = root.querySelector("#br-probe-run");
    if (pcta) pcta.addEventListener("click", function () { probeRun(root); });

    updateSummary(root);   /* every deref inside is null-guarded */

    /* 4) load the candidate list LAST — any failure renders an honest fail
     *    message into #br-start-list (guarded) and never unbinds the above. */
    setStatus(root, "info", "(i)", "Loading migration candidates from dbinspect...");
    try {
      postJob(DBINSPECT_SPL, function (j, err) {
        if (err) { listFail(root, err); return; }
        jobState(j.sid, function () {
          restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=500",
            function (res, rerr) {
              if (rerr) { listFail(root, rerr); return; }
              renderList(root, (res && res.results) || []);
              setStatus(root, "info", "(i)", "Pick the indexes to migrate, then start. " +
                "The run stops Splunk mid-way and survives the restart by design.");
            });
        }, function (err2) { listFail(root, err2); });
      });
    } catch (e) {
      listFail(root, String(e && e.message || e));
    }
  }

  /* v1.6.4 DUAL-BIND (idempotent): splunkjs/ready! AND plain DOMContentLoaded,
   * plus a MutationObserver so a Simple XML re-render of the html panel can
   * never leave the buttons unbound (lab-proven root cause C, evidence 165). */
  var brBooted = false;
  function boot() {
    if (brBooted) return;
    brBooted = true;
    scan();
    if (window.MutationObserver) {
      new MutationObserver(scan).observe(document.body, { childList: true, subtree: true });
    }
    window.setTimeout(function () {
      var el = document.getElementById("br-start");
      if (el && el.getAttribute("data-br-bound") !== "1") bind(el);
      if (!el) {
        var st = document.getElementById("br-start-status");
        if (st) {
          st.className = "br-status br-fail";
          st.innerHTML = '<span class="br-icon">(x)</span><span>view markup never ' +
            "materialized — use the SPL fallback anchor on this page</span>";
        } else if (window.console && window.console.warn) {
          window.console.warn("bucket_roller: #br-start never materialized — " +
            "use the SPL fallback anchor on this page");
        }
      }
    }, 30000);
  }
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", boot);
  } else {
    boot();
  }
  if (typeof window.require === "function") {
    try {
      window.require(["splunkjs/ready!"], function () { boot(); }, function () { boot(); });
    } catch (e) { /* the DOMContentLoaded path already covers binding */ }
  }
})();