/* Bucket Roller - "Start Migration" view logic (Calaguard app).
 *
 * v2.6.0 fast-ship: the view is FULLY functional without JS - index choice is
 * a search-populated Simple XML multiselect, the options are form inputs, and
 * the queue action is the form Submit button whose panel search runs
 * `| bucket_roller_queue ...` gated by an explicit ARM checkbox (verified live
 * on Splunk 9.2.1, whose sanitizer STRIPS <script> from Simple XML).
 *
 * This file is therefore PROGRESSIVE ENHANCEMENT ONLY:
 *   - first-visit fat warning modal (blocking ack, sessionStorage-scoped so
 *     reloads don't nag); without JS the persistent warning strip + ARM
 *     checkbox carry the safety messaging;
 *   - nothing else: every functional path (populate, compose SPL, queue,
 *     report job id) is server-side now - no logic lost, only relocated.
 * If splunkjs or the markup is missing, we degrade silently: the view keeps
 * working through the server-side controls.
 */
(function () {
  "use strict";

  function ready(fn) {
    var tries = 0;
    (function poll() {
      var el = document.getElementById("br-modal-overlay");
      if (el) { fn(el); return; }
      if (tries++ > 100) return;   // markup absent: stay silent, view still works
      window.setTimeout(poll, 150);
    })();
  }

  function initModal(overlay) {
    var dismiss = document.getElementById("br-modal-dismiss");
    var acked = false;
    try { acked = window.sessionStorage.getItem("br_modal_acked") === "1"; } catch (e) { acked = false; }
    if (acked || !dismiss) return;   // already acknowledged this session
    overlay.style.display = "flex";  // blocking modal, first visit only
    dismiss.addEventListener("click", function () {
      overlay.style.display = "none";
      try { window.sessionStorage.setItem("br_modal_acked", "1"); } catch (e) { /* private mode */ }
    });
  }

  ready(initModal);
})();
