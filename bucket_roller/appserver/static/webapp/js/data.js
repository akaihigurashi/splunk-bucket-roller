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

  function gb(bytes) { return (bytes / 1e9).toFixed(1); }

  function sums(indexes) {
    var s = { legacyDb: 0, legacyCold: 0, migrated: 0, pendingBytes: 0, migratedBytes: 0 };
    indexes.forEach(function (r) {
      s.legacyDb += r.legacy_db; s.legacyCold += r.legacy_colddb;
      s.migrated += r.migrated; s.pendingBytes += r.pending_bytes;
      s.migratedBytes += r.migrated_bytes;
    });
    return s;
  }

  window.BRData = { api: api, gb: gb, sums: sums, endpoint: ENDPOINT };
})();
