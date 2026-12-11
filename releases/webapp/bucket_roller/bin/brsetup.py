#!/usr/bin/env python3
# brsetup - Python launcher for the bucket_roller_setup bash adapter.
#
# WHY THIS EXISTS: identical to brqueue.py - Splunk 9.2.1 will not exec an
# extension-less bash custom search command from an app's bin/, but it does exec
# a `type = python` stanza with a `.py` filename (both live-verified on
# akasplunk 2026-12-10). This thin launcher execs the existing
# bucket_roller_setup bash adapter with argv UNCHANGED, so the setup actions
# (status / create_indexes / create_hec / detect) keep exactly ONE
# implementation. stdout / stderr / exit code pass through via execv.
#
# SPL usage (unchanged):
#   | brsetup                      (status)
#   | brsetup -action create_indexes
#   | brsetup -action create_hec
import os
import sys

_target = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                       "bucket_roller_setup")

if not os.access(_target, os.X_OK):
    sys.stderr.write(
        "brsetup launcher: %s is missing or not executable\n" % _target)
    sys.exit(1)

try:
    os.execv(_target, [_target] + sys.argv[1:])
except OSError as exc:  # pragma: no cover - exec failure is fatal anyway
    sys.stderr.write("brsetup launcher: exec %s failed: %s\n"
                     % (_target, exc))
    sys.exit(1)
