#!/usr/bin/env python3
# brqueue - Python launcher for the bucket_roller_queue bash adapter.
#
# WHY THIS EXISTS (live-verified on Splunk 9.2.1 akasplunk, 2026-12-10):
#   splunkd will NOT exec an extension-less bash script registered as a custom
#   search command from an app's bin/ - even a `#!/bin/sh; exit 0` probe leaves
#   ZERO side effects and the dispatch dies with "error code 1". It DOES exec a
#   command stanza shaped `type = python` + a `.py` filename (a minimal probe
#   wrote its side-effect file). This launcher bridges the two: it execs the
#   existing bucket_roller_queue bash adapter with argv UNCHANGED, so there is
#   still exactly ONE enqueue implementation (validation, job schema, queue
#   writing) - no logic is duplicated here.
#
# execv replaces this process with bash, so stdout / stderr / exit code all pass
# straight through to splunkd (report rows on stdout, see commands.conf
# outputheaders). SPLUNK_HOME and the rest of the environment are inherited.
#
# SPL usage (unchanged):
#   | brqueue -index main -index web [-dry_run true] [-roll_wait 15] ...
import os
import sys

_target = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                       "bucket_roller_queue")

if not os.access(_target, os.X_OK):
    sys.stderr.write(
        "brqueue launcher: %s is missing or not executable\n" % _target)
    sys.exit(1)

try:
    os.execv(_target, [_target] + sys.argv[1:])
except OSError as exc:  # pragma: no cover - exec failure is fatal anyway
    sys.stderr.write("brqueue launcher: exec %s failed: %s\n"
                     % (_target, exc))
    sys.exit(1)
