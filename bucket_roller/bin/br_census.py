#!/usr/bin/env python3
"""br_census.py - v3.2.0 CM census: the measured >=2-indexer placement proof.

Owner hard requirement 3: "every legacy bucket on at least 2 different
indexers", PROVEN in the audit logs. The census is the CM-position
supplement: the app on a cluster MANAGER queries
`rest /services/cluster/master/buckets` locally (served on the CM - a
legitimate local session; NO remote CLI anywhere) and logs per-bucket
measured peers_total + status. Member-side installs keep today's behavior
(cluster-ack + rf intent via the placement_ack stanza); the census is the
CM-side measurement.

Row contract (for the later UI surfacing) - sourcetype
bucket_roller:census_placement, NO run attribution (census rows are
periodic cluster-state measurements, not run records):

    {bucket_new, guid, index, rec_index, peers_total, status, ok, note}

  * bucket_new = the master-view title ("<index>~<gen>~<guid>") VERBATIM -
    the only bucket identifier the CM master view provides. It is NOT a
    renamed db-dir name (the CM cannot see peer filesystems; the db dir
    carries latest/earliest epochs the master rows do not). Same
    identifier space as dbinspect bucketId on members (spike log 10/G4),
    so a consumer can tie census rows to dbinspect/registry rows by
    (index, gen, guid) components. No reconstruction, no fabrication.
  * guid/index parsed from the title components (upper(guid)); rec_index
    follows the collect-collision pattern: `collect` RENAMES a result
    field named `index` to `orig_index` on metadata collision, so every
    row ALSO carries its own index under rec_index (verbatim survivor).
  * ok = "true"/"false" STRING branches (DEFECT I: Splunk 9.4 FATALs on
    boolean results assigned in eval - the stanza mirrors this shape and
    br_api normalizes via str(v).lower()).
  * peers_total counts peers carrying a server_name - REGARDLESS of
    status (a replica copy exists there; streaming replicas count). A peer
    WITHOUT server_name is not countable (same rule as the SPL foreach
    peers.*.server_name idiom and br_verify.placement_for_target).

Target scope decision (v3.2.0 recon, CM 172.20.20.91, 2026-12-16):
  The registration registry (index=bucket_roller) is NOT readable on the
  CM - the CM carries only 13 internal indexes (no bucket_roller*). The
  census therefore CANNOT join per-run registered targets; scope is a
  stanza-configured rule: every bucket the endpoint serves, MINUS
  internal indexes (Splunk convention: "_" prefix = internal telemetry;
  the owner requirement is about legacy USER buckets). The rule adapts to
  new user indexes (never silently skips them). Overrides: scope_indexes
  (explicit allow-list = the documented narrow alternative) /
  include_internal=True (full coverage). Unparsable titles are SKIPPED
  (counted, never fabricated) - the stanza mirrors with the skip_class
  classification (`where skip_class=="in_scope"`) AND, since v3.2.2, emits
  this very tally as ONE bucket_roller:census_summary event per run WHEN at
  least one row survives the scope filter (all-rows-excluded -> no summary
  event: honest empty census - see the stanza comment): the
  counts are DERIVED from the same classified pass (eventstats tallies ride
  the census_placement rows through the collect pass-through; a stats
  max() aggregates them - never a subsearch, never seeded zeros), so the
  operator sees what left the census on BOTH paths (CENSUS_SUMMARY_
  SOURCETYPE = the lockstep constant).

Status: per-peer search_state/status values live in GUID-named peers.*
fields. SPL foreach CANNOT safely EXTRACT values from such field names
(documented caveat - dashes/periods make <<FIELD>> unpredictable; quoted
<<FIELD>> yields the NAME). That is why the placement leg splits
counting=SPL / per-peer detail=Python (br_verify.py) - the census keeps
the same division: this module (Python) does the SAFE per-peer
extraction (bucket status aggregates peer values: Searchable/Complete,
replication-in-flight + server list); the stanza derives a count-based
status (rep_count_by_site vs search_count_by_site, single default site)
with an honest "unknown" fallback. NEVER a fabricated status.

EMIT SEAM (single documented decision point - owner decision FINAL
2026-12-16, verbatim: "everything needs to be inside of indexes. no
hec"): census_emit_target() is THE seam - one function, one place where
a census row's destination is decided. Default: CM-local emit into
bucket_roller_snapshot (the [bucket_roller_census] stanza's collect
target matches these constants; harness test pins the lockstep).

  DELIVERY HOOK - None is FINAL, not a TODO: census rows are INDEXED
  EVENTS ONLY - no HEC, no cross-node delivery, no firewall exposure.
  CM-local index + an audit-time search of that index ON THE CM is the
  chosen requirement-3 proof path. There is NO cross-node delivery,
  ever, without a new owner order.

  DESIGN CONSEQUENCE (of the decision above, not an open question): the
  CM is NOT in the indexing tier (mode=manager; peer/buckets answers 503
  "Cluster peer is not enabled on this node") and carries NO
  bucket_roller_snapshot index locally (recon evidence 2026-12-16) -
  CM-local census rows are (a) likely to error until an operator
  creates the index on the CM, and (b) NOT readable through the p1-side
  audit path even if created (p1 UI/proof-check reads peer-local
  indexes; the CM is not a search peer there). The requirement-3 proof
  is therefore searched on the CM at proof time.

Exit codes: 0 = computed (rows MAY be zero - that is honest); 1 = input
or transport failure (honest error JSON on stdout, never a fabricated
row).
"""

import argparse
import json
import os
import socket
import sys
import time

THRESHOLD = 2          # owner hard requirement 3: >= 2 different indexers

# --- EMIT SEAM constants (the single documented destination decision) -------
CENSUS_EMIT_INDEX = "bucket_roller_snapshot"
CENSUS_SOURCETYPE = "bucket_roller:census_placement"
# v3.2.2 EXCLUSION-TALLY parity hook (the minimal seam extension - the row
# seam above is UNCHANGED): the [bucket_roller_census] stanza emits ONE
# summary event per run ALONGSIDE the bucket rows WHEN at least one row
# survives the scope filter (all-rows-excluded -> no summary event: honest
# empty census - see the stanza comment) - same emit index,
# sourcetype CENSUS_SUMMARY_SOURCETYPE - carrying the SAME three skip
# buckets census_rows() returns (internal / out_of_scope / unparsable) +
# total_master_rows / emitted_rows / the ok true/false split. The counts
# are DERIVED from the same classified pass (eventstats tallies ride the
# census_placement rows through the collect pass-through; a stats max()
# aggregates them - never a subsearch, never seeded zeros). The stanza's
# summary collect clause MUST match this constant (harness test 161 pins
# the lockstep + the derivation, same pattern as test 152 for the row seam)
# - changing it = changing BOTH sides together, never one side alone.
CENSUS_SUMMARY_SOURCETYPE = "bucket_roller:census_summary"

# DELIVERY HOOK - None is FINAL (owner decision 2026-12-16, verbatim:
# "everything needs to be inside of indexes. no hec"): census rows are
# indexed events only - no HEC, no cross-node delivery, no firewall
# exposure; the requirement-3 proof is searched on the CM at audit time.
# See the module docstring. Do NOT replace with a delivery mechanism
# without a NEW owner order.
DELIVERY_HOOK = None

EMIT_HONEST_NOTE = (
    "CM-local emit (FINAL by owner decision 2026-12-16: indexes only, no "
    "HEC): the census runs on the cluster MANAGER, which is NOT in the "
    "indexing tier (mode=manager; peer/buckets 503) and carries no "
    "bucket_roller_snapshot index locally (recon 2026-12-16) - CM-local "
    "census rows are NOT readable through the p1-side audit path (p1 "
    "UI/proof-check reads peer-local indexes). That is a DESIGN "
    "CONSEQUENCE of the decision, not an open question: rows are CM-local "
    "by design and the requirement-3 proof is searched on the CM at audit "
    "time. No cross-node delivery, ever, without a new owner order. This "
    "note is topology truth, not a measurement."
)

# peer status values that mean replication is IN FLIGHT (mirrors
# br_verify.STREAMING_STATUSES - same vocabulary, same honesty rule).
STREAMING_STATUSES = {"streamingsource", "streamingtarget", "replicating",
                      "syncing", "copying"}


def census_emit_target():
    """THE emit seam (v3.2.0): where a census row's destination is decided.

    Returns the seam dict: index + sourcetype + delivery_hook (None = FINAL
    CM-local by owner decision 2026-12-16: indexes only, no HEC) + the
    honest note about p1 audit-path visibility (a DESIGN CONSEQUENCE of the
    decision, not an open question). The [bucket_roller_census] stanza's
    collect clause MUST match index/sourcetype (harness test pins the
    lockstep). Changing the destination = changing THIS function + the
    stanza together, never one side alone - and never without a NEW owner
    order.
    """
    return {
        "index": CENSUS_EMIT_INDEX,
        "sourcetype": CENSUS_SOURCETYPE,
        "delivery_hook": DELIVERY_HOOK,
        "honest_note": EMIT_HONEST_NOTE,
    }


def parse_title(title):
    """Master-view title "<index>~<gen>~<guid>" -> (index, gen, guid|None).

    Mirrors the stanza scope EXACTLY: the stanza's skip_class case returns
    "unparsable" for exactly this shape (the row filter is
    `where skip_class=="in_scope"`), so this returns
    None ONLY when the index component is empty/unparsable (no honest bucket
    identity -> census_rows SKIPS and COUNTS it, never fabricates one). gen
    and guid may be absent on a malformed/short title: gen -> "" and
    guid -> None are the HONEST values (the stanza's mvindex(...,2) yields
    null the same way) - we never invent a guid to fill the gap. Recon
    2026-12-16: all 286 CM titles were well-formed <index>~<gen>~<guid>, so
    the short-title path is a robustness guard, not the common case.
    """
    t = str(title or "")
    if not t:
        return None
    parts = t.split("~")
    index = parts[0]
    if not index:
        return None            # mirrors `where isnotnull(m_index)` - no identity
    gen = parts[1] if len(parts) > 1 else ""
    guid = parts[2].upper() if len(parts) > 2 and parts[2] else None
    return index, gen, guid


def row_title(row):
    """The master row's title field (rest shape: `title`; raw REST entry
    shape: `name`) - same tolerance as br_verify._match_master_row."""
    return str(row.get("title") or row.get("name") or "")


def _peers_of(row):
    """The peers dict from EITHER shape: flat (top-level `peers` - the
    SPL-flattened / fixture shape) or a raw REST entry (peers nested under
    `content` - what /services/cluster/master/buckets actually returns; the
    SPL `| rest` flattens content.* to top-level, Python does not). Both are
    honest inputs; neither shape is normalized away."""
    peers = row.get("peers")
    if isinstance(peers, dict):
        return peers
    content = row.get("content")
    if isinstance(content, dict) and isinstance(content.get("peers"), dict):
        return content["peers"]
    return {}


def count_peers(row):
    """peers_total = count of peers carrying a server_name, REGARDLESS of
    status (a replica copy exists there). Mirrors the SPL foreach
    peers.*.server_name counting: a peer WITHOUT server_name is not
    countable (br_verify.placement_for_target rule). Returns
    (peers_total, servers)."""
    peers = _peers_of(row)
    servers = []
    for peer in peers.values():
        if not isinstance(peer, dict):
            continue
        server = str(peer.get("server_name") or "")
        if server:
            servers.append(server)
    return len(servers), servers


def status_for_row(row):
    """Bucket-level status by SAFE Python per-peer extraction (the SPL side
    cannot extract values from GUID-named fields - documented foreach
    caveat; that division of labour is why this module exists).

    Returns (status, note_fragment):
      * no countable peers                      -> "unknown" + honest note
      * any peer Streaming/Replicating          -> "replication-in-flight"
        + the server list in the note (peers_total still counts them)
      * all peers Searchable AND Complete       -> "Searchable/Complete"
      * any peer Searchable                     -> "Searchable"
      * unrecognised values                     -> "unknown" + honest note
    NEVER a fabricated status: unknown is the honest answer, not a guess.
    """
    peers = _peers_of(row)
    if not peers:
        return "unknown", ("no peer entries in the master row - status "
                           "UNKNOWN (honest)")
    countable = 0
    streaming = []
    searchable = 0
    complete = 0
    for peer in peers.values():
        if not isinstance(peer, dict):
            continue
        if not str(peer.get("server_name") or ""):
            continue        # not countable (matches the SPL foreach rule)
        countable += 1
        st = str(peer.get("status") or "").lower()
        ss = str(peer.get("search_state") or "").lower()
        if st in STREAMING_STATUSES:
            streaming.append(str(peer.get("server_name")))
        if ss == "searchable":
            searchable += 1
        if st == "complete":
            complete += 1
    if countable == 0:
        return "unknown", ("no countable peer (server_name absent) in the "
                           "master row - status UNKNOWN (honest)")
    if streaming:
        return "replication-in-flight", (
            "replication in flight on: %s (status Streaming/Replicating); "
            "peers_total counts replica copies regardless of state"
            % ", ".join(sorted(set(streaming))))
    if searchable == countable and complete == countable:
        return "Searchable/Complete", None
    if searchable > 0:
        return "Searchable", None
    return "unknown", ("peer status/search_state values unrecognised - "
                       "status UNKNOWN (honest)")


def census_rows(entries, scope_indexes=None, include_internal=False):
    """Census rows for master/buckets entries (pure; the reference impl the
    stanza SPL mirrors).

    Scope (documented decision - recon 2026-12-16: registry NOT CM-readable,
    so scope = stanza-configured rule, NOT a registry join):
      * default: every bucket served, MINUS internal indexes ("_" prefix)
      * scope_indexes: explicit allow-list (narrow alternative; wins over
        the internal exclusion)
      * include_internal=True: full coverage

    Returns (rows, skipped) where skipped is an honest tally
    {"internal": n, "out_of_scope": n, "unparsable": n} - every excluded row
    is COUNTED (the operator sees what left the census), never silently
    dropped and never fabricated back in. v3.2.2 parity: the stanza emits
    this tally as ONE bucket_roller:census_summary event per run WHEN at
    least one row survives the scope filter (all-rows-excluded -> none:
    honest empty census), DERIVED from the same classified pass (same
    three buckets - CENSUS_SUMMARY_SOURCETYPE).
    """
    rows = []
    skipped = {"internal": 0, "out_of_scope": 0, "unparsable": 0}
    for entry in entries or []:
        if not isinstance(entry, dict):
            skipped["unparsable"] += 1
            continue
        title = row_title(entry)
        parsed = parse_title(title)
        if parsed is None:
            skipped["unparsable"] += 1
            continue
        index, _gen, guid = parsed
        if scope_indexes:
            if index not in scope_indexes:
                skipped["out_of_scope"] += 1
                continue
        elif not include_internal and index.startswith("_"):
            skipped["internal"] += 1
            continue
        peers_total, _servers = count_peers(entry)
        status, status_note = status_for_row(entry)
        ok = "true" if peers_total >= THRESHOLD else "false"
        if ok == "true":
            note = ("measured on %d indexer replica(s) from the CM master "
                    "view - >=%d requirement met; per-peer server/status "
                    "detail: bin/br_census.py" % (peers_total, THRESHOLD))
        else:
            note = ("measured on %d indexer replica(s) - BELOW the >=%d "
                    "requirement (owner hard requirement 3); periodic "
                    "cluster-state measurement, not a run record"
                    % (peers_total, THRESHOLD))
        if status_note:
            note += "; " + status_note
        note += ("; emit: CM-local %s via the br_census.py EMIT seam (owner "
                 "decision 2026-12-16: indexes only, no HEC - rows are "
                 "CM-local by design; requirement-3 proof searched on the CM "
                 "at audit time)" % CENSUS_EMIT_INDEX)
        rows.append({
            "bucket_new": title,          # master-view title VERBATIM (see
                                          # module docstring - not a db-dir)
            "index": index,
            "rec_index": index,           # collect-collision pattern
            "guid": guid,
            "peers_total": peers_total,
            "status": status,
            "ok": ok,                     # STRING branches (DEFECT I)
            "note": note,
        })
    return rows, skipped


def envelope(row, now=None, index=None):
    """One NDJSON record envelope - explicit time (the scheduled collect
    mirrors this with eval _time=now(); NEVER rely on the dispatch-window
    stamp). Shape matches br_verify.envelope / build_hec_json (time/host/
    index/source/sourcetype/event{}). NO run attribution: census rows are
    periodic cluster-state measurements, not run records."""
    return {"time": int(now if now is not None else time.time()),
            "host": socket.gethostname(),
            "index": index or CENSUS_EMIT_INDEX,
            "source": "bucket-roller",
            "sourcetype": CENSUS_SOURCETYPE,
            "event": row}


# ---------------------------------------------------------------------------
# Input loading + LIVE mode (mirror br_verify's transport discipline).
# ---------------------------------------------------------------------------

def load_entries(path):
    """Master/buckets input -> list of entry dicts. Accepted shapes:
    {'entry': [...]} (REST response) or a bare [...] list. '-' = stdin."""
    if path == "-":
        obj = json.load(sys.stdin)
    else:
        with open(path, encoding="utf-8") as fh:
            obj = json.load(fh)
    if isinstance(obj, dict):
        entries = obj.get("entry")
        if not isinstance(entries, list):
            raise ValueError("master-buckets object carries no 'entry' list")
        return entries
    if isinstance(obj, list):
        return obj
    raise ValueError("master-buckets input must be a JSON object or list")


def endpoint_unavailable_note(exc):
    """The honest UNKNOWN note when the endpoint is not served/reachable
    (mirrors br_verify's placement honesty idiom - never fabricate)."""
    return ("master-buckets endpoint not served/reachable here (%s) "
            "- census UNKNOWN, honest" % exc)


def _live_fetch(splunk_home, mgmt_uri, session_key):
    """LIVE mode: fetch /services/cluster/master/buckets from the LOCAL
    management REST (br_eventcount.RestTransport - the lab-proved path).
    Returns (entries, note): transport failure = ([], honest UNKNOWN note) -
    the census computed zero rows honestly, never fabricated."""
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import br_eventcount as bec
    auth = {"session_key": session_key} if session_key else None
    try:
        transport = bec.RestTransport(splunk_home=splunk_home, auth=auth,
                                      mgmt_uri=mgmt_uri, deadline_s=60)
        resp = transport.get_json("/services/cluster/master/buckets",
                                  params={"count": "0", "output_mode": "json"})
    except Exception as e:     # noqa: BLE001 - any failure = honest UNKNOWN
        return [], endpoint_unavailable_note(e)
    entries = (resp or {}).get("entry")
    if not isinstance(entries, list):
        return [], endpoint_unavailable_note("response carried no entry list")
    return entries, None


def main(argv=None):
    ap = argparse.ArgumentParser(
        add_help=True, description=__doc__.splitlines()[0])
    ap.add_argument("--master-buckets", default=None,
                    help="master/buckets JSON file ('-' = stdin); REST shape "
                         "{'entry': [...]} or a bare list; omit with --live")
    ap.add_argument("--live", action="store_true",
                    help="fetch /services/cluster/master/buckets from the "
                         "local management REST (CM position)")
    ap.add_argument("--splunk-home", default=None)
    ap.add_argument("--mgmt-uri", default=None)
    ap.add_argument("--session-key-file", default=None,
                    help="0600 file holding the operator session key (never argv)")
    ap.add_argument("--scope-indexes", default=None,
                    help="comma-separated index allow-list (stanza-configured "
                         "scope override; wins over the internal exclusion)")
    ap.add_argument("--include-internal", action="store_true",
                    help="census internal ('_'-prefixed) indexes too")
    ap.add_argument("--show-emit-seam", action="store_true",
                    help="print the EMIT seam (index/sourcetype/delivery "
                         "hook + honest note) and exit - no rows")
    ap.add_argument("--snapshot-index", default=CENSUS_EMIT_INDEX,
                    help="envelope index metadata (default: the emit-seam index)")
    args = ap.parse_args(argv)

    if args.show_emit_seam:
        print(json.dumps(census_emit_target(), indent=2))
        return 0

    session_key = None
    if args.session_key_file:
        try:
            with open(args.session_key_file, encoding="utf-8") as fh:
                session_key = fh.read().strip() or None
        except OSError as e:
            print(json.dumps({"ok": False,
                              "error": "session key file unreadable: %s" % e}),
                  file=sys.stdout)
            return 1

    fetch_note = None
    if args.live:
        if args.master_buckets:
            print(json.dumps({"ok": False,
                              "error": "--live cannot be combined with "
                                       "--master-buckets"}), file=sys.stdout)
            return 1
        entries, fetch_note = _live_fetch(args.splunk_home, args.mgmt_uri,
                                          session_key)
    else:
        if not args.master_buckets:
            print(json.dumps({"ok": False,
                              "error": "fixture mode needs --master-buckets "
                                       "(or --live for the REST path)"}),
                  file=sys.stdout)
            return 1
        try:
            entries = load_entries(args.master_buckets)
        except (OSError, ValueError) as e:
            print(json.dumps({"ok": False, "error": "input failure: %s" % e}),
                  file=sys.stdout)
            return 1

    scope_indexes = None
    if args.scope_indexes:
        scope_indexes = [s.strip() for s in args.scope_indexes.split(",")
                         if s.strip()] or None

    rows, skipped = census_rows(entries, scope_indexes=scope_indexes,
                                include_internal=args.include_internal)
    now = time.time()
    for row in rows:
        print(json.dumps(envelope(row, now, args.snapshot_index)))

    # human summary -> stderr (stdout stays pure NDJSON for any dispatcher)
    ok_true = sum(1 for r in rows if r["ok"] == "true")
    scope = ("allow-list %s" % ",".join(scope_indexes) if scope_indexes
             else ("all indexes incl. internal" if args.include_internal
                   else "non-internal (default: registry NOT CM-readable)"))
    print("br_census: %d row(s); ok(>=2)=%d below=%d; skipped: %s; scope: %s"
          % (len(rows), ok_true, len(rows) - ok_true,
             ", ".join("%s=%d" % kv for kv in sorted(skipped.items())
                       if skipped[kv]) or "none", scope), file=sys.stderr)
    if fetch_note:
        print("br_census: %s" % fetch_note, file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
