/* calaguard · bucket roller — shell router (app.js).
   Hash routing over the screens ported from the approved mockups:
   #/overview (void swarm art) + boxed ops screens. The scene engine is
   mounted/unmounted per route (scene.js gained unmount() for SPA reuse); the
   fixed nav fuses with every route except overview, where the mockup's art
   header takes the top band (nav stays for navigation - shell requirement).

   v2.9.1: screens load REAL data (BRData.api -> app REST endpoint). Loading
   and error states are first-class: a failed fetch renders an error panel
   with retry (never mock data); a session-expired bounce is fired by data.js
   and the screen stays put (no double navigation).

   v3.1.0 §6/§6A: + Proofs screen route, + #/record/<run_id> Management
   Record route, + BRShell - the shell-level poll controller (§6.9: every
   screen live-polls; "live · updated HH:MM:SS" stamp on every screen;
   document.hidden pause; stale-by-error labeled, never silent), the restart
   banner (§6A.5 state 2: amber banner + dimmed last-known state while a
   REAL run is in flight and fetches fail) and the known-run marker the
   migration screen sets on a successful REAL queue. */
(function () {
  "use strict";
  var ROUTES = ["overview", "migration", "progress", "proofs", "history", "audit", "setup"];
  var renderSeq = 0;
  var lastTeardown = null, lastRoot = null;

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  function current() {
    var h = (location.hash || "").replace(/^#\/?/, "");
    // §6.2: the Management Record is a parameterized route (#/record/<run_id>);
    // the screen reads the id itself. Anything else must be a known route.
    if (h === "record" || h.indexOf("record/") === 0) return "record";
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
    BRShell.stopPoll();               // §6.9: route change stops the old screen's poll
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

  // ------------------------------------------------------------------------
  // BRShell (§6.9 dynamic polling + §6A.5 restart banner)
  // ------------------------------------------------------------------------
  function hhmmss(t) {
    var d = new Date(t);
    function p(n) { return ("0" + n).slice(-2); }
    return p(d.getHours()) + ":" + p(d.getMinutes()) + ":" + p(d.getSeconds());
  }

  var BRShell = {
    knownRun: null,     // {job_id, ts, mode} - migration.js marks REAL queue successes (§6A.5)
    lastGood: null,     // {t, data} - last successful payload (stamp + banner context)
    _fn: null, _ms: 0, _timer: null, _ticker: null,
    _failed: false, _bannerOn: false,

    stamp: function () {
      var el = document.getElementById("livestamp");
      if (!el) return;
      if (this._failed) {
        // §6.9: stale-by-error is LABELED, never silent - last good time kept.
        el.textContent = this.lastGood ? "stale · last good " + hhmmss(this.lastGood.t)
                                       : "stale · no data yet";
        el.className = "livestamp warn";
      } else if (this.lastGood) {
        el.textContent = "live · updated " + hhmmss(this.lastGood.t);
        el.className = "livestamp ok";
      } else {
        el.textContent = "";
      }
    },

    // §6A.5: a REAL run is "known in flight" when THIS ui queued one recently
    // (last queue response) OR the last good payload's lifecycle says so.
    realRunKnown: function () {
      if (this.knownRun && Date.now() - this.knownRun.ts < 3 * 3600 * 1000) return true;
      var lc = this.lastGood && this.lastGood.data && this.lastGood.data.lifecycle;
      return !!(lc && lc.in_flight);
    },

    fail: function () {
      this._failed = true;
      this.stamp();
      if (this.realRunKnown()) this.banner(true);
      this._reschedule();
    },

    succeed: function (data) {
      var recovered = this._failed;
      this._failed = false;
      this.lastGood = { t: Date.now(), data: data };
      this.stamp();
      if (this._bannerOn) this.banner(false);
      this._reschedule();
      return recovered;   // true => restart-recovery: re-poll immediately (§6.9)
    },

    // §6A.5 state 2 - the server cannot render while splunkd is down, so the
    // banner is SPA-side: amber, run id, elapsed timer, spool-first promise,
    // 5 s auto-retry; underlying screens dimmed + stamped "last known state".
    banner: function (show) {
      var view = document.getElementById("view");
      var el = document.getElementById("brbanner");
      if (show && !el) {
        el = document.createElement("div");
        el.id = "brbanner";
        var runId = (this.knownRun && this.knownRun.job_id) ||
          ((this.lastGood && this.lastGood.data && this.lastGood.data.lifecycle &&
            this.lastGood.data.lifecycle.current && this.lastGood.data.lifecycle.current.run_id) || "");
        el.innerHTML = '<div class="dot" aria-hidden="true"></div><div>' +
          '<div class="t">splunkd RESTARTING — migration run in progress' +
          (runId ? ' <span class="mono">' + esc(runId) + '</span>' : "") + '</div>' +
          '<div class="s" id="brbanner-sub"></div></div>';
        var nav = document.getElementById("nav");
        nav.parentNode.insertBefore(el, nav.nextSibling);
        this._bannerOn = true;
        this._tickBanner();
        this._ticker = setInterval(this._tickBanner.bind(this), 1000);
      } else if (!show && el) {
        el.remove();
        this._bannerOn = false;
        if (this._ticker) { clearInterval(this._ticker); this._ticker = null; }
      }
      if (view) view.classList.toggle("dimmed", this._bannerOn);
      if (this._bannerOn) this._tickBanner();
    },

    _tickBanner: function () {
      var sub = document.getElementById("brbanner-sub");
      if (!sub) return;
      var started = (this.knownRun && this.knownRun.ts) ||
        (this.lastGood && this.lastGood.t) || Date.now();
      var s = Math.max(0, Math.round((Date.now() - started) / 1000));
      var mm = Math.floor(s / 60), ss = ("0" + (s % 60)).slice(-2);
      var last = this.lastGood ? hhmmss(this.lastGood.t) : "—";
      sub.innerHTML = 'This page retries automatically every 5 s and recovers on its own. ' +
        'Records are spooling safely on disk — zero-loss by design. ' +
        'Everything below is your last known state · <b class="mono">' + last + '</b> · elapsed <b class="mono">' +
        mm + ':' + ss + '</b>';
    },

    // §6.9 poll controller: ONE interval per screen; paused while the tab is
    // hidden (no pointless load on the production indexer), resumed on focus;
    // 5 s retry cadence while failing (§6A.5); immediate re-poll after any
    // restart-recovery. fn() must return a promise resolving with the payload.
    poll: function (ms, fn) {
      this.stopPoll();
      this._fn = fn; this._ms = ms; this._failed = false;
      var self = this;
      var tick = function () {
        if (document.hidden) return;
        var p;
        try { p = fn(); } catch (e) { self.fail(); return; }
        Promise.resolve(p).then(function (data) {
          var recovered = self.succeed(data);
          if (recovered) {   // §6.9: after restart-recovery -> immediate re-poll
            Promise.resolve(self._fn()).then(function (d2) { self.succeed(d2); })
              .catch(function (err) {
                if (err && err.message !== "session_expired") self.fail();
              });
          }
        }).catch(function (err) {
          if (err && err.message === "session_expired") return; // bounce in flight
          self.fail();
        });
      };
      this._reschedule = function () {
        if (self._timer) clearInterval(self._timer);
        var iv = self._failed ? 5000 : self._ms;   // §6A.5: 5 s while failing
        self._timer = setInterval(tick, iv);
      };
      this._reschedule();
      this._onVis = function () { if (!document.hidden) tick(); };
      document.addEventListener("visibilitychange", this._onVis);
    },

    _reschedule: function () { /* replaced by poll() */ },

    stopPoll: function () {
      if (this._timer) { clearInterval(this._timer); this._timer = null; }
      if (this._onVis) {
        document.removeEventListener("visibilitychange", this._onVis);
        this._onVis = null;
      }
      this._fn = null;
    },

    markKnownRun: function (jobId, mode) {
      this.knownRun = { job_id: jobId || "", ts: Date.now(), mode: mode || "real" };
    },
  };

  window.BR = { esc: esc, render: render, current: current };
  window.BRShell = BRShell;
  window.addEventListener("hashchange", render);
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", render);
  else render();
})();
