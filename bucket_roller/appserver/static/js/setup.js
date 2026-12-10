/* Bucket Roller - "Setup" view logic (Calaguard app), v2.6.0.
 *
 * UI-only setup (steer 4): the action button drives the browser session's
 * REST access (user already logged in; no tokens, no file edits):
 *   - "Create indexes"  -> POST /services/data/indexes (idempotent)
 *
 * v2.7.0: the HEC button + its wiring are REMOVED per user decision
 * 2026-12-10 (HEC out of the UI). HEC remote forwarding remains fully
 * available via CLI/SPL (advanced): --hec-url/--hec-token, the brsetup
 * -action create_hec command and worker token auto-discovery are untouched
 * in code - this file simply no longer offers it as a button.
 *
 * Mechanism notes (verified live on Splunk 9.2.1):
 *   - Splunk Web exposes REST through /en-US/splunkd/__raw/... ; plain
 *     /services/... paths 404 under the locale prefix.
 *   - State-changing calls need Splunk's CSRF handling; jQuery's ajax
 *     (present on every Splunk Web page) carries it - that is why the
 *     buttons use $.ajax rather than bare fetch().
 *
 * DEGRADATION: Splunk 9.2 strips <script> from Simple XML html panels
 * (verified live), so on such builds the buttons are inert - the view then
 * shows the equivalent SPL snippet (`| brsetup ...`), which runs
 * the very same actions on-instance via the brsetup search
 * command. The SPL path is the source of truth; the buttons are a convenience.
 *
 * Brand rules honored: ONE accent-red CTA per view (create indexes);
 * status = icon + word, never colour alone.
 */
(function () {
  "use strict";

  var RAW = "/en-US/splunkd/__raw";

  function ready(fn) {
    var tries = 0;
    (function poll() {
      var el = document.getElementById("br-setup");
      if (el) { fn(el); return; }
      if (tries++ > 100) return;   // markup missing: the SPL fallback stays visible
      window.setTimeout(poll, 200);
    })();
  }

  function esc(s) {
    return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;");
  }

  function setStatus(root, id, kind, icon, text) {
    var el = root.querySelector("#" + id);
    if (!el) return;
    el.className = "br-status br-" + kind;
    el.innerHTML = '<span class="br-icon">' + esc(icon) + "</span><span>" + esc(text) + "</span>";
  }

  function init(root) {
    var $j = window.jQuery || window.$;
    var btnIdx = root.querySelector("#br-setup-indexes");
    if (!$j || !btnIdx) return;   // no jQuery => SPL fallback path

    function ajax(method, url, data) {
      return new Promise(function (resolve, reject) {
        $j.ajax({ url: url, type: method, data: data, headers: { Accept: "application/json" } })
          .done(function (d, s, xhr) { resolve(xhr); })
          .fail(function (xhr) { reject(xhr); });
      });
    }

    btnIdx.addEventListener("click", function () {
      btnIdx.disabled = true;
      setStatus(root, "br-setup-status-indexes", "info", "(i)", "Checking / creating indexes...");
      var names = ["bucket_roller", "bucket_roller_snapshot"];
      var results = [];
      var chain = Promise.resolve();
      names.forEach(function (n) {
        chain = chain.then(function () {
          return ajax("GET", RAW + "/services/data/indexes/" + n)
            .then(function () { results.push(n + ": already exists"); })
            .catch(function (xhr) {
              if (xhr.status === 404 || xhr.status === 403) {
                return ajax("POST", RAW + "/services/data/indexes", { name: n })
                  .then(function () { results.push(n + ": created"); })
                  .catch(function (x2) { results.push(n + ": FAILED (" + x2.status + ")"); });
              }
              results.push(n + ": FAILED (" + xhr.status + ")");
            });
        });
      });
      chain.then(function () {
        var ok = results.every(function (r) { return r.indexOf("FAILED") === -1; });
        setStatus(root, "br-setup-status-indexes", ok ? "ok" : "fail", ok ? "(ok)" : "(x)",
          results.join(" · "));
        btnIdx.disabled = false;
      });
    });
  }

  ready(function (root) { init(root); });
})();
