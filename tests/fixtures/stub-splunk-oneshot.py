#!/usr/bin/env python3
"""Stub `splunk` binary that forwards `add oneshot <file> -index X -sourcetype Y`
to the auth-enforcing stub splunkd's oneshot REST endpoint WITH the operator
session key. Lets the REAL CLI spool-drain path (oneshot_spool_drain ->
oneshot_ingest -> run_splunk) deliver into the stub INDEX, proving spool
re-delivery end-to-end without editing bin/. Env: BR_STUB_URL, BR_STUB_KEY.
Other subcommands are no-op success (status/version) so sourcing the CLI is quiet.
"""
import os
import sys
import urllib.parse
import urllib.request


def main():
    argv = sys.argv[1:]
    if argv[:2] == ["add", "oneshot"] and len(argv) >= 3:
        path = argv[2]
        idx = argv[argv.index("-index") + 1] if "-index" in argv else "bucket_roller"
        st = argv[argv.index("-sourcetype") + 1] if "-sourcetype" in argv else ""
        base = os.environ.get("BR_STUB_URL", "")
        key = os.environ.get("BR_STUB_KEY", "fixture-operator-session-key")
        if not base:
            return 1
        data = urllib.parse.urlencode(
            {"name": path, "index": idx, "sourcetype": st, "output_mode": "json"}).encode()
        req = urllib.request.Request(base + "/services/data/inputs/oneshot", data=data,
                                     headers={"Authorization": "Splunk " + key})
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                return 0 if resp.status in (200, 201) else 1
        except Exception:
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
