/* calaguard · bucket_roller — "Start Migration" view logic (v1.7.0).
 *
 * v1.7.0 ONE BUTTON (owner order 2026-12-22, verbatim: "I WANT ONLY ONE
 * BUTTON, AND IT HAS TO DO ALL THE THINGS"): this view has EXACTLY ONE action
 * button — the red CTA "Migrate selected index — capture, rename, verify".
 * One click orchestrates the whole zero-credential session flow:
 *   step 1  PRE capture as the logged-in user's session (dbinspect pipeline
 *           -> brcapture -> collect into index=bucket_roller as
 *           bucket_roller:eventcount phase=PRE — INDEX-RESIDENT parity,
 *           owner: "PARITY DATA HAVE TO LIVE IN THE INDEX SO IT DOESNT MATTER
 *           IF THE APP GETS REPLACED"),
 *   step 2  | brstart indexes=<idx> mode=session — the detached rename-only
 *           spawn (stops Splunk, renames, restarts; survives the window),
 *   step 3  WATCH — the POST verify runs AUTOMATICALLY after the restart
 *           (saved search bucket_roller_auto_verify, every 5 min, zero
 *           credentials: brpendingcount gate -> brverify indexes=auto ->
 *           verdict + POST rows collected into the index). This page polls
 *           the audit index for SPLUNK_START / SESSION_VERIFY of THIS run_id
 *           and renders the verdict when it lands — NO second click.
 * The old full-mode red CTA dispatch and the two session step buttons are
 * GONE from the UI: full mode is CLI-only (and refuses without management
 * credentials — the parity guard, sh + brstart). The ingestion self-test
 * stays available as SPL (| brprobe). Session SPL fallbacks stay as text.
 *
 * v1.6.3 SINGLE-INDEX ENFORCEMENT (owner order post-truncation-incident:
 * "only allow the migration of ONE index at a time"): the candidate list is
 * SINGLE-select (radio inputs, name=br-idx), selectedNames() can never
 * return >1; the SERVER enforces the same rule (brstart mode=session /
 * brcapture refuse multi-index argv) — the UI is not the trust boundary.
 *
 * v1.5.5 lesson kept: init() binds ALL click handlers FIRST (null-guarded)
 * before the candidate-list dispatch; a list failure can never unbind them.
 *
 * LOADING MECHANISM (Splunk docs): inline <script> tags in Simple XML <html>
 * panels are stripped by the sanitizer (live-verified on the legacy app line,
 * Splunk 9.2.1). The documented way to run custom JS in a Simple XML view is
 * the root-element `script` attribute:
 *   Simple XML Reference (help.splunk.com, <dashboard>/<form> root element):
 *   "script — Comma-separated list of custom .js files to load. The files
 *    must be in a folder or subfolder of the appserver/static directory."
 * Hence: <dashboard ... script="bucket_roller_start_migration-1.7.0.js"> and
 * this file at appserver/static/bucket_roller_start_migration-1.7.0.js.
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
 * Brand rules honored: ONE accent-red CTA per view (#d8232a) — now the ONLY
 * action button; every warning or failed state pairs an icon with a word,
 * never red alone; calm voice.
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

  /* v1.7.0 ONE-BUTTON flight state: a click is in flight (capture -> rename
   * -> watch). Mirrored in sessionStorage so a page reload / reconnect
   * during the restart window resumes the WATCH instead of losing the
   * transaction (the rename itself survives detached by design). */
  var flightBusy = false;
  var flight = null;
  try { flight = JSON.parse(window.sessionStorage.getItem("br_one_flight") || "null"); } catch (e) { flight = null; }
  function rememberFlight(f) {
    flight = f;
    try { window.sessionStorage.setItem("br_one_flight", JSON.stringify(f)); } catch (e) { /* private mode etc. */ }
  }
  function forgetFlight() {
    flight = null;
    try { window.sessionStorage.removeItem("br_one_flight"); } catch (e) { /* ignore */ }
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
    if (cta) cta.disabled = flightBusy || (n === 0);
    var fb = root.querySelector("#br-start-fallback");
    if (fb) {
      var q = "| brstart indexes=" + (n ? selectedNames(root).join(",") : "") + " mode=session";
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
       v1.5.2: optional onState(state) fires ONLY on dispatchState TRANSITIONS. */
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
    /* dbinspect quirk (repo-documented, live-verified): queries must be
       index-scoped and ALL-TIME or rows vanish — pin the window explicitly
       (earliest_time=0&latest_time=now). Harmless for command searches. */
    body.append("earliest_time", "0");
    body.append("latest_time", "now");
    var h = csrfHeaders();
    h["Content-Type"] = "application/x-www-form-urlencoded";
    h["Accept"] = "application/json";
    /* v1.5.2: POST /search/jobs via splunkweb can HANG (deadlocked search
       queue) — abort after 30 s and name the suspect. */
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

  /* ======================================================================
   * v1.7.0 ONE-BUTTON SESSION FLOW (zero credentials) — capture -> rename
   * -> automatic-verify watch. Channel: every search step runs as the
   * logged-in user's session (the dbinspect pipeline executes server-side
   * as this user); brcapture/brstart make NO network call and hold NO
   * credential. The POST verify is the scheduler's job (saved search
   * bucket_roller_auto_verify) — this page only WATCHES for its verdict.
   * ==================================================================== */

  /* v1.7.0 UNIFIED index-resident parity contract: PRE rows collect as
   * bucket_roller:eventcount phase=PRE (pre-1.7.0 session_snapshot rows keep
   * rendering in the Parity view — read-only back-compat). */
  var SESSION_SOURCETYPE = "bucket_roller:eventcount";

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

  function newRunId() {
    /* Deterministic per invocation: UTC timestamp to the millisecond. */
    return "run_" + new Date().toISOString().replace(/[^0-9A-Za-z]/g, "");
  }

  function endFlight(root) {
    flightBusy = false;
    forgetFlight();
    updateSummary(root);
  }

  function confirmIndexedCapture(root, names, runId, tries) {
    /* If `collect` consumed the rows, the capture job's results come back
     * EMPTY — confirm the capture through the index instead (rows land as
     * sourcetype bucket_roller:eventcount phase=PRE with run_id). Bounded
     * poll; the timeout is honest, never a guess. Explicit `search ` prefix
     * (p1 REST-dispatch truth: bare field-start searches are rejected). */
    var spl = "search index=bucket_roller sourcetype=" + SESSION_SOURCETYPE +
      " phase=PRE run_id=" + runId + " earliest=0 | stats count as n";
    postJob(spl, function (j, err) {
      if (err) {
        setStatus(root, "warn", "(!)",
          "Capture dispatched (run_id=" + runId + ") but the index confirmation " +
          "failed: " + err + " — check the SESSION_CAPTURE audit line below.");
        endFlight(root);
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
              setStatus(root, "warn", "(!)",
                "Capture dispatched (run_id=" + runId + "); the index confirmation is still pending — " +
                "check the SESSION_CAPTURE audit line below or search " + SESSION_SOURCETYPE + " phase=PRE.");
              endFlight(root);
              return;
            }
            setStatus(root, "ok", "(ok)",
              "PRE captured: " + n + " bucket rows indexed (run_id=" + runId + ").");
            launchRename(root, names, runId);
          });
      }, function (err2) {
        setStatus(root, "warn", "(!)",
          "Capture dispatched (run_id=" + runId + "); index confirmation problem: " + err2);
        endFlight(root);
      });
    });
  }

  function launchRename(root, names, runId) {
    /* Step 2: | brstart indexes=<csv> mode=session — validates, tests the run
     * lock, spawns bucket_roller.sh --session detached (survives the splunkd
     * restart by design). */
    setStatus(root, "info", "(i)",
      "Step 2/3 — launching the detached session rename for " + names.join(", ") + "…");
    var spl = "| brstart indexes=" + names.join(",") + " mode=session";
    postJob(spl, function (j, err) {
      if (err) {
        setStatus(root, "fail", "(x)", "Session rename dispatch failed: " + err);
        endFlight(root);
        return;
      }
      jobState(j.sid, function () {
        restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=10",
          function (res, rerr) {
            var rows = (res && res.results) || [];
            if (!rerr && rows.length) {
              var r = rows[0];
              if (r.status === "launched") {
                setStatus(root, "info", "(i)",
                  "launched: " + (r.detail || "") + " — server restarting; verify runs " +
                  "automatically; watch here. The rename window drops this browser for ~a minute; " +
                  "the run survives it by design.");
                startWatch(root, names, runId);
                return;
              }
              if (r.status === "refused") {
                setStatus(root, "fail", "(x)", "rename refused: " + (r.detail || "(no detail)"));
                endFlight(root);
                return;
              }
              setStatus(root, "warn", "(!)", (r.status || "?") + ": " + (r.detail || ""));
              endFlight(root);
              return;
            }
            /* Status line unavailable: most likely splunkd is already in the
             * restart window (the spawn survives it) — honest uncertainty,
             * never a fabricated launched/refused; keep watching. */
            setStatus(root, "warn", "(!)",
              "Session rename dispatched but the status line is unavailable" +
              (rerr ? " (" + rerr + ")" : "") + " — splunkd may already be restarting; " +
              "verify runs automatically; watch here (timeline below: SPLUNK_STOP → SPLUNK_START).");
            startWatch(root, names, runId);
          });
      }, function (err2) {
        /* Transport failure while polling: splunkd may already be restarting. */
        setStatus(root, "warn", "(!)",
          "Session rename dispatched; status unknown (" + err2 + ") — splunkd may be " +
          "restarting already. Verify runs automatically; watch here.");
        startWatch(root, names, runId);
      });
    });
  }

  /* Step 3 WATCH: poll the audit index (as the logged-in user's session) for
   * THIS run's automatic-verify verdict. Cadence 15 s, budget ~30 min
   * (restart ~1 min + scheduler tick <=5 min + ingestion lag on a sparse
   * index). Honest states along the way: server back (SPLUNK_START), stale
   * warning (AUTO_VERIFY_STALE), verdict (SESSION_VERIFY with this run_id),
   * budget exhausted (named, with the manual fallback — never a fake PASS). */
  var WATCH_SPL =
    "search index=bucket_roller sourcetype=bucket_roller:audit " +
    "(action=SESSION_VERIFY OR action=SPLUNK_START OR action=AUTO_VERIFY_STALE) " +
    "earliest=0 | sort - _time | fields action detail _time";

  function parseVerifyDetail(detail) {
    var v = /verdict=(PASS|FAIL)/.exec(detail || "");
    var t = {};
    ["scoped", "matched", "mismatched", "missing", "note"].forEach(function (k) {
      var m = new RegExp(k + "=(\\d+)").exec(detail || "");
      t[k] = m ? m[1] : "?";
    });
    return { verdict: v ? v[1] : null, tallies: t };
  }

  function startWatch(root, names, runId) {
    var tries = 0;
    var announcedBack = false;
    var started = (flight && flight.started) || Date.now();
    setStatus(root, "info", "(i)",
      "Step 3/3 — server restarting; verify runs automatically; watch here. " +
      "The bucket_roller_auto_verify saved search verifies this run every 5 min after the restart " +
      "(zero credentials) — no second click needed. Run_id=" + runId + ".");
    (function poll() {
      postJob(WATCH_SPL, function (j, err) {
        if (err) {
          /* splunkd down in the restart window is EXPECTED — keep watching. */
          if (tries++ > 119) { watchTimeout(root, names, runId); return; }
          window.setTimeout(poll, 15000);
          return;
        }
        jobState(j.sid, function () {
          restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=200",
            function (res, rerr) {
              var rows = (res && res.results) || [];
              var verify = null, stale = null, back = false;
              for (var i = 0; i < rows.length; i++) {
                var r = rows[i];
                var d = r.detail || "";
                if (r.action === "SESSION_VERIFY" && d.indexOf("run_id=" + runId) >= 0) { verify = d; break; }
                if (r.action === "AUTO_VERIFY_STALE" && d.indexOf("run_id=" + runId) >= 0) { stale = d; }
                if (r.action === "SPLUNK_START" && Date.parse(r._time) >= started - 120000) { back = true; }
              }
              if (verify) {
                var p = parseVerifyDetail(verify);
                var ok = p.verdict === "PASS";
                setStatus(root, ok ? "ok" : "fail", ok ? "(ok)" : "(x)",
                  "verified AUTOMATICALLY — verdict " + (p.verdict || "?") +
                  ": MATCH=" + p.tallies.matched + " · NOTE=" + p.tallies.note +
                  " (legacy hot buckets, never FAIL) · MISMATCH=" + p.tallies.mismatched +
                  " · MISSING=" + p.tallies.missing +
                  " · scoped=" + p.tallies.scoped + " (run_id=" + runId + "). " +
                  "No second click was needed. Full index-resident proofs: Parity view " +
                  "(PRE/POST eventcounts + per-bucket verdicts + cross-peer replica parity).");
                endFlight(root);
                return;
              }
              if (stale) {
                setStatus(root, "warn", "(!)",
                  "Automatic verify has not completed this run within 30 min (AUTO_VERIFY_STALE): " +
                  stale + " — check the scheduler (saved search bucket_roller_auto_verify) / splunkd.");
              } else if (back && !announcedBack) {
                announcedBack = true;
                setStatus(root, "info", "(i)",
                  "Server is back (SPLUNK_START) — the automatic verify runs on the next scheduler tick " +
                  "(<=5 min) plus ingestion lag; watching for the verdict (run_id=" + runId + ")…");
              }
              if (tries++ > 119) { watchTimeout(root, names, runId); return; }
              window.setTimeout(poll, 15000);
            });
        }, function (err2) {
          if (tries++ > 119) { watchTimeout(root, names, runId); return; }
          window.setTimeout(poll, 15000);
        });
      });
    })();
  }

  function watchTimeout(root, names, runId) {
    setStatus(root, "warn", "(!)",
      "No automatic verdict within ~30 min (run_id=" + runId + ") — the verify may still be pending " +
      "(scheduler every 5 min + ingestion lag on a sparse index). Check the Parity view and the " +
      "bucket_roller_auto_verify saved search; manual fallback: `br_verify(" + names.join(",") + ")` " +
      "in the Search app (same zero-credential channel). Nothing was fabricated — this is an honest timeout.");
    endFlight(root);
  }

  function migrateSelected(root) {
    /* The ONE red CTA: capture -> rename -> watch (all zero-credential). */
    var names = selectedNames(root);
    if (!names.length) {
      setStatus(root, "warn", "(!)", "Select an index first (the list above).");
      return;
    }
    if (flightBusy) return;
    flightBusy = true; updateSummary(root);
    var runId = newRunId();
    rememberFlight({ names: names, runId: runId, started: Date.now() });
    setStatus(root, "info", "(i)",
      "Step 1/3 — capturing PRE eventcounts for " + names.join(", ") +
      " as your session (run_id=" + runId + ")…");
    var spl = dbinspectPipeline(names,
      "brcapture indexes=" + names.join(",") + " run_id=" + runId +
      " | collect index=bucket_roller sourcetype=" + SESSION_SOURCETYPE);
    postJob(spl, function (j, err) {
      if (err) {
        setStatus(root, "fail", "(x)", "PRE capture dispatch failed: " + err);
        endFlight(root);
        return;
      }
      jobState(j.sid, function () {
        restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=5000",
          function (res, rerr) {
            var rows = (res && res.results) || [];
            if (!rerr && rows.length && rows[0].status === "refused") {
              setStatus(root, "fail", "(x)", "capture refused: " + (rows[0].detail || "(no detail)"));
              endFlight(root);
              return;
            }
            if (!rerr && rows.length && typeof rows[0].run_id !== "undefined") {
              /* collect passed the rows through — status straight from them. */
              setStatus(root, "ok", "(ok)",
                "PRE captured: " + rows.length + " bucket rows (run_id=" + rows[0].run_id + ") — launching the session rename…");
              launchRename(root, names, runId);
              return;
            }
            /* rows empty/consumed by collect: confirm via the index. */
            setStatus(root, "info", "(i)", "PRE capture dispatched — confirming in the index…");
            confirmIndexedCapture(root, names, runId, 5);
          });
      }, function (err2) {
        setStatus(root, "fail", "(x)", "PRE capture job problem: " + err2);
        endFlight(root);
      });
    });
  }

  function init(root) {
    /* Bind ALL click handlers FIRST (null-guarded) — the v1.5.5 lesson. */

    /* The ONE action button: capture -> rename -> automatic-verify watch. */
    var cta = root.querySelector("#br-start-cta");
    if (cta) {
      cta.addEventListener("click", function () { migrateSelected(root); });
    }

    updateSummary(root);   /* every deref inside is null-guarded */

    /* Resume an in-flight watch after a reload/reconnect in the restart
     * window (the detached rename survives it; the transaction must not be
     * lost). The rename consumed the legacy dirs, so the captured index no
     * longer appears in the list — the watch names it from the flight. */
    if (flight && flight.runId && flight.names && flight.names.length) {
      flightBusy = true; updateSummary(root);
      setStatus(root, "info", "(i)",
        "Resuming the watch for run_id=" + flight.runId + " (" + flight.names.join(", ") +
        ") — the page reloaded during the restart window; verify runs automatically; watch here.");
      startWatch(root, flight.names, flight.runId);
    }

    /* Load the candidate list LAST — any failure renders an honest fail
     * message into #br-start-list (guarded) and never unbinds the above. */
    if (!flightBusy) {
      setStatus(root, "info", "(i)", "Loading migration candidates from dbinspect...");
    }
    try {
      postJob(DBINSPECT_SPL, function (j, err) {
        if (err) { listFail(root, err); return; }
        jobState(j.sid, function () {
          restGet(JOBS + "/" + encodeURIComponent(j.sid) + "/results?output_mode=json&count=500",
            function (res, rerr) {
              if (rerr) { listFail(root, rerr); return; }
              renderList(root, (res && res.results) || []);
              if (!flightBusy) {
                setStatus(root, "info", "(i)",
                  "Pick the index to migrate, then click the ONE button — it captures PRE, renames " +
                  "(server restarts ~a minute), and the verify runs automatically; watch here. " +
                  "One index per run — stage further indexes sequentially.");
              }
            });
        }, function (err2) { listFail(root, err2); });
      });
    } catch (e) {
      listFail(root, String(e && e.message || e));
    }
  }

  /* v1.6.4 DUAL-BIND (idempotent): splunkjs/ready! AND plain DOMContentLoaded,
   * plus a MutationObserver so a Simple XML re-render of the html panel can
   * never leave the button unbound (lab-proven root cause C, evidence 165). */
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
