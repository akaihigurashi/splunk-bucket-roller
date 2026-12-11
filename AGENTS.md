# Project rules — splunk-bucket-roller

## Push policy (user grant, 2026-12-10)
- The USER pushes this repo via /push-all (git push from this box is blocked
  by the harness shell permission rule and stays that way). The assistant
  does NOT push.
- Assistant duty per commit: functional live verification on akasplunk
  (see below) BEFORE telling the user it is ready to push; verify remote ==
  local after their push-all; then manual /dl stage + announce
  (hash + what-changed + mirror status).
- Never amend or rebase published history; fix-forward with new commits.
- Gates per commit: `bash tests/run-tests.sh`, shellcheck on all bin scripts +
  tests, `bash -n`, XML well-formedness over `bucket_roller/**/*.xml`,
  `node --check` on appserver JS (node at
  /home/code/.local/share/node-v22/bin/node).
- STATIC GATES ARE NOT ENOUGH TO SHIP (user rule, 2026-12-10): before pushing
  any commit that touches behavior, run the FUNCTIONAL verification live on
  akasplunk with that exact code deployed: test-mode cycle (buckets appear,
  count > 0), real migration run (renames carry GUID, Splunk back up), CSC →
  enqueue → worker drain path, dashboards populate, view renders/works in the
  browser. Only then: tell the user it is push-ready; after their push-all:
  manual /dl stage. Evidence (log excerpts, screenshots) recorded in the
  round report.

## Version policy (user rule, 2026-12-10 — ALWAYS BUMP)
- EVERY pushable commit ships with a version bump — no exceptions: patch for
  fixes, minor for features (2.6.1, 2.6.2, …; feature phases may take minor).
- Bump together in the same commit: `bucket_roller/default/app.conf`
  `version =`, the `br-nav-version` pill in ALL view XMLs (grep
  `2\.6\.` to catch every one), and a CHANGELOG section. Historical
  CHANGELOG lines stay untouched.
- Harness contract test asserts app.conf == nav pills == CHANGELOG top
  version so they can never drift. The /dl mirror badge parses app.conf,
  so an unbumped release shows a stale version to customers.

## Deployment facts
- Self-contained app: deploy = `cp -r bucket_roller $SPLUNK_HOME/etc/apps/` +
  restart. No /opt tool dir, no packaging, no systemd/cron.
- USER NOTIFICATION (user rule, 2026-12-10): every time a commit is pushed in
  this repo, the assistant MUST tell the user in its next reply — commit hash,
  one-line what-changed, and mirror (/dl) stage status. Never let a push go
  unannounced.

- Public mirror: https://shouldipanic.ch/dl/ (akaDMZ, /srv/dl). The container
  restages from GitHub main every ~900 s, BUT the user requires a MANUAL
  stage right after every push: run `python3 dl/sync.py --once --staged <dir>`
  from shouldipanic-git/shouldipanic on ocplay (reliable GitHub egress),
  verify sha256 vs a fresh codeload of main, scp the three artifacts
  (zip, index.html, .dl-meta.json) to akadmz, atomic-swap into /srv/dl
  (chown root:root), probe before/after (landing 200, zip 200 + size/sha,
  .dl-meta.json still 404), move any stale backup out of the web root.
- Lab instance for live validation: akasplunk (172.20.20.90 via mgmt.akai
  jump, ssh user akai; Splunk 9.2.1 at /opt/splunk; web login akai, password
  in the session notes / lab runbook).

## Standing rule: ALWAYS BUMP VERSION (user, 2026-12-10)
Every commit ships a version bump IN THE SAME commit (patch for fixes,
minor for features): app.conf `version` + ALL `br-nav-version` pills in the
six view XMLs + a CHANGELOG section. Harness test 47 enforces the
cross-file contract (app.conf == SCRIPT_VERSION == pills == CHANGELOG top).
