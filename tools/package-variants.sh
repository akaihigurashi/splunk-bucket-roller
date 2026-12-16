#!/usr/bin/env bash
# package-variants.sh (v3.0.0): ONE source tree -> TWO install trees that both
# occupy the app slot bucket_roller/ (a customer installs exactly one):
#
#   dist/bucket_roller-classic/bucket_roller/   CLI + the six Simple-XML
#       dashboards; NO webapp statics, NO webapp nav anchors in the views.
#       Served as splunk-bucket-roller.zip. Top level: bucket_roller/.
#   dist/bucket_roller-webapp/bucket_roller/    the same backend (bin/, conf,
#       restmap/web.conf, commands/savedsearches/searchbnf) + the webapp
#       statics + ONE minimal launcher view (wordmark + a single out-link to
#       the SPA; no fieldset/input/nav tags). Served as
#       splunk-bucket-roller-webapp.zip. Top level: bucket_roller/.
#
# The app metadata ([launcher] description) distinguishes the editions; the
# version stays in lockstep with the source tree (harness test 54 enforces
# both trees + the xml + the no-webapp-refs guard on classic).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$REPO_ROOT/bucket_roller"
WEBAPP_SRC="$REPO_ROOT/webapp"
DIST="${1:-$REPO_ROOT/dist}"
[[ -d "$SRC" ]] || { echo "ERROR: $SRC missing" >&2; exit 1; }
[[ -d "$WEBAPP_SRC" ]] || { echo "ERROR: $WEBAPP_SRC missing" >&2; exit 1; }

# v3.0.1: when building to the DEFAULT dist, ALSO publish the tracked release
# trees (releases/classic + releases/webapp) that shouldipanic's sync.py zips
# from main for /dl. A custom DIST (e.g. the harness's temp dir) must NOT touch
# tracked files, so the releases copy only happens for the default path.
RELEASES_OUT=0
[[ "$DIST" == "$REPO_ROOT/dist" ]] && RELEASES_OUT=1

# built trees never carry python byte-code (untracked junk; keeps codeload zips clean)
strip_pycache() { find "$@" -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true; }

VERSION="$(awk -F' = ' '/^version = /{print $2; exit}' "$SRC/default/app.conf")"
[[ -n "$VERSION" ]] || { echo "ERROR: no version in app.conf" >&2; exit 1; }

rm -rf "$DIST/bucket_roller-classic" "$DIST/bucket_roller-webapp"
mkdir -p "$DIST/bucket_roller-classic" "$DIST/bucket_roller-webapp"

# ---------------------------------------------------------------- classic --
C="$DIST/bucket_roller-classic/bucket_roller"
mkdir -p "$C"
cp -a "$SRC/." "$C/"
# v3.0.5 hygiene: NEVER ship runtime state or logs - the v3.0.4 leak shipped
# lab-run artifacts (state/runs/*.pre|.post|.eventcount|.fields,
# state/spool/*.ndjson) to customers in BOTH release zips. A fresh install
# recreates everything at runtime (ensure_tool_layout makes the log/lock dirs;
# worker/enqueue mkdir -p queue/inprogress/done/failed).
rm -rf "$C/state" "$C/log"
rm -rf "$C/appserver/static/webapp"
rmdir "$C/appserver/static" "$C/appserver" 2>/dev/null || true
strip_pycache "$C"
# strip the open-webapp nav anchors from the six views (classic has no SPA)
sed -i '/br-nav-home.*webapp\/index\.html/d' "$C"/default/data/ui/views/*.xml
# edition metadata (description line only; version untouched)
sed -i "s|^description = .*|description = Migrate standalone Splunk index buckets to indexer-cluster-compatible GUID-suffixed naming. CLI + Simple-XML dashboards edition.|" \
    "$C/default/app.conf"
# guard: the classic tree must not mention the webapp anywhere
if grep -rni webapp "$C" >/dev/null 2>&1; then
    echo "ERROR: classic variant contains webapp references:" >&2
    grep -rni webapp "$C" >&2 || true
    exit 1
fi

# ---------------------------------------------------------------- webapp --
W="$DIST/bucket_roller-webapp/bucket_roller"
mkdir -p "$W"
cp -a "$SRC/." "$W/"
# v3.0.5 hygiene: same runtime-strip as classic (see above) - releases must
# never carry state/runs|spool|... or log/ artifacts.
rm -rf "$W/state" "$W/log"
# fresh statics from the repo source (the mirror in SRC is synced by
# tools/sync-webapp.sh; copying the source keeps this script authoritative)
rm -rf "$W/appserver/static/webapp"
mkdir -p "$W/appserver/static"
cp -a "$WEBAPP_SRC/." "$W/appserver/static/webapp/"
strip_pycache "$W"
# ONE minimal launcher view replaces the six dashboards: wordmark + a single
# out-link to the SPA. Simple-XML-safe: no fieldset, no input, no nav tags.
rm -f "$W"/default/data/ui/views/*.xml
mkdir -p "$W/default/data/ui/views" "$W/default/data/ui/nav"
# nav default: WITHOUT this the app root falls back to the first alphabetical
# view (or "overview") -> 404, since the six dashboards are not shipped here.
cat > "$W/default/data/ui/nav/default.xml" <<EOF
<nav>
  <view name="launcher" default="true" />
</nav>
EOF
cat > "$W/default/data/ui/views/launcher.xml" <<EOF
<form version="1.1" label="Bucket Roller — webapp UI">
  <row>
    <panel>
      <html>
        <!-- v3.0.2: root is <form version="1.1"> - Splunk >=9.0 (jQuery 3.5
             enforcement) renders "This dashboard version is missing" over ANY
             version-less dashboard root (the old <dashboard> tag). Same
             attribute as the six classic views.
             v3.0.2: dark-brand cover - the outer div is position:fixed over
             the WHOLE viewport (aubergine -> near-black, brand tokens), so no
             white Splunk page chrome shows around the card. View-XML-safe:
             only div/p/a/img survive Simple-XML sanitising - no fieldset,
             input, nav, script or meta tags. Palette matches the SPA
             (app.css brand base; CTA = .btn.ember gradient). -->
        <div style="position:fixed;top:0;left:0;right:0;bottom:0;z-index:1;background:linear-gradient(180deg,#3a1030 0%,#140812 60%,#0d060c 100%);display:flex;align-items:center;justify-content:center;padding:24px;box-sizing:border-box;font-family:'Archivo','Helvetica Neue',Arial,sans-serif">
          <div style="background:linear-gradient(180deg,rgba(58,16,48,.78),rgba(20,8,18,.84));border:1px solid rgba(194,179,191,.2);border-radius:16px;padding:28px 32px;max-width:760px;width:100%;box-sizing:border-box">
            <img src="/static/app/bucket_roller/webapp/logos/calaguard-logo-horizontal-on-dark.svg?v=$VERSION" alt="calaguard" style="height:40px;display:block;margin-bottom:18px" />
            <p style="font-size:16px;line-height:26px;color:#c2b3bf;margin:0 0 18px">
              This edition ships the Bucket Roller webapp: six screens over one
              same-origin REST endpoint. Open it from here — the Simple-XML
              dashboards are not part of this variant.
            </p>
            <a href="/static/app/bucket_roller/webapp/index.html?v=$VERSION"
               style="display:inline-block;font-size:15px;font-weight:600;color:#fff;text-decoration:none;
                      background:linear-gradient(180deg,#e0602f,#c9202a);border-radius:12px;padding:12px 22px">
              open the webapp →
            </a>
          </div>
        </div>
      </html>
    </panel>
  </row>
</form>
EOF
sed -i "s|^description = .*|description = Migrate standalone Splunk index buckets to indexer-cluster-compatible GUID-suffixed naming. Webapp UI edition: six screens over the app REST endpoint.|" \
    "$W/default/app.conf"

strip_pycache "$DIST/bucket_roller-classic" "$DIST/bucket_roller-webapp"

# ------------------------------------------------- tracked releases (v3.0.1) --
if [[ "$RELEASES_OUT" == "1" ]]; then
    REL="$REPO_ROOT/releases"
    rm -rf "$REL/classic" "$REL/webapp"
    mkdir -p "$REL/classic" "$REL/webapp"
    cp -a "$DIST/bucket_roller-classic/bucket_roller" "$REL/classic/"
    cp -a "$DIST/bucket_roller-webapp/bucket_roller" "$REL/webapp/"
fi

echo "packaged v$VERSION -> $DIST/bucket_roller-classic/bucket_roller + $DIST/bucket_roller-webapp/bucket_roller"
if [[ "$RELEASES_OUT" == "1" ]]; then
    echo "published v$VERSION -> releases/classic/bucket_roller + releases/webapp/bucket_roller (tracked; /dl source)"
fi
exit 0