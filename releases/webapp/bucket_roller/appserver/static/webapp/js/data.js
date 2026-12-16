/* calaguard · bucket roller — data layer (data.js, v2.9.1).
   ONE same-origin fetch of the app REST endpoint (restmap: /bucket_roller/api)
   with the Splunk Web session cookie; 3 s client cache; screen adapters map
   the payload to the six screens' shapes.

   Session expiry: Splunk answers an expired session with a 303 to the login
   page, which fetch() follows silently -> the response arrives redirected
   (or with an HTML content-type). We bounce to /en-US/account/login with
   return_to set to the webapp URL so the operator lands back here after
   signing in. There is NO mock-data fallback anywhere: any failure surfaces
   as an error state in the screen (app.js errorPanel). */
(function () {
  "use strict";
  var ENDPOINT = "/en-US/splunkd/__raw/services/bucket_roller/api";
  var cache = { t: 0, data: null };

  function bounceToLogin() {
    location.href = "/en-US/account/login?return_to=" + encodeURIComponent(location.href);
  }

  function api(force) {
    if (!force && cache.data && Date.now() - cache.t < 3000) return Promise.resolve(cache.data);
    return fetch(ENDPOINT, { credentials: "same-origin", headers: { Accept: "application/json" } })
      .then(function (resp) {
        var ct = resp.headers.get("content-type") || "";
        if (resp.redirected || ct.indexOf("json") < 0) {
          bounceToLogin();
          var e = new Error("session_expired");
          throw e;
        }
        if (!resp.ok) { var e2 = new Error("http_" + resp.status); throw e2; }
        return resp.json();
      })
      .then(function (data) { cache.t = Date.now(); cache.data = data; return data; });
  }

  // v3.0.0: POST action endpoints (setup create_indexes/status/detect,
  // migration queue). Same session rules as api(): an expired session bounces
  // to login; any other failure rejects with the server's error text so the
  // button can show it in place. No side effect happens client-side.
  //
  // Splunk Web CSRF contract (lab-proved, appserver mrsparkle/lib/util.py
  // checkRequestForValidFormKey): a non-GET through /splunkd/__raw is either
  // an "XHR" (X-Requested-With: XMLHttpRequest) needing the X-Splunk-Form-Key
  // header, or a form post needing the splunk_form_key PARAMETER. The header
  // must equal the splunkweb_csrf_token_<port> cookie, so a plain fetch with
  // only a JSON body is rejected 401 "CSRF validation failed". We take the
  // XHR path: both headers, token read from the (non-HttpOnly) cookie.
  function csrfHeaders() {
    var port = location.port || "8000";
    var m = document.cookie.match(new RegExp("(?:^|; )splunkweb_csrf_token_" + port + "=([^;]*)")) ||
            document.cookie.match(/(?:^|; )splunkweb_csrf_token_(\d+)=([^;]*)/);
    var key = m ? (m.length === 3 ? m[2] : m[1]) : "";
    return { "X-Requested-With": "XMLHttpRequest", "X-Splunk-Form-Key": key };
  }

  function post(action, extra) {
    var body = { action: action };
    if (extra) for (var k in extra) if (Object.prototype.hasOwnProperty.call(extra, k)) body[k] = extra[k];
    var h = { Accept: "application/json", "Content-Type": "application/json" };
    var csrf = csrfHeaders();
    h["X-Requested-With"] = csrf["X-Requested-With"];
    h["X-Splunk-Form-Key"] = csrf["X-Splunk-Form-Key"];
    return fetch(ENDPOINT, {
      method: "POST", credentials: "same-origin",
      headers: h,
      body: JSON.stringify(body),
    }).then(function (resp) {
      var ct = resp.headers.get("content-type") || "";
      if (resp.redirected || ct.indexOf("json") < 0) {
        bounceToLogin();
        var e = new Error("session_expired");
        throw e;
      }
      return resp.json().then(function (j) {
        if (!resp.ok) { var e2 = new Error((j && j.error) || ("http_" + resp.status)); throw e2; }
        return j;
      });
    });
  }

  function gb(bytes) { return ((Number(bytes) || 0) / 1e9).toFixed(1); }

  // v3.1.3 volume auto-scaling (owner: "always 0.0 GB" was a lie below ~50 MB):
  // B below 1 KB · X.X KB below 1 MB · X.X MB below 1 GB · X.X GB above.
  // SI (1000-based, same family as gb()'s 1e9) and LOCALE-STABLE: toFixed is
  // always "."-decimal, never toLocaleString (which drifts by browser locale).
  // Non-numeric/negative-coerced input reads "0 B" - unavailable != a number.
  function vol(bytes) {
    var b = Number(bytes);
    if (!isFinite(b)) b = 0;
    var neg = b < 0;
    b = Math.abs(b);
    var s;
    if (b < 1e3) s = Math.round(b) + " B";
    else if (b < 1e6) s = (b / 1e3).toFixed(1) + " KB";
    else if (b < 1e9) s = (b / 1e6).toFixed(1) + " MB";
    else s = (b / 1e9).toFixed(1) + " GB";
    return (neg ? "-" : "") + s;
  }

  function sums(indexes) {
    var s = { legacyDb: 0, legacyCold: 0, migrated: 0, pendingBytes: 0, migratedBytes: 0 };
    indexes.forEach(function (r) {
      // v3.0.0: coerce - a string-typed byte count from any proxy would turn
      // += into concatenation and poison every GB total downstream.
      s.legacyDb += Number(r.legacy_db) || 0;
      s.legacyCold += Number(r.legacy_colddb) || 0;
      s.migrated += Number(r.migrated) || 0;
      s.pendingBytes += Number(r.pending_bytes) || 0;
      s.migratedBytes += Number(r.migrated_bytes) || 0;
    });
    return s;
  }

  window.BRData = { api: api, post: post, gb: gb, vol: vol, sums: sums, endpoint: ENDPOINT };
})();
