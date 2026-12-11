/* calaguard · bucket roller — single version constant for the webapp.
   The Simple-XML views carry their own nav pills; harness test 47 keeps this
   constant and app.conf / SCRIPT_VERSION / pills / CHANGELOG in lockstep. */
window.BR_VERSION = "3.0.2";
window.brVersion = function () { return "v" + window.BR_VERSION; };
