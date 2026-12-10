/* calaguard · bucket roller — shell router (app.js).
   Hash routing over the SIX screens ported from the approved mockups:
   #/overview (void swarm art) + five boxed ops screens. The scene engine is
   mounted/unmounted per route (scene.js gained unmount() for SPA reuse); the
   fixed nav fuses with every route except overview, where the mockup's art
   header takes the top band (nav stays for navigation - shell requirement). */
(function () {
  "use strict";
  var ROUTES = ["overview", "migration", "progress", "history", "audit", "setup"];

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  function current() {
    var h = (location.hash || "").replace(/^#\/?/, "");
    return ROUTES.indexOf(h) >= 0 ? h : "overview";
  }

  var lastTeardown = null, lastRoot = null;

  function render() {
    var route = current();
    var scr = window.BRScreens[route];
    if (!scr) route = "overview", scr = window.BRScreens.overview;
    if (lastTeardown && lastRoot) lastTeardown(lastRoot);
    document.body.setAttribute("data-screen", route);
    document.querySelectorAll("#nav a[data-route]").forEach(function (a) {
      a.classList.toggle("on", a.getAttribute("data-route") === route);
    });
    document.title = scr.title || "calaguard · bucket roller";

    var view = document.getElementById("view");
    view.className = scr.fullBleed ? "" : "wrap";
    var state = scr.state ? scr.state() : {};
    view.innerHTML = scr.render(state);

    CalScene.unmount();
    CalScene.mount(scr.mount || {});
    var env = document.querySelector("#nav .env");
    if (env) env.textContent = (scr.env ? scr.env(state) : "") + " · " + window.brVersion();
    scr.init(view, state);
    lastTeardown = scr.teardown || null; lastRoot = view;
    window.scrollTo(0, 0);
  }

  window.BR = { esc: esc, render: render, current: current };
  window.addEventListener("hashchange", render);
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", render);
  else render();
})();
