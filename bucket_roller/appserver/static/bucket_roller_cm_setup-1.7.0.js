/* calaguard · bucket_roller — "CM Setup" view logic (v1.7.0).
 *
 * v1.6.4 DUAL-BIND + RE-RENDER SURVIVAL (root cause C, lab-proven on p1
 * 9.4.16, evidence 165-form-vs-dashboard-verdict.txt): Simple XML re-renders
 * the <html> panel AFTER the script= asset first executes, REPLACING the DOM
 * nodes — a one-shot bind silently loses every listener (the dead-button
 * class, clean console). Handlers now bind via BOTH splunkjs/ready! AND plain
 * DOMContentLoaded (idempotent boot guard), and a MutationObserver re-binds
 * whenever the view wrapper re-materializes (per-node data-br-bound guard).
 * A visible muted no-JS fallback block in the view names the manual paths
 * and the console-404 check for this file (bucket_roller_cm_setup-1.7.0.js).
 *
 * v1.6.3: Test connection / Poll CM now (and Save/Clear) handlers are bound
 * UNCONDITIONALLY at init, each null-guarded — no early return can skip a
 * binding (the dead-button class). The status watch renders every terminal
 * state incl. no-migration-scope (frozen PRE proof set empty) and surfaces
 * failing status reads instead of silent "polling". Proof scope is the
 * FROZEN PRE bucket set of this node's session runs; br_scope=all adds the
 * separate live cluster census in CM Proof.
 *
 * Stores the cluster-manager connection so the opt-in replication poller
 * (bin/cm_replication_poll.py) can run every check automatically. The
 * password is WRITE-ONLY: this file never renders, logs, echoes or stores
 * it anywhere after the Save POST — the status surface shows user@host only.
 *
 * v1.6.2 (owner complaint: "you don't even tell me if connection succeeded"):
 * the status line shows TWO facts — storage (ok) AND the live connection
 * verdict the handler now returns on save: (ok) with the authenticated
 * user + Splunk version, or (warn)/(fail) with a reason CODE only
 * (http-401/http-403/http-<code>/timeout/dns/tls/conn-refused — never the
 * secret). "Test connection" re-runs the same verdict against the STORED
 * credential via GET ?action=test (no password needed, none in the URL).
 * On a successful save the handler also kicks ONE immediate poll — the
 * views fill within about a minute instead of waiting for the 5-min tick.
 * "Poll CM now" (POST action=poll) triggers one detached run on demand and
 * watches GET status (~3 s, bounded ~90 s, AbortController) for the verdict.
 * The GET status renders FOUR distinct states from the poller's status file
 * (var/lib/bucket-roller/cm_poll_status.json) + the inputs-mtime restart
 * heuristic: not-configured / stored-pending-first-poll / ok(+counts) /
 * warn-fail+reason — plus input-not-loaded(restart) when inputs.conf is
 * newer than splunkd's start. Never an ambiguous silence.
 *
 * LOADING MECHANISM (same contract as bucket_roller_start_migration-1.7.0.js):
 * inline <script> in Simple XML <html> panels is stripped by the sanitizer;
 * the documented way is the root-element `script=` attribute (Simple XML
 * Reference, <dashboard> root: "comma-separated list of custom .js files ...
 * in appserver/static"), and the root must be <dashboard> — a <form> root
 * without a <fieldset> preloaded but never executed the asset (lab finding
 * 2026-12-20, Splunk 9.4.16). Hence bucket_roller_cm_setup.xml carries
 * script="bucket_roller_cm_setup-1.7.0.js" and the form is JS-generated DOM.
 *
 * DISPATCH MECHANISM (same-origin Splunk REST, lab-proved CSRF contract —
 * citations as in bucket_roller_start_migration-1.7.0.js):
 *   - Splunk Web exposes REST through /en-US/splunkd/__raw/... (plain
 *     /services/... 404s under the locale prefix).
 *   - The app's custom endpoint: /servicesNS/nobody/bucket_roller/
 *     br_cm_credentials (default/restmap.conf [script:brcmcreds];
 *     REST API User Manual "Namespace": shared app resources use `nobody`).
 *     POST saves (cm_url, cm_user, password as form args — the password
 *     travels in the POST BODY, never in a URL) and returns stored=true
 *     PLUS the masked live connection verdict; GET returns masked status
 *     only, GET ?action=test re-tests the stored credential (masked
 *     verdict), DELETE clears. Admin-only capability enforced by splunkd.
 *   - CSRF: a non-GET through /splunkd/__raw as an XHR needs
 *     X-Splunk-Form-Key equal to the splunkweb_csrf_token_<port> cookie
 *     (lab-proved against appserver mrsparkle checkRequestForValidFormKey).
 *   - Server side, the handler stores the password through Splunk's NATIVE
 *     storage/passwords endpoint with the requesting admin's session —
 *     splunkd encrypts it ($7$) itself; ciphertext only at rest (lab-proved
 *     on p1 9.4.16, cred-proof evidence 2026-12-22).
 *
 * Brand: ONE accent-red CTA (Save); Test connection and Clear are aubergine
 * interface fill. Calm, precise voice; warnings pair an icon with a word.
 */
(function () {
  "use strict";

  var RAW = "/en-US/splunkd/__raw";
  var NS = RAW + "/servicesNS/nobody/bucket_roller";
  var EP = NS + "/br_cm_credentials";

  function esc(s) {
    return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;");
  }

  /* v1.6.4: scan/bind replace the one-shot ready() poll — see the header
   * (re-render survival). The bounded failure message survives: if the
   * wrapper never materializes, say so where the user can see it. */
  function bind(root) {
    if (root.getAttribute("data-br-bound") === "1") return;
    root.setAttribute("data-br-bound", "1");
    init(root);
  }

  function scan() {
    var el = document.getElementById("br-cmsetup");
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
    var el = root.querySelector("#br-cmsetup-status");
    if (!el) return;
    el.style.display = "flex";
    el.className = "br-status br-" + kind;
    el.innerHTML = '<span class="br-icon">' + esc(icon) + "</span><span>" + esc(text) + "</span>";
  }

  /* v1.6.2: two facts, each with icon + word — storage AND connection. */
  function setStatusFacts(root, kind, facts) {
    var el = root.querySelector("#br-cmsetup-status");
    if (!el) return;
    el.style.display = "flex";
    el.className = "br-status br-" + kind;
    el.innerHTML = facts.map(function (f) {
      return '<span class="br-fact"><span class="br-icon">' + esc(f.icon) +
        "</span><span>" + esc(f.text) + "</span></span>";
    }).join("");
  }

  /* The connection verdict -> icon + word + calm text. Reason codes only;
   * 401/403 = the CM refused the credential (fail); network/TLS/other codes
   * = could not verify right now (warn) — the credential stays stored. */
  function connFact(c, pollStarted) {
    if (c && c.ok) {
      return { kind: "ok", icon: "(ok)", text: "connection: " + c.detail +
        (pollStarted ? " — first check started now; views fill within about a minute."
                     : " Checks run automatically every 5 minutes.") };
    }
    if (c) {
      var refused = c.reason === "http-401" || c.reason === "http-403";
      return { kind: refused ? "fail" : "warn",
        icon: refused ? "(fail)" : "(warn)",
        text: "connection: " + c.reason + (refused
          ? " — the CM refused this credential; re-save with the correct password."
          : " — the CM could not be verified right now (it may be down). The credential stays stored; checks retry every 5 minutes.") };
    }
    return { kind: "ok", icon: "(i)",
      text: 'connection: not tested yet — press "Test connection". Checks run automatically every 5 minutes.' };
  }

  function buildForm(root) {
    var form = root.querySelector("#br-cmsetup-form");
    if (!form) return null;
    form.className = "";
    form.innerHTML =
      '<label class="br-field"><span>CM base URL</span>' +
      '<input type="text" id="br-cm-url" placeholder="https://cm.example.com:8089" autocomplete="off" /></label>' +
      '<label class="br-field"><span>Username</span>' +
      '<input type="text" id="br-cm-user" placeholder="admin" autocomplete="off" /></label>' +
      '<label class="br-field"><span>Password</span>' +
      '<input type="password" id="br-cm-pass" autocomplete="new-password" /></label>';
    var actions = root.querySelector("#br-cmsetup-actions");
    if (actions) actions.style.display = "flex";
    return {
      url: root.querySelector("#br-cm-url"),
      user: root.querySelector("#br-cm-user"),
      pass: root.querySelector("#br-cm-pass"),
      save: root.querySelector("#br-cmsetup-save"),
      test: root.querySelector("#br-cmsetup-test"),
      poll: root.querySelector("#br-cmsetup-poll"),
      clear: root.querySelector("#br-cmsetup-clear")
    };
  }

  /* v1.6.2 four-state connection fact from the GET status (poller status
   * file + saved_ts + the inputs-mtime restart heuristic), or the live
   * verdict from save / action=test. States: not-configured (handled by
   * renderStatus), stored-pending-first-poll, ok, warn/fail-reason,
   * input-not-loaded(restart). */
  function stateFact(j) {
    if (j.connection) return connFact(j.connection, j.poll_started);
    var lp = j.last_poll;
    var noVerdict = !lp || lp.ok === null || lp.ok === undefined;
    if (lp && lp.reason === "no-migration-evidence") {
      return { kind: "ok", icon: "(i)",
        text: "connection: no migration evidence on this node — index=bucket_roller carries no GUID_RENAME / SESSION_RUN / SESSION_CAPTURE / SESSION_VERIFY audit rows. Run a migration (Start Migration) first; for the live cluster census set br_scope=all on the poller stanza." };
    }
    if (lp && lp.reason === "no-migration-scope") {
      return { kind: "ok", icon: "(i)",
        text: "connection: no migration scope on this node yet — the proof panels cover the audit-evidenced indexes (session run files enrich the frozen PRE set). Run a session migration (Start Migration) first, or set br_scope=all on the poller stanza for the live cluster census." };
    }
    if (j.inputs_restart_needed && noVerdict) {
      return { kind: "warn", icon: "(warn)", isRestart: true,
        text: "connection: automatic poller not loaded — inputs.conf changed after splunkd started; restart splunkd to load the automatic checks." };
    }
    if (j.pending || noVerdict) {
      if (lp && lp.reason === "wrong-home") {
        return { kind: "warn", icon: "(warn)",
          text: "connection: SPLUNK_HOME mismatch — the poller resolved a different home than the service environment; check the env / restart splunkd." };
      }
      return { kind: "ok", icon: "(i)",
        text: "connection: stored — first check running/pending (≤1 min with the immediate poll after a successful save; otherwise the next 5-minute tick)." };
    }
    if (lp.ok === true) {
      var c = lp.counts || {};
      var counts = (c.buckets !== undefined)
        ? " — buckets=" + c.buckets + " replicated=" + c.replicated + " indexes=" + c.indexes : "";
      if (lp.scope === "audit") {
        return { kind: "ok", icon: "(ok)",
          text: "connection: ok — the proof covers the audit-evidenced indexes renamed on this node (no session run files; instance-GUID identity)" + counts + ". Checks run every 5 minutes." };
      }
      var runs = (lp.run_ids && lp.run_ids.length)
        ? " Frozen PRE set of run(s) " + lp.run_ids.join(", ") + "; new buckets are not part of this proof." : "";
      return { kind: "ok", icon: "(ok)",
        text: "connection: ok — the proof counter covers the audit-evidenced frozen PRE bucket set" + counts + "." + runs + " Checks run every 5 minutes." };
    }
    return connFact({ ok: false, reason: lp.reason || "unknown" }, false);
  }

  function renderStatus(root, j) {
    if (j && j.stored && j.masked) {
      var c = stateFact(j);
      var facts = [
        { icon: "(ok)", text: "storage: " + j.masked +
          " — stored encrypted by Splunk, never displayed again." },
        { icon: c.icon, text: c.text }
      ];
      if (j.inputs_restart_needed && !c.isRestart) {
        facts.push({ icon: "(warn)", text: "automatic checks: inputs.conf changed after splunkd started — restart splunkd to load the poller." });
      }
      if (j.home_note && c.text.indexOf("SPLUNK_HOME mismatch") === -1) {
        facts.push({ icon: "(warn)", text: "home resolution: " + j.home_note });
      }
      setStatusFacts(root, c.kind, facts);
    } else {
      setStatus(root, "ok", "(i)", "not configured — no CM credential stored on this node. Save a credential here to enable the automatic checks; every other view keeps running in your logged-in session.");
    }
  }

  function addFact(root, icon, text) {
    var el = root.querySelector("#br-cmsetup-status");
    if (!el) return;
    var span = document.createElement("span");
    span.className = "br-fact";
    span.innerHTML = '<span class="br-icon">' + esc(icon) + "</span><span>" + esc(text) + "</span>";
    el.appendChild(span);
  }

  /* v1.6.3: ONE null-guarded busy-toggle for every action button — no deref
   * of a missing element can throw (the dead-button class). */
  function setBusy(f, on) {
    if (f.save) f.save.disabled = on;
    if (f.clear) f.clear.disabled = on;
    if (f.test) f.test.disabled = on;
    if (f.poll) f.poll.disabled = on;
  }

  /* v1.6.2 "Poll CM now": POST action=poll spawns ONE detached poller run
   * and returns immediately; watch the status file (GET status every ~3 s,
   * bounded ~90 s, AbortController) for the verdict — never a fake success. */
  var watchCtl = null;

  function watchPoll(root, triggerTs) {
    if (watchCtl) { try { watchCtl.abort(); } catch (e) { /* already settled */ } }
    var deadline = Date.now() + 90000;
    function tick() {
      if (Date.now() > deadline) {
        setStatus(root, "ok", "(i)", "Poll still running — status will update when it finishes; the Replication and CM Proof panels refresh automatically.");
        return;
      }
      watchCtl = new AbortController();
      fetch(EP + "?output_mode=json", {
        headers: { "X-Requested-With": "XMLHttpRequest" },
        signal: watchCtl.signal
      }).then(function (r) { return r.json(); }).then(function (j) {
        var lp = j.last_poll;
        if (lp && lp.ok !== null && lp.ok !== undefined && lp.ts >= triggerTs - 2) {
          renderStatus(root, j);
          addFact(root, "(i)", "Replication and CM Proof panels now reflect this poll — refresh them if your browser has not auto-refreshed.");
          return;
        }
        window.setTimeout(tick, 3000);
      }).catch(function (e) {
        if (e && e.name === "AbortError") return;
        /* v1.6.3: never silent "polling" — surface a failing status read
         * while the watch keeps retrying (the poll runs server-side). */
        setStatus(root, "warn", "(warn)", "Status read failed (" +
          String(e && e.message || e) + ") — retrying every 3 s; the poll runs server-side and the panels refresh once ingested.");
        window.setTimeout(tick, 3000);
      });
    }
    tick();
  }

  function pollNow(root, f) {
    if (busy) return;
    busy = true;
    setBusy(f, true);
    setStatus(root, "ok", "(…)", "Polling the CM now — one detached run started; watching for the verdict…");
    var xhr = new XMLHttpRequest();
    xhr.open("POST", EP, true);
    var h = csrfHeaders();
    xhr.setRequestHeader("X-Requested-With", h["X-Requested-With"]);
    xhr.setRequestHeader("X-Splunk-Form-Key", h["X-Splunk-Form-Key"]);
    xhr.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
    xhr.onreadystatechange = function () {
      if (xhr.readyState !== 4) return;
      busy = false;
      setBusy(f, false);
      var j = {};
      try { j = JSON.parse(xhr.responseText); } catch (e) { /* handled below */ }
      if (xhr.status === 200 && j.started) {
        watchPoll(root, j.ts || Date.now() / 1000);
      } else {
        setStatus(root, "fail", "(x)", (j && j.error) ? j.error :
          "Poll trigger failed (HTTP " + xhr.status + ").");
      }
    };
    xhr.send("output_mode=json&action=poll");
  }

  var busy = false;

  function refresh(root, f) {
    var xhr = new XMLHttpRequest();
    xhr.open("GET", EP + "?output_mode=json", true);
    xhr.setRequestHeader("X-Requested-With", "XMLHttpRequest");
    xhr.onreadystatechange = function () {
      if (xhr.readyState !== 4) return;
      if (xhr.status === 200) {
        var j = {};
        try { j = JSON.parse(xhr.responseText); } catch (e) { /* honest fallback below */ }
        renderStatus(root, j);
        if (j.cm_url && f.url && !f.url.value) f.url.value = j.cm_url;
        if (j.cm_user && f.user && !f.user.value) f.user.value = j.cm_user;
        /* The password field stays EMPTY by design — write-only. */
      } else {
        setStatus(root, "fail", "(x)", "Could not read credential status (HTTP " + xhr.status + "). " +
          "Saving still works; reload to retry the status read.");
      }
    };
    xhr.send();
  }

  function save(root, f) {
    if (busy) return;
    if (!f.url || !f.user || !f.pass) {
      setStatus(root, "fail", "(x)", "Form markup missing — reload the page.");
      return;
    }
    var cm_url = (f.url.value || "").trim();
    var cm_user = (f.user.value || "").trim();
    var password = f.pass.value || "";
    if (!/^https:\/\/[A-Za-z0-9._-]+:\d{1,5}\/?$/.test(cm_url)) {
      setStatus(root, "fail", "(x)", "CM base URL must look like https://host:8089");
      return;
    }
    if (!cm_user || !password) {
      setStatus(root, "fail", "(x)", "Username and password are both required.");
      return;
    }
    busy = true;
    setBusy(f, true);
    setStatus(root, "ok", "(…)", "Saving — Splunk is encrypting the credential, then testing the connection…");
    var body = "output_mode=json" +
      "&cm_url=" + encodeURIComponent(cm_url) +
      "&cm_user=" + encodeURIComponent(cm_user) +
      "&password=" + encodeURIComponent(password);
    var xhr = new XMLHttpRequest();
    xhr.open("POST", EP, true);
    var h = csrfHeaders();
    xhr.setRequestHeader("X-Requested-With", h["X-Requested-With"]);
    xhr.setRequestHeader("X-Splunk-Form-Key", h["X-Splunk-Form-Key"]);
    xhr.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
    xhr.onreadystatechange = function () {
      if (xhr.readyState !== 4) return;
      busy = false;
      setBusy(f, false);
      if (f.pass) f.pass.value = "";  /* write-only: drop it from the DOM immediately */
      var j = {};
      try { j = JSON.parse(xhr.responseText); } catch (e) { /* handled below */ }
      if (xhr.status === 200 && j.stored) {
        renderStatus(root, j);
        if (j.poll_started) watchPoll(root, j.ts || Date.now() / 1000);
      } else {
        setStatus(root, "fail", "(x)", (j && j.error) ? j.error :
          "Save failed (HTTP " + xhr.status + "). Nothing was stored — try again.");
      }
    };
    xhr.send(body);
  }

  /* v1.6.2: re-test the STORED credential — GET ?action=test. No password
   * field involved (write-only stays write-only), nothing secret in the URL;
   * the handler decrypts in memory and returns the same masked verdict. */
  function testConnection(root, f) {
    if (busy) return;
    busy = true;
    setBusy(f, true);
    setStatus(root, "ok", "(…)", "Testing the stored credential against the CM…");
    var xhr = new XMLHttpRequest();
    xhr.open("GET", EP + "?output_mode=json&action=test", true);
    xhr.setRequestHeader("X-Requested-With", "XMLHttpRequest");
    xhr.onreadystatechange = function () {
      if (xhr.readyState !== 4) return;
      busy = false;
      setBusy(f, false);
      var j = {};
      try { j = JSON.parse(xhr.responseText); } catch (e) { /* handled below */ }
      if (xhr.status === 200 && j.connection) {
        renderStatus(root, j);
      } else {
        setStatus(root, "fail", "(x)", (j && j.error) ? j.error :
          "Test failed (HTTP " + xhr.status + ").");
      }
    };
    xhr.send();
  }

  function clearCred(root, f) {
    if (busy) return;
    busy = true;
    setBusy(f, true);
    var xhr = new XMLHttpRequest();
    xhr.open("DELETE", EP + "?output_mode=json", true);
    var h = csrfHeaders();
    xhr.setRequestHeader("X-Requested-With", h["X-Requested-With"]);
    xhr.setRequestHeader("X-Splunk-Form-Key", h["X-Splunk-Form-Key"]);
    xhr.onreadystatechange = function () {
      if (xhr.readyState !== 4) return;
      busy = false;
      setBusy(f, false);
      var j = {};
      try { j = JSON.parse(xhr.responseText); } catch (e) { /* handled below */ }
      if (xhr.status === 200 && j.cleared) {
        if (f.pass) f.pass.value = "";
        renderStatus(root, { stored: false });
      } else {
        setStatus(root, "fail", "(x)", (j && j.error) ? j.error :
          "Clear failed (HTTP " + xhr.status + ").");
      }
    };
    xhr.send();
  }

  function init(root) {
    /* v1.6.3: EVERY handler binding runs unconditionally at init, each
     * null-guarded — a missing save/clear element can no longer skip the
     * Test connection / Poll CM now bindings (the dead-button class). */
    var f = buildForm(root) || {};
    if (!f.save || !f.clear) {
      setStatus(root, "fail", "(x)", "Form markup missing — reload the page.");
    }
    if (f.save) f.save.addEventListener("click", function () { save(root, f); });
    if (f.test) f.test.addEventListener("click", function () { testConnection(root, f); });
    if (f.poll) f.poll.addEventListener("click", function () { pollNow(root, f); });
    if (f.clear) f.clear.addEventListener("click", function () { clearCred(root, f); });
    if (f.pass) f.pass.addEventListener("keydown", function (ev) {
      if (ev.key === "Enter") { ev.preventDefault(); save(root, f); }
    });
    refresh(root, f);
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
      var el = document.getElementById("br-cmsetup");
      if (el && el.getAttribute("data-br-bound") !== "1") bind(el);
      if (!el) {
        var st = document.getElementById("br-cmsetup-status");
        if (st) {
          st.style.display = "flex";
          st.className = "br-status br-fail";
          st.innerHTML = '<span class="br-icon">(x)</span><span>view markup never ' +
            "materialized — reload the page; the manual paths below remain available</span>";
        } else if (window.console && window.console.warn) {
          window.console.warn("bucket_roller: #br-cmsetup never materialized");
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
