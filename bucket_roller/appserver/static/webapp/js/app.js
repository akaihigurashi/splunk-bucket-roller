/* calaguard · bucket roller — shell router (app.js).
   Hash routing over the SIX screens ported from the approved mockups:
   #/overview (void swarm art) + five boxed ops screens. The scene engine is
   mounted/unmounted per route (scene.js gained unmount() for SPA reuse); the
   fixed nav fuses with every route except overview, where the mockup's art
   header takes the top band (nav stays for navigation - shell requirement).

   v2.9.1: screens load REAL data (BRData.api -> app REST endpoint). Loading
   and error states are first-class: a failed fetch renders an error panel
   with retry (never mock data); a session-expired bounce is fired by data.js
   and the screen stays put (no double navigation). */
(function () {
  "use strict";
  var ROUTES = ["overview", "migration", "progress", "history", "audit", "setup"];
  var renderSeq = 0;
  var lastTeardown = null, lastRoot = null;

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  function current() {
    var h = (location.hash || "").replace(/^#\/?/, "");
    return ROUTES.indexOf(h) >= 0 ? h : "overview";
  }

  function loadingPanel() {
    return '<section class="panel"><div class="ph"><h2>Loading</h2><span class="sub">same-origin REST · session cookie</span></div>' +
      '<div class="hint">fetching bucket stats, runs and audit tail from the app endpoint…</div></section>';
  }

  function errorPanel(err) {
    var why = err && err.message ? err.message : "unknown error";
    var extra = why === "session_expired" ? "session expired - sign-in bounce fired" :
      why.indexOf("http_") === 0 ? "endpoint answered " + why.slice(5) : why;
    // n1 (v2.9.4): err.message can carry endpoint/URL text - escape it.
    return '<section class="panel red"><div class="ph"><h2>Data layer unavailable</h2><span class="sub">degraded state · no mock fallback</span></div>' +
      '<div class="hint" style="margin-top:0">The webapp reads its numbers from the app REST endpoint ' +
      '(<span class="mono">' + esc(window.BRData.endpoint) + '</span>). ' + esc(extra) + '. ' +
      'The local log (&lt;app&gt;/log/bucket_roller.log) remains the source of truth; retry or use the Simple-XML views.</div>' +
      '<div class="btnrow"><button class="btn ember" id="brretry">retry</button>' +
      '<a class="btn ghost" href="/en-US/app/bucket_roller/overview">Simple-XML views</a></div></section>';
  }

  function render() {
    var route = current();
    var scr = window.BRScreens[route];
    if (!scr) { route = "overview"; scr = window.BRScreens.overview; }
    if (lastTeardown && lastRoot) lastTeardown(lastRoot);
    var seq = ++renderSeq;
    document.body.setAttribute("data-screen", route);
    document.querySelectorAll("#nav a[data-route]").forEach(function (a) {
      var on = a.getAttribute("data-route") === route;
      a.classList.toggle("on", on);
      // n4 (v2.9.4): expose the active route to AT, not just via colour.
      if (on) a.setAttribute("aria-current", "page");
      else a.removeAttribute("aria-current");
    });
    document.title = scr.title || "calaguard · bucket roller";

    var view = document.getElementById("view");
    view.className = scr.fullBleed ? "" : "wrap";
    view.innerHTML = loadingPanel();

    var loader = scr.load ? scr.load() : Promise.resolve(scr.state ? scr.state() : {});
    Promise.resolve(loader).then(function (state) {
      if (seq !== renderSeq) return;
      view.innerHTML = scr.render(state);
      CalScene.unmount();
      // v3.0.0: screens may supply scene options as a FUNCTION of state
      // (overview feeds the swarm real bucket counts); static objects still work.
      var mopts = typeof scr.mount === "function" ? scr.mount(state) : (scr.mount || {});
      CalScene.mount(mopts);
      var env = document.querySelector("#nav .env");
      if (env) env.textContent = (scr.env ? scr.env(state) : "") + " · " + window.brVersion();
      scr.init(view, state);
      lastTeardown = scr.teardown || null; lastRoot = view;
      window.scrollTo(0, 0);
    }).catch(function (err) {
      if (seq !== renderSeq) return;
      if (err && err.message === "session_expired") return; // login bounce in flight
      view.innerHTML = errorPanel(err);
      var rb = document.getElementById("brretry");
      if (rb) rb.addEventListener("click", render);
    });
  }

  window.BR = { esc: esc, render: render, current: current };
  window.addEventListener("hashchange", render);
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", render);
  else render();
})();
