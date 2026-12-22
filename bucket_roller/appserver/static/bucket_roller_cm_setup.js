/* calaguard · bucket_roller — "CM Setup" view logic (v1.6.0).
 *
 * Stores the cluster-manager connection so the opt-in replication poller
 * (bin/cm_replication_poll.py) can run every check automatically. The
 * password is WRITE-ONLY: this file never renders, logs, echoes or stores
 * it anywhere after the Save POST — the status surface shows user@host only.
 *
 * LOADING MECHANISM (same contract as bucket_roller_start_migration.js):
 * inline <script> in Simple XML <html> panels is stripped by the sanitizer;
 * the documented way is the root-element `script=` attribute (Simple XML
 * Reference, <dashboard> root: "comma-separated list of custom .js files ...
 * in appserver/static"), and the root must be <dashboard> — a <form> root
 * without a <fieldset> preloaded but never executed the asset (lab finding
 * 2026-12-20, Splunk 9.4.16). Hence bucket_roller_cm_setup.xml carries
 * script="bucket_roller_cm_setup.js" and the form is JS-generated DOM.
 *
 * DISPATCH MECHANISM (same-origin Splunk REST, lab-proved CSRF contract —
 * citations as in bucket_roller_start_migration.js):
 *   - Splunk Web exposes REST through /en-US/splunkd/__raw/... (plain
 *     /services/... 404s under the locale prefix).
 *   - The app's custom endpoint: /servicesNS/nobody/bucket_roller/
 *     br_cm_credentials (default/restmap.conf [script:brcmcreds];
 *     REST API User Manual "Namespace": shared app resources use `nobody`).
 *     POST saves (cm_url, cm_user, password as form args — the password
 *     travels in the POST BODY, never in a URL), GET returns masked status
 *     only, DELETE clears. Admin-only capability enforced by splunkd.
 *   - CSRF: a non-GET through /splunkd/__raw as an XHR needs
 *     X-Splunk-Form-Key equal to the splunkweb_csrf_token_<port> cookie
 *     (lab-proved against appserver mrsparkle checkRequestForValidFormKey).
 *   - Server side, the handler stores the password through Splunk's NATIVE
 *     storage/passwords endpoint with the requesting admin's session —
 *     splunkd encrypts it ($7$) itself; ciphertext only at rest (lab-proved
 *     on p1 9.4.16, cred-proof evidence 2026-12-22).
 *
 * Brand: ONE accent-red CTA (Save); Clear is aubergine interface fill.
 * Calm, precise voice; warnings pair an icon with a word.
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

  function ready(fn) {
    var tries = 0;
    (function poll() {
      var el = document.getElementById("br-cmsetup");
      if (el) { fn(el); return; }
      if (tries++ > 150) {
        /* No silent death (v1.5.5 lesson): say so where the user can see it. */
        var st = document.getElementById("br-cmsetup-status");
        if (st) {
          st.style.display = "flex";
          st.className = "br-status br-fail";
          st.innerHTML = '<span class="br-icon">(x)</span><span>view markup never ' +
            "materialized — reload the page; the CLI credential paths remain available (README)</span>";
        } else if (window.console && window.console.warn) {
          window.console.warn("bucket_roller: #br-cmsetup never materialized after 150 polls");
        }
        return;
      }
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
    var el = root.querySelector("#br-cmsetup-status");
    if (!el) return;
    el.style.display = "flex";
    el.className = "br-status br-" + kind;
    el.innerHTML = '<span class="br-icon">' + esc(icon) + "</span><span>" + esc(text) + "</span>";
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
      clear: root.querySelector("#br-cmsetup-clear")
    };
  }

  function renderStatus(root, j) {
    if (j && j.stored && j.masked) {
      setStatus(root, "ok", "(ok)", j.masked + " — stored encrypted by Splunk, never displayed again. " +
        "Replication checks run automatically every 5 minutes.");
    } else {
      setStatus(root, "ok", "(i)", "No CM credential stored — every check keeps running in your logged-in session (zero-credential mode).");
    }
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
    f.save.disabled = true; f.clear.disabled = true;
    setStatus(root, "ok", "(…)", "Saving — Splunk is encrypting the credential…");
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
      f.save.disabled = false; f.clear.disabled = false;
      f.pass.value = "";  /* write-only: drop it from the DOM immediately */
      var j = {};
      try { j = JSON.parse(xhr.responseText); } catch (e) { /* handled below */ }
      if (xhr.status === 200 && j.stored) {
        renderStatus(root, j);
      } else {
        setStatus(root, "fail", "(x)", (j && j.error) ? j.error :
          "Save failed (HTTP " + xhr.status + "). Nothing was stored — try again.");
      }
    };
    xhr.send(body);
  }

  function clearCred(root, f) {
    if (busy) return;
    busy = true;
    f.save.disabled = true; f.clear.disabled = true;
    var xhr = new XMLHttpRequest();
    xhr.open("DELETE", EP + "?output_mode=json", true);
    var h = csrfHeaders();
    xhr.setRequestHeader("X-Requested-With", h["X-Requested-With"]);
    xhr.setRequestHeader("X-Splunk-Form-Key", h["X-Splunk-Form-Key"]);
    xhr.onreadystatechange = function () {
      if (xhr.readyState !== 4) return;
      busy = false;
      f.save.disabled = false; f.clear.disabled = false;
      var j = {};
      try { j = JSON.parse(xhr.responseText); } catch (e) { /* handled below */ }
      if (xhr.status === 200 && j.cleared) {
        f.pass.value = "";
        renderStatus(root, { stored: false });
      } else {
        setStatus(root, "fail", "(x)", (j && j.error) ? j.error :
          "Clear failed (HTTP " + xhr.status + ").");
      }
    };
    xhr.send();
  }

  function init(root) {
    var f = buildForm(root);
    if (!f || !f.save || !f.clear) {
      setStatus(root, "fail", "(x)", "Form markup missing — reload the page.");
      return;
    }
    f.save.addEventListener("click", function () { save(root, f); });
    f.clear.addEventListener("click", function () { clearCred(root, f); });
    f.pass.addEventListener("keydown", function (ev) {
      if (ev.key === "Enter") { ev.preventDefault(); save(root, f); }
    });
    refresh(root, f);
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", function () { ready(init); });
  } else {
    ready(init);
  }
})();
