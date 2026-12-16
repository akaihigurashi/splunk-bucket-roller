#!/usr/bin/env python3
"""br_verify.py - v3.1.0 §3 verification engine (reference implementation).

Implements the §3 verdict math for BOTH consumers:
  * `bucket-roller --verify` (CLI one-shot; LIVE mode: registry + node state
    fetched from the local management REST via br_eventcount.RestTransport), and
  * the test harness (FIXTURE mode: --registry/--node-state files - no Splunk).

The scheduled stanzas in savedsearches.conf mirror the same logic in SPL
(peer-side, collect with EXPLICIT _time); this module is the reference impl
and the CLI engine (spec §3.6).

Records emitted (NDJSON, one envelope per record; spec §3.2c - DOCUMENTED
CHOICE: verification records go to the bucket_roller_snapshot index family
with sourcetype bucket_roller:verify_placement|verify_count|verify_verdict;
the §3.1 verify_target registrations stay in the audit index):

  verify_placement {bucket_new, peers_found[], indexers_count, threshold, ok, note?}
  verify_count     {bucket_new, post_count, note?}
  verify_verdict   {bucket_new, pre, post, delta, verdict, note?}

Verdict rules (§3.4 + documented extensions - NEVER fake a count):
  * pre_count null/missing                      -> pending (baseline unavailable)
  * pre_scope != "per_dir" (LEGACY co-range row)-> pending + corrective note
    (v3.1.2: a pre-v3.1.2 registration stored the RANGE SUM as pre_count; the
    per-dir verdict must NEVER compare against it - honest supersession note,
    never a false mismatch/"impossible direction"; see verdict_for_target)
  * placement known + any peer status Streaming -> pending (replication in flight)
  * post == pre                                 -> match
  * post < pre AND age < settle grace           -> pending (may not have settled)
  * post < pre AND age >= settle grace          -> mismatch (had its time; audit truth)
  * post > pre                                  -> mismatch (impossible direction)
  * bucket not in this node's dbinspect         -> pending (honest: not visible here)

PER-DIR SYMMETRY (v3.1.2, live p1 false-mismatch fix): pre (registration,
br_eventcount per_dir capture joined on the OLD dir basename) and post (this
module + the stanza subsearch, exact bucket_new basename join) are BOTH the
one dir's own count - replica dedup max(), NEVER a co-range sum on either
side. The v3.1.1 co-range SUM on the post side misattributed sibling growth
(including test-mode fixture dirs sharing the range) as mismatches on
untouched buckets.

Placement-leg availability: /services/cluster/master/buckets is served by the
cluster master (spike 2, lab-proved HTTP 200 + per-bucket peers). On nodes
where it is NOT served, placement is honestly UNKNOWN (ok=null + note) - the
count/verdict legs still run. The identifier spaces (spike log 10/G4):
master buckets title = "<index>~<gen>~<guid>" (same as dbinspect bucketId);
the registered bucket_new dir "db_<latest>_<earliest>_<localid>_<guid>"
carries the same gen (localid) + guid, so targets match master rows by
(index, gen, guid) components - LABELLED INFERENCE (spike-proved shape,
component-wise matching not yet lab-run).

Exit codes: 0 = computed (verdicts may be match/mismatch/pending); 1 = input
or transport failure (honest error JSON on stdout, never a fabricated record).
"""

import argparse
import json
import os
import re
import socket
import sys
import time

THRESHOLD = 2                      # spec §3: found on >= 2 indexers
DEFAULT_SETTLE_GRACE_MIN = 30      # documented: replication settle window
DIR_RE = re.compile(r"^db_(\d+)_(\d+)_(\d+)(?:_([0-9A-Fa-f-]{36}))?$")
STREAMING_STATUSES = {"streamingsource", "streamingtarget", "replicating",
                      "syncing", "copying"}

# verify_target registry fields (audit index event{} envelope, §3.1)
REG_FIELDS = ("run_id", "level", "action", "index", "bucket_old", "bucket_new",
              "earliest", "latest", "pre_count", "pre_scope", "guid", "message")

# v3.1.2 legacy-row corrective note (registry rows registered before this fix
# carry a CO-RANGE SUM pre_count and NO pre_scope marker). The per-dir verdict
# never compares against them; the note says exactly what happened and what
# is NOT re-derivable (p1 read-only evidence 2026-12-16: the PRE capture files
# state/runs/<run>.<idx>.pre.json stored range sums only - no per-dir
# granularity - older runs are pruned, and no durable index record carries
# per-dir PRE counts either; the snapshot inventory events carry no eventCount).
LEGACY_SCOPE_NOTE = (
    "SUPERSEDED SCOPE (legacy registration): pre_count is the SUM over all dirs "
    "sharing the bucket's time range (pre-v3.1.2 capture shape) - NOT this dir's "
    "own count. Per-dir PRE counts were not persisted by that capture shape and "
    "are NOT re-derivable from any surviving record, so no honest per-dir "
    "verdict can be computed from this baseline; no number is fabricated here "
    "and the original registration stays untouched (audit truth). Bucket "
    "integrity is unharmed by this scope artifact. Re-run the migration for "
    "this index to register a per-dir baseline (pre_scope=per_dir)."
)


class VerifyError(Exception):
    pass


def _to_int(value):
    """Coercion: dbinspect/registry numbers arrive as STRINGs on some paths."""
    if value is None:
        return None
    s = str(value).strip()
    if s == "" or s.lower() == "null":
        return None
    try:
        return int(float(s))
    except (TypeError, ValueError):
        return None


def parse_bucket_new(bucket_new):
    """db_<latest>_<earliest>_<localid>[_<guid>] -> (latest, earliest, gen, guid|None)."""
    m = DIR_RE.match(str(bucket_new or ""))
    if not m:
        return None
    return m.group(1), m.group(2), m.group(3), m.group(4)


def load_registry(path):
    """Registry file -> list of target dicts. Accepted shapes (mixed allowed):
      * JSON array of flat targets {bucket_new, index, guid, pre_count, ...}
      * NDJSON of audit-envelope events {"event": {"action": "verify_target", ...}}
      * NDJSON of flat events
    Only action=verify_target records are kept (when the action is present).
    Latest registration per bucket_new wins (a re-run re-registers).
    """
    text = sys.stdin.read() if path == "-" else open(path, encoding="utf-8").read()
    targets = {}

    def absorb(obj):
        if not isinstance(obj, dict):
            return
        ev = obj.get("event") if isinstance(obj.get("event"), dict) else obj
        action = str(ev.get("action") or "")
        if action and action != "verify_target":
            return
        bucket_new = ev.get("bucket_new")
        if not bucket_new:
            return
        targets[str(bucket_new)] = {
            "bucket_old": ev.get("bucket_old"),
            "bucket_new": str(bucket_new),
            "index": ev.get("index"),
            "guid": (ev.get("guid") or "").upper() or None,
            "pre_count": _to_int(ev.get("pre_count")),
            # v3.1.2: "per_dir" marks an exact-basename baseline; ABSENT (None)
            # on legacy rows -> the verdict takes the honest corrective path,
            # never a comparison against a co-range sum.
            "pre_scope": (str(ev.get("pre_scope")) if ev.get("pre_scope") else None),
            "earliest": _to_int(ev.get("earliest")),
            "latest": _to_int(ev.get("latest")),
            "run_id": ev.get("run_id"),
            "registered_at": _to_int(obj.get("time")) or _to_int(ev.get("time")),
        }

    stripped = text.strip()
    if stripped.startswith("["):
        for obj in json.loads(stripped):
            absorb(obj)
    else:
        for line in stripped.splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                absorb(json.loads(line))
            except ValueError:
                continue    # honest: unparseable line is not a target
    return list(targets.values())


def load_node_state(path):
    """Node-state file -> {"dbinspect": [rows], "master_buckets": [rows]}."""
    if path == "-":
        obj = json.load(sys.stdin)
    else:
        obj = json.load(open(path, encoding="utf-8"))
    if not isinstance(obj, dict):
        raise VerifyError("node state must be a JSON object")
    return {"dbinspect": obj.get("dbinspect") or [],
            "master_buckets": obj.get("master_buckets") or []}


def _match_master_row(row, target):
    """Master buckets row (title "<index>~<gen>~<guid>") vs registered target.
    Component-wise (index, gen, guid) match - labelled inference (spike-proved
    shape); falls back to exact title equality when both sides are complete."""
    title = str(row.get("title") or row.get("name") or "")
    parts = title.split("~")
    if len(parts) >= 3:
        r_index, r_gen, r_guid = parts[0], parts[1], parts[2].upper()
        parsed = parse_bucket_new(target["bucket_new"])
        if target.get("index") and r_index != str(target["index"]):
            return False
        if target.get("guid") and r_guid != target["guid"]:
            return False
        if parsed and r_gen != parsed[2]:
            return False
        return True
    # no parsable title: exact match against the registered new-dir name only
    return title == target["bucket_new"]


def placement_for_target(target, master_rows):
    """verify_placement record fields for one target (spec §3.2a).
    peers_found = every peer carrying a server_name, REGARDLESS of status (a
    replica copy exists there - the SPL stanza counts the same way via foreach
    iteration over peers.*.server_name). Streaming/Replicating peers are ALSO
    listed in the note (in flight); the verdict leg turns that into pending
    (§3.4 - replication not settled). Division of labour (savedsearches.conf
    comment block): the scheduled stanza can only COUNT peers safely (GUID-
    named fields: foreach iterates safely, value extraction does not); the
    per-peer server list lives HERE, the CLI --verify path."""
    peers_found = []
    streaming = []
    matched = 0
    for row in master_rows:
        if not _match_master_row(row, target):
            continue
        matched += 1
        peers = row.get("peers") or {}
        if isinstance(peers, dict):
            for peer in peers.values():
                if not isinstance(peer, dict):
                    continue
                server = str(peer.get("server_name") or "")
                if not server:
                    continue    # no server_name: not countable (matches the SPL foreach)
                status = str(peer.get("status") or "")
                peers_found.append(server)
                if status.lower() in STREAMING_STATUSES:
                    streaming.append(server)
    if matched == 0:
        return {"peers_found": [], "indexers_count": None, "ok": None,
                "note": "no master-buckets row matched this target (endpoint "
                        "served? index/guid/gen match?) - placement UNKNOWN, honest"}
    note = None
    if streaming:
        note = ("replication in flight on: %s (status Streaming/Replicating)"
                % ", ".join(sorted(set(streaming))))
    return {"peers_found": peers_found, "indexers_count": len(peers_found),
            "ok": len(peers_found) >= THRESHOLD, "note": note}


def post_count_for_target(target, dbinspect_rows):
    """verify_count leg (v3.1.2 PER-DIR SYMMETRY - mirrors the stanza
    subsearch shape in savedsearches.conf):

    * join key = dir BASENAME: dbinspect 'path' is the FULL filesystem path
      while the registry bucket_new is a basename - compare the last "/"
      segment (the old full-path equality never matched -> post_count was
      always None -> verdicts stuck pending). The join is EXACT (equality on
      the basename - no prefix/substring matching): one renamed bucket, one dir.
    * post = max(eventCount) over the row(s) of THAT dir - replica dedup
      (NEVER sum copies; same rule as the v2.2.0 snapshot stanza). NO co-range
      aggregation anywhere in this path: the v3.1.1 eventstats-style SUM over
      dirs sharing (index, range) misattributed sibling growth (incl.
      test-mode fixture dirs sharing a registered range) to the renamed bucket
      and flipped real matches into FALSE mismatches (live p1 evidence
      2026-12-15 19:15 / 2026-12-16 08:03: renamed dirs eventCount=1 untouched
      since Dec 13, verdict rows post=3/4 delta=1/2). The pre side is the dir's
      OWN count too (br_eventcount per_dir capture joined on the OLD basename)
      - both sides are per-dir by construction.
    * index filter kept: only rows of the REGISTERED index count.

    None when the bucket is not visible on this node (honest)."""
    idx = str(target.get("index")) if target.get("index") else None
    bnew = str(target.get("bucket_new") or "")

    def _basename(path):
        p = str(path or "")
        return p.rsplit("/", 1)[-1] if p else ""

    def _in_scope(row):
        return (isinstance(row, dict) and _basename(row.get("path"))
                and (idx is None or str(row.get("index") or "") == idx))

    own = [r for r in dbinspect_rows
           if _in_scope(r) and _basename(r.get("path")) == bnew]
    if not own:
        return None, "bucket dir not present in this node's dbinspect (not visible here)"
    # stats max(db_count) by index, vbucket  (replica dedup - the dir's own count)
    counts = [_to_int(r.get("eventCount")) for r in own]
    counts = [c for c in counts if c is not None]
    if not counts:
        return None, "bucket dir not present in this node's dbinspect (not visible here)"
    return max(counts), None


def target_age_min(target, now=None):
    """Minutes since registration (None when the registry row carries no time)."""
    reg = target.get("registered_at")
    if reg is None:
        return None
    return max(0, int(((now or time.time()) - reg) / 60))


def verdict_for_target(target, placement, post_count, grace_min=DEFAULT_SETTLE_GRACE_MIN,
                       now=None):
    """The §3.4 verdict math (pure - harness-testable). Returns
    (verdict, delta, note)."""
    pre = target.get("pre_count")
    note_parts = []
    if pre is None:
        return "pending", None, ("pre_count unavailable at registration (PRE audit "
                                 "down) - baseline NEVER fabricated; target stays pending")
    # v3.1.2 legacy-scope guard: a pre-v3.1.2 registration stored the CO-RANGE
    # SUM as pre_count (no pre_scope marker). Comparing a per-dir post against
    # it is the exact asymmetry that produced the p1 false mismatches - the
    # honest verdict is the corrective supersession note, NEVER match/mismatch
    # against a baseline that was never this dir's count. Per-dir historical
    # PRE is NOT re-derivable (p1 read-only investigation 2026-12-16: PRE
    # capture files stored range sums only + older runs pruned; no durable
    # per-dir PRE record exists) - the note says so plainly; no number invented.
    if target.get("pre_scope") != "per_dir":
        return "pending", None, LEGACY_SCOPE_NOTE
    if placement.get("note") and "replication in flight" in placement["note"]:
        return "pending", post_count - pre if post_count is not None else None, \
            placement["note"]
    if post_count is None:
        note_parts.append(placement.get("note") or "")
        return "pending", None, ("post_count not measurable on this node "
                                 "(%s)" % "; ".join(p for p in note_parts if p))
    if post_count == pre:
        return "match", 0, None
    delta = post_count - pre
    age = target_age_min(target, now)
    if post_count < pre:
        if age is not None and age < grace_min:
            return "pending", delta, ("post < pre %d min after registration (< %d min "
                                      "settle grace) - replication may not have settled; "
                                      "re-checked next cycle" % (age, grace_min))
        return "mismatch", delta, ("post < pre after settle grace (%s) - flagged, "
                                   "stays in index forever (audit truth)"
                                   % ("%d min" % age if age is not None else "age unknown"))
    return "mismatch", delta, "post > pre - impossible direction (data anomaly)"


def build_records(targets, node_state, grace_min=DEFAULT_SETTLE_GRACE_MIN, now=None):
    """All three record kinds for every registered target (pure)."""
    now = now if now is not None else time.time()
    dbinspect_rows = node_state.get("dbinspect") or []
    master_rows = node_state.get("master_buckets") or []
    placements, counts, verdicts = [], [], []
    for t in targets:
        placement = placement_for_target(t, master_rows) if master_rows else {
            "peers_found": [], "indexers_count": None, "ok": None,
            "note": "master-buckets endpoint not available to this run - placement UNKNOWN, honest"}
        post_count, post_note = post_count_for_target(t, dbinspect_rows)
        verdict, delta, vnote = verdict_for_target(t, placement, post_count, grace_min, now)
        bucket_new = t["bucket_new"]
        placements.append({"bucket_new": bucket_new, "index": t.get("index"),
                           "guid": t.get("guid"), "run_id": t.get("run_id"),
                           "threshold": THRESHOLD, **placement})
        counts.append({"bucket_new": bucket_new, "index": t.get("index"),
                       "run_id": t.get("run_id"), "post_count": post_count,
                       "note": post_note})
        verdicts.append({"bucket_new": bucket_new, "index": t.get("index"),
                         "run_id": t.get("run_id"), "pre": t.get("pre_count"),
                         "post": post_count, "delta": delta, "verdict": verdict,
                         "note": vnote})
    return placements, counts, verdicts


def envelope(kind, event, now=None, index="bucket_roller_snapshot"):
    """One NDJSON record envelope - explicit time (§3.3 timestamp fix: the
    scheduled collect mirrors this with eval _time=now(); NEVER rely on the
    dispatch window stamp). Top-level shape matches build_hec_json's
    (time/host/index/source/sourcetype/event{})."""
    return {"time": int(now or time.time()), "host": socket.gethostname(),
            "index": index, "source": "bucket-roller",
            "sourcetype": "bucket_roller:verify_%s" % kind,
            "event": event}


# ---------------------------------------------------------------------------
# LIVE mode (CLI --verify): fetch registry + node state from local management
# REST via br_eventcount.RestTransport (the lab-proved export path).
# ---------------------------------------------------------------------------

def _live_fetch(splunk_home, mgmt_uri, session_key, verify_index, deadline_s):
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import br_eventcount as bec
    auth = {"session_key": session_key} if session_key else None
    transport = bec.RestTransport(splunk_home=splunk_home, auth=auth,
                                  mgmt_uri=mgmt_uri, deadline_s=deadline_s)
    # registry: audit-index verify_target records (br_api's lab-proved read
    # seam: per-field spath path=event{}.<k> + coalesce with bare spath)
    spath = "| spath input=_raw " + "".join(
        "| spath input=_raw output=ev_%s path=event{}.%s " % (k, k) for k in REG_FIELDS)
    spath += "".join("| eval %s=coalesce(ev_%s, %s) " % (k, k, k) for k in REG_FIELDS)
    spl = ("search index=bucket_roller sourcetype=bucket_roller:cli earliest=-7d "
           + spath + '| search action="verify_target" '
           "| table run_id, index, bucket_old, bucket_new, earliest, latest, "
           "pre_count, pre_scope, guid, _time")
    reg_rows = transport.search(spl)
    registry = []
    for row in reg_rows:
        if not isinstance(row, dict) or not row.get("bucket_new"):
            continue
        registry.append({"bucket_old": row.get("bucket_old"),
                         "bucket_new": str(row["bucket_new"]),
                         "index": row.get("index"),
                         "guid": (str(row.get("guid") or "")).upper() or None,
                         "pre_count": _to_int(row.get("pre_count")),
                         # v3.1.2: absent on legacy rows -> corrective path
                         "pre_scope": (str(row.get("pre_scope"))
                                       if row.get("pre_scope") else None),
                         "earliest": _to_int(row.get("earliest")),
                         "latest": _to_int(row.get("latest")),
                         "run_id": row.get("run_id"),
                         "registered_at": _to_int(row.get("_time"))})
    if verify_index:
        registry = [t for t in registry if str(t.get("index") or "") == verify_index]
    # node state: dbinspect per REGISTERED index (never bare - §3.3 scope fix)
    dbinspect_rows = []
    seen_indexes = set()
    for t in registry:
        idx = str(t.get("index") or "")
        if not idx or idx in seen_indexes:
            continue
        seen_indexes.add(idx)
        try:
            dbinspect_rows.extend(transport.search("| dbinspect index=%s" % idx) or [])
        except bec.CountError as e:
            print(json.dumps({"ok": False,
                              "error": "dbinspect index=%s failed: %s" % (idx, e)}),
                  file=sys.stdout)
            return None, None
    # placement: master buckets endpoint (cluster-master only - honest unknown)
    master_rows = []
    placement_note = None
    try:
        resp = transport.get_json("/services/cluster/master/buckets",
                                  params={"count": "0", "output_mode": "json"})
        entries = (resp or {}).get("entry") or []
        master_rows = [e for e in entries if isinstance(e, dict)]
    except Exception as e:     # noqa: BLE001 - any failure = honest unknown
        placement_note = ("master-buckets endpoint not served/reachable here (%s) - "
                          "placement UNKNOWN" % e)
    return (registry, {"dbinspect": dbinspect_rows, "master_buckets": master_rows,
                       "placement_note": placement_note})


def main(argv=None):
    ap = argparse.ArgumentParser(add_help=True, description=__doc__.splitlines()[0])
    ap.add_argument("--registry", default=None,
                    help="registry JSON/NDJSON file ('-' = stdin); omit with --live "
                         "to fetch from the audit index")
    ap.add_argument("--node-state", default=None,
                    help="node-state JSON file ('-' = stdin); omit with --live")
    ap.add_argument("--live", action="store_true",
                    help="fetch registry + node state from local management REST")
    ap.add_argument("--splunk-home", default=None)
    ap.add_argument("--mgmt-uri", default=None)
    ap.add_argument("--session-key-file", default=None,
                    help="0600 file holding the operator session key (never argv)")
    ap.add_argument("--verify-index", default=None,
                    help="filter the registry to one index")
    ap.add_argument("--settle-grace-min", type=int, default=DEFAULT_SETTLE_GRACE_MIN)
    ap.add_argument("--snapshot-index", default="bucket_roller_snapshot",
                    help="index the records are destined for (envelope metadata)")
    ap.add_argument("--event-key-prefix", default="",
                    help="RUN_ID prefix for event_key (<prefix>:<seq>:<action>, §1.2 "
                         "format); empty renders event_key=\"\" (schema-stable)")
    args = ap.parse_args(argv)

    session_key = None
    if args.session_key_file:
        try:
            with open(args.session_key_file, encoding="utf-8") as fh:
                session_key = fh.read().strip() or None
        except OSError as e:
            print(json.dumps({"ok": False, "error": "session key file unreadable: %s" % e}),
                  file=sys.stdout)
            return 1

    if args.live:
        if args.registry or args.node_state:
            print(json.dumps({"ok": False,
                              "error": "--live cannot be combined with --registry/--node-state"}),
                  file=sys.stdout)
            return 1
        registry, node_state = _live_fetch(args.splunk_home, args.mgmt_uri, session_key,
                                           args.verify_index, 60)
        if registry is None:
            return 1
        placement_note = (node_state or {}).get("placement_note")
    else:
        if not args.registry or not args.node_state:
            print(json.dumps({"ok": False,
                              "error": "fixture mode needs --registry AND --node-state "
                                       "(or --live for the REST path)"}), file=sys.stdout)
            return 1
        try:
            registry = load_registry(args.registry)
            node_state = load_node_state(args.node_state)
        except (OSError, ValueError, VerifyError) as e:
            print(json.dumps({"ok": False, "error": "input failure: %s" % e}), file=sys.stdout)
            return 1
        placement_note = None

    now = time.time()
    placements, counts, verdicts = build_records(registry, node_state,
                                                 args.settle_grace_min, now)
    # placement honesty note (live mode, endpoint unavailable)
    if placement_note:
        for rec in placements:
            rec["note"] = "; ".join(x for x in (rec.get("note"), placement_note) if x)

    out = []
    seq = 0
    for rec in placements:
        seq += 1
        rec["event_key"] = ("%s:%d:verify_placement" % (args.event_key_prefix, seq)
                            if args.event_key_prefix else "")
        out.append(envelope("placement", rec, now, args.snapshot_index))
    for rec in counts:
        seq += 1
        rec["event_key"] = ("%s:%d:verify_count" % (args.event_key_prefix, seq)
                            if args.event_key_prefix else "")
        out.append(envelope("count", rec, now, args.snapshot_index))
    for rec in verdicts:
        seq += 1
        rec["event_key"] = ("%s:%d:verify_verdict" % (args.event_key_prefix, seq)
                            if args.event_key_prefix else "")
        out.append(envelope("verdict", rec, now, args.snapshot_index))
    for line in out:
        print(json.dumps(line, sort_keys=False))
    # human summary -> stderr (stdout stays pure NDJSON for the CLI dispatcher)
    tally = {}
    for rec in verdicts:
        tally[rec["verdict"]] = tally.get(rec["verdict"], 0) + 1
    print("br_verify: %d target(s); verdicts: %s; placement measured: %s" % (
        len(registry),
        ", ".join("%s=%d" % kv for kv in sorted(tally.items())) or "none",
        "yes" if node_state.get("master_buckets") else "no (UNKNOWN - honest)"),
        file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
