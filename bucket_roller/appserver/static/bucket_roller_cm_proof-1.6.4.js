/* calaguard · bucket_roller — "CM Proof" poll-now logic (v1.6.4).
 *
 * v1.6.4: the proof scope is the AUDIT-EVIDENCED migrated-index set on this
 * node (index=bucket_roller audit actions GUID_RENAME / SESSION_RUN /
 * SESSION_CAPTURE / SESSION_VERIFY); session run files enrich it with the
 * frozen PRE identities, otherwise this node's instance GUID identifies
 * buckets renamed here. The counter panel filters on the cc_scope
 * provenance field — pre-1.6.4 all-cluster rows can never render. Named
 * no-migration-evidence state when the audit sources yield nothing.
 * DUAL-BIND + MutationObserver rebind (root cause C, evidence 165): the
 * button binds via splunkjs/ready! AND DOMContentLoaded (idempotent), and
 * re-binds when Simple XML re-renders the html panel.
 *
 * v1.6.3: the status watch renders EVERY terminal state — ok+counts (frozen
 * PRE proof set + run_ids), warn+reason, fail+reason, no-migration-scope,
 * and the honest timeout ("still running — status updates"); a failing
 * status read is surfaced, never silent "polling". The proof counter panel
 * covers ONLY the frozen PRE bucket set of this node's session runs (new
 * buckets excluded by construction); br_scope=all adds the SEPARATE live
 * cluster census panel below — never mixed into the proof.
 *
 * Owner order 2026-12-22: "i want a poll cm now button". This view's button
 * triggers ONE detached poller run through the app's br_cm_credentials
 * endpoint (POST action=poll, admin-only capability, same-origin __raw +
 * CSRF — citations as in bucket_roller_cm_setup-1.6.4.js). It does NOT block on
 * the CM census (large clusters take tens of seconds): the handler returns
 * {started:true, ts} and this file watches GET status every ~3 s (bounded
 * ~90 s, AbortController) until cm_poll_status.json carries a verdict newer
 * than the trigger — then renders it with icon+word: ok + counts, or
 * warn/fail + reason code. Honest timeout message, never a fake success.
 * No credential re-entry, nothing secret in any URL/response/log.
 *
 * LOADING CONTRACT (lab-proven, Splunk 9.4.16): the view root is
 * <dashboard script="bucket_roller_cm_proof-1.6.4.js"> — a <form> root without a
 * <fieldset> preloaded but never executed the asset (2026-12-20 finding).
 * The counter panel itself is plain Simple XML SPL (four states via the
 * '# STATE:' marker transform br-extract-cmcounter-state).
 *
 * Brand: aubergine interface fill (no red CTA on this view); calm, precise
 * voice; warnings pair an icon with a word.
 */
(function () {
  "use strict";

  var RAW = "/en-US/splunkd/__raw";
  var EP = RAW + "/servicesNS/nobody/bucket_roller/br_cm_credentials";

  function esc(s) {
    return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;");
  }

  /* v1.6.4: scan/bind replace the one-shot ready() poll (re-render survival,
   * root cause C — see the header / evidence 165). */
  function bind(root) {
    if (root.getAttribute("data-br-bound") === "1") return;
    root.setAttribute("data-br-bound", "1");
    init(root);
  }

  function scan() {
    var el = document.getElementById("br-cmpoll");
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
    var el = root.querySelector("#br-cmpoll-status");
    if (!el) return;
    el.style.display = "flex";
    el.className = "br-status br-" + kind;
    el.innerHTML = '<span class="br-fact"><span class="br-icon">' + esc(icon) +
      "</span><span>" + esc(text) + "</span></span>";
  }

  function addFact(root, icon, text) {
    var el = root.querySelector("#br-cmpoll-status");
    if (!el) return;
    var span = document.createElement("span");
    span.className = "br-fact";
    span.innerHTML = '<span class="br-icon">' + esc(icon) + "</span><span>" + esc(text) + "</span>";
    el.appendChild(span);
  }

  /* The states from GET status — same vocabulary as CM Setup:
   * not-configured / stored-pending-first-poll / ok(+counts) / warn-reason
   * / input-not-loaded(restart) / no-migration-scope (v1.6.3: the frozen PRE
   * proof set is empty). Reason codes only, never a secret. */
  function renderStatus(root, j) {
    if (!j || !j.stored) {
      setStatus(root, "ok", "(i)", "not configured — no CM credential stored on this node. Save a credential in CM Setup (per-node), or use the paste queries below in your own session.");
      return;
    }
    var lp = j.last_poll;
    var noVerdict = !lp || lp.ok === null || lp.ok === undefined;
    if (lp && lp.reason === "no-migration-evidence") {
      setStatus(root, "ok", "(i)", "no migration evidence on this node — index=bucket_roller carries no GUID_RENAME / SESSION_RUN / SESSION_CAPTURE / SESSION_VERIFY audit rows. Run a migration (Start Migration) first; for the live cluster census set br_scope=all on the poller stanza.");
      return;
    }
    if (lp && lp.reason === "no-migration-scope") {
      setStatus(root, "ok", "(i)", "no migration scope on this node yet — the proof panels cover the audit-evidenced indexes (session run files enrich the frozen PRE set). Run a session migration (Start Migration) first, or set br_scope=all on the poller stanza for the live cluster census.");
      return;
    }
    if (j.inputs_restart_needed && noVerdict) {
      setStatus(root, "warn", "(warn)", "automatic poller not loaded — inputs.conf changed after splunkd started; restart splunkd to load the automatic checks.");
      return;
    }
    if (j.pending || noVerdict) {
      if (lp && lp.reason === "wrong-home") {
        setStatus(root, "warn", "(warn)", "SPLUNK_HOME mismatch — the poller resolved a different home than the service environment; check the env / restart splunkd.");
        return;
      }
      setStatus(root, "ok", "(i)", "stored — first check running/pending (≤1 min with the immediate poll; otherwise the next 5-minute tick).");
      return;
    }
    if (lp.ok === true) {
      var c = lp.counts || {};
      var counts = (c.buckets !== undefined)
        ? " — buckets=" + c.buckets + " replicated=" + c.replicated + " indexes=" + c.indexes : "";
      if (lp.scope === "audit") {
        setStatus(root, "ok", "(ok)", "connection ok — the proof covers the audit-evidenced indexes renamed on this node (no session run files; instance-GUID identity)" + counts + ". New buckets without this node's GUID are not part of this proof.");
      } else {
        var runs = (lp.run_ids && lp.run_ids.length)
          ? " · frozen PRE set of run(s) " + lp.run_ids.join(", ") : "";
        setStatus(root, "ok", "(ok)", "connection ok — the proof counter covers the audit-evidenced frozen PRE bucket set" + counts + runs + ". New buckets from ongoing ingestion are not part of this proof.");
      }
      if (j.inputs_restart_needed) {
        addFact(root, "(warn)", "automatic checks: inputs.conf changed after splunkd started — restart splunkd to load the poller.");
      }
      if (j.home_note) {
        addFact(root, "(warn)", "home resolution: " + j.home_note);
      }
      return;
    }
    var reason = lp.reason || "unknown";
    var refused = reason === "http-401" || reason === "http-403";
    setStatus(root, refused ? "fail" : "warn", refused ? "(fail)" : "(warn)",
      "connection: " + reason + (refused
        ? " — the CM refused the stored credential; re-save it in CM Setup."
        : " — the CM could not be verified (it may be down). The credential stays stored; checks retry every 5 minutes."));
  }

  var busy = false;
  var watchCtl = null;

  function watchPoll(root, btn, triggerTs) {
    if (watchCtl) { try { watchCtl.abort(); } catch (e) { /* already settled */ } }
    var deadline = Date.now() + 90000;
    function tick() {
      if (Date.now() > deadline) {
        setStatus(root, "ok", "(i)", "Poll still running — status will update when it finishes; the counter panel and Replication view refresh automatically.");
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
          addFact(root, "(i)", "The counter panel below and the Replication view now reflect this poll once ingested — refresh if your browser has not auto-refreshed.");
          return;
        }
        window.setTimeout(tick, 3000);
      }).catch(function (e) {
        if (e && e.name === "AbortError") return;
        /* v1.6.3: never silent "polling" — a failing status read is surfaced
         * while the watch keeps retrying (the poll itself runs server-side). */
        setStatus(root, "warn", "(warn)", "Status read failed (" +
          String(e && e.message || e) + ") — retrying every 3 s; the poll runs server-side and the panels refresh once ingested.");
        window.setTimeout(tick, 3000);
      });
    }
    tick();
  }

  function pollNow(root, btn) {
    if (busy) return;
    busy = true;
    btn.disabled = true;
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
      btn.disabled = false;
      var j = {};
      try { j = JSON.parse(xhr.responseText); } catch (e) { /* handled below */ }
      if (xhr.status === 200 && j.started) {
        watchPoll(root, btn, j.ts || Date.now() / 1000);
      } else {
        setStatus(root, "fail", "(x)", (j && j.error) ? j.error :
          "Poll trigger failed (HTTP " + xhr.status + ").");
      }
    };
    xhr.send("output_mode=json&action=poll");
  }

  function init(root) {
    var btn = root.querySelector("#br-cmpoll-now");
    if (!btn) {
      setStatus(root, "fail", "(x)", "Button markup missing — reload the page.");
      return;
    }
    btn.addEventListener("click", function () { pollNow(root, btn); });
    var xhr = new XMLHttpRequest();
    xhr.open("GET", EP + "?output_mode=json", true);
    xhr.setRequestHeader("X-Requested-With", "XMLHttpRequest");
    xhr.onreadystatechange = function () {
      if (xhr.readyState !== 4) return;
      if (xhr.status === 200) {
        var j = {};
        try { j = JSON.parse(xhr.responseText); } catch (e) { /* honest fallback */ }
        renderStatus(root, j);
      }
      /* A failed status read stays quiet here — the counter panel below
       * carries its own honest NO DATA / state row. */
    };
    xhr.send();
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
      var el = document.getElementById("br-cmpoll");
      if (el && el.getAttribute("data-br-bound") !== "1") bind(el);
      if (!el) {
        var st = document.getElementById("br-cmpoll-status");
        if (st) {
          st.style.display = "flex";
          st.className = "br-status br-fail";
          st.innerHTML = '<span class="br-icon">(x)</span><span>view markup never ' +
            "materialized — reload the page; the paste queries below remain available</span>";
        } else if (window.console && window.console.warn) {
          window.console.warn("bucket_roller: #br-cmpoll never materialized");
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