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

## Queue directory

Default state dir: `/var/lib/bucket-roller` (override with `--state-dir` or
`BUCKET_ROLLER_STATE_DIR`). Subdirs: `queue/ inprogress/ done/ failed/`.

The splunk user must be able to write `queue/` (the app's `bucket_roller_queue`
search command and `bin/bucket-roller-enqueue` run as splunk):

```bash
sudo install -d -o splunk -g splunk -m 0750 /var/lib/bucket-roller
# alternative (shared group): sudo install -d -m 2770 -g splunk /var/lib/bucket-roller
```

**Token hygiene:** job files may carry `options.hec_token` until the worker
processes them (files are written 0600; the worker blanks the token before
filing into `done/`+`failed/`). Prefer 0700 over 0750 for the state dir if
other local users exist. The search command deliberately has no `-hec_token`
option (search history would capture it) — tokens reach the worker via env /
config file only.

## Install the CLI + worker on the instance

```bash
sudo install -d -o root -g root -m 0755 /opt/splunk-bucket-roller/bin
sudo install -m 0755 bin/bucket-roller bin/bucket-roller-enqueue bin/bucket-roller-worker \
    /opt/splunk-bucket-roller/bin/
sudo install -d -o splunk -g splunk -m 0750 /var/lib/bucket-roller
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
