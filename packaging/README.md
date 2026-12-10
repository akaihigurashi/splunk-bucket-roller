# Packaging

Optional deployment artifacts for the bucket-roller job queue.

## Privilege model (read this first)

Standard deployment: **everything runs as the `splunk` user, no sudo.**
Splunk owns its instance, can stop/start it, and bucket renames preserve splunk
ownership — so the app, `bin/bucket-roller-enqueue`, and
`bin/bucket-roller-worker` are all unprivileged. Root/sudo is only ever used
via the CLI's optional `--as-root` edge-case path (Splunk managed by a root
systemd unit, aggressive `Restart=always`, or stray root-owned bucket files).
See the repository README ("Privileges") for the exact check commands.

## What goes where

| Artifact | Purpose |
|---|---|
| `bucket-roller-worker.service` | systemd unit; `User=splunk`, `--daemon` loop, `Restart=on-failure` |
| `bucket-roller-worker.cron` | cron fallback; runs the worker `--once` as the splunk user (splunk crontab, or a system line via `su`) |

The worker is a **separate process from splunkd**: it survives the `splunk stop`
phase of a migration and keeps draining the queue.

## Tool directory (single self-contained folder)

Since v2.4.0 the tool is ONE folder — `/opt/splunk-bucket-roller` by default
(override with `BUCKET_ROLLER_HOME`; all three scripts derive it from their own
location):

```
/opt/splunk-bucket-roller/
├── bin/     bucket-roller, bucket-roller-enqueue, bucket-roller-worker
├── conf/    bucket-roller.conf (config default read path)
├── log/     bucket_roller.log, worker.log, bucket_roller.hec-spool/
└── state/   queue/, inprogress/, done/, failed/, bucket-roller.lock,
             <job_id>.state.json
```

The state dir can be overridden with `--state-dir` / `BUCKET_ROLLER_STATE_DIR`.
The splunk user must be able to write `state/` and `log/` (the app's
`bucket_roller_queue` search command and `bin/bucket-roller-enqueue` run as
splunk) — the install below creates the folder splunk-owned, so the standard
run needs zero sudo.

**Token hygiene:** job files may carry `options.hec_token` until the worker
processes them (files are written 0600; the worker blanks the token before
filing into `done/`+`failed/`). The search command deliberately has no
`-hec_token` option (search history would capture it) — tokens reach the
worker via env / config file only.

## Install the CLI + worker on the instance

```bash
# ONE self-contained tool folder, splunk-owned (zero sudo for the standard run):
sudo install -d -o splunk -g splunk /opt/splunk-bucket-roller \
    /opt/splunk-bucket-roller/bin /opt/splunk-bucket-roller/conf \
    /opt/splunk-bucket-roller/log /opt/splunk-bucket-roller/state
sudo install -m 0755 bin/bucket-roller bin/bucket-roller-enqueue bin/bucket-roller-worker \
    /opt/splunk-bucket-roller/bin/
sudo install -m 0644 conf/bucket-roller.conf.example /opt/splunk-bucket-roller/conf/bucket-roller.conf
sudo chown -R splunk:splunk /opt/splunk-bucket-roller
sudo systemctl daemon-reload
sudo systemctl enable --now bucket-roller-worker.service
```

(Or use the cron fallback — see `bucket-roller-worker.cron`.)

## Security posture

- File-based only: job JSON files on localhost. **No network listener, no HTTP
  service, no tunnel/port-forward** anywhere in app → queue → worker.
- The worker **re-validates every job file** (index allowlist: no `_`-prefixed
  names, no system indexes, charset check) before running anything — the queue
  is never trusted blindly.
- Nothing is `eval`'d; all values are JSON-escaped / passed as argv arrays.
