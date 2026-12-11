# Host timers for backup and monitoring (OPS-05, draft)

systemd units that run the OPS-05 host scripts on the registry host (plan
`docs/research/2026-12-11-ops-05-backup-monitoring-plan.md`, decision Q3).
Run every step as root. `script/ops/systemd_test.sh` follows these steps with
user units under a temporary root and checks that each timer's run reaches a
fake webhook receiver.

| Unit | Runs | Schedule (host local time) |
|---|---|---|
| `lite-docker-registry-backup` | `backup.sh` | daily 02:00 |
| `lite-docker-registry-disk-monitor` | `disk_monitor.sh` | every 30 minutes (:00, :30) |
| `lite-docker-registry-error-watch` | `error_watch.sh` | every 30 minutes (:00, :30) |

## Schedule notes

- Backup at 02:00 (plan 4.4) stays clear of the retention job (03:00) and the
  event pruning (04:00) in `config/recurring.yml`. Those two run in the app
  container's time zone (UTC unless `TZ` is set), while `OnCalendar=` uses the
  host's: on a KST host 02:00 is 17:00 UTC, so check both zones before changing
  either time.
- A missed backup is not caught up at boot (no `Persistent=`); the
  backup-age check alerts once the last success is older than 26 hours.
- The monitors run every 30 minutes because the plan sets no interval: GC runs
  every 30 minutes and `gc-age` alerts past 1 hour, and plan 5.1 takes 30
  minutes as the rate at which a repeated alert becomes noise (notify.sh
  re-sends the same state at most once a day).

## Failure visibility

`backup.sh` alerts on every failure itself. `disk_monitor.sh` and
`error_watch.sh` send nothing when they exit non-zero (configuration error,
failed measurement or read, missing container), so their units report each
run's result through `notify.sh` as checks `disk-monitor-run` and
`error-watch-run`: critical on a non-zero exit, ok again after a clean run.
When the webhook itself cannot be reached nothing arrives; `systemctl --failed`
and `journalctl -u <unit>` still show the failure.

## Install

1. Scripts (`backup.sh` calls `notify.sh` from its own folder):

   ```sh
   install -d -m 0755 -o root -g root /usr/local/lib/lite-docker-registry
   install -m 0755 -o root -g root script/ops/notify.sh script/ops/backup.sh \
     script/ops/disk_monitor.sh script/ops/error_watch.sh /usr/local/lib/lite-docker-registry/
   ```

2. Root-only folders for secrets and state (also fixes the mode of existing
   ones). The state folder holds notify.sh's last-sent states, the backup lock
   (`backup.lock`, set by the backup unit instead of the world-writable
   `/run/lock`), the backup success time, the DB size log and error_watch.sh's
   log window:

   ```sh
   install -d -m 0700 -o root -g root /etc/lite-docker-registry /var/lib/lite-docker-registry
   ```

3. Webhook URL file and settings file, root-only. Each is created empty only
   when it does not exist yet, so a reinstall keeps the values already there;
   owner and mode are then set on both either way, without touching the content:

   ```sh
   for f in /etc/lite-docker-registry/webhook-url /etc/lite-docker-registry/ops.env; do
     [ -e "$f" ] || install -m 0600 -o root -g root /dev/null "$f"
     chown root:root "$f"
     chmod 0600 "$f"
   done
   ```

4. Set the values, only on a first install or to change them on purpose (this
   replaces what the file held):

   - `webhook-url`: one line with the URL. Until the S6 approval it holds the
     fake receiver's address only, never a real messenger webhook:

     ```sh
     printf '%s\n' 'http://127.0.0.1:<port>/hook' >/etc/lite-docker-registry/webhook-url
     ```

   - `ops.env`, read by all three units: one `NAME=value` per line (edit it
     with an editor, keeping mode 0600 root):

     - `APP_CONTAINER_FILTER` — a `docker ps --filter` expression; each run uses
       the newest running container it matches. Compose:
       `name=^lite-docker-registry-app-1$`. Kamal: `label=service=lite_docker_registry`
       (Kamal names the container `<service>-<role>-<version>`, new on every
       deploy, and labels it `service=<service>`; kamal 2.10.1
       `lib/kamal/configuration/role.rb:120`, `:209`). The Kamal filter is not
       measured yet; it is checked on the host after S1 confirms the deploy path.
     - `RESTIC_REPOSITORY`, `RESTIC_PASSWORD_FILE` (for example
       `/etc/lite-docker-registry/restic-password`, mode 0600 root) — see the
       header of `backup.sh`.
     - `DISK_TRANSIENT_GIB`, and `DOCKER_ROOT_TRANSIENT_GIB` or `STORAGE_DIR` when
       needed — see the header of `disk_monitor.sh`.

5. Units:

   ```sh
   install -m 0644 -o root -g root script/ops/systemd/lite-docker-registry-*.service \
     script/ops/systemd/lite-docker-registry-*.timer /etc/systemd/system/
   systemctl daemon-reload
   systemctl enable --now lite-docker-registry-backup.timer \
     lite-docker-registry-disk-monitor.timer lite-docker-registry-error-watch.timer
   systemctl list-timers 'lite-docker-registry-*'
   ```

Run a unit by hand with `systemctl start <unit>.service`, never by calling
`backup.sh` directly: only the unit sets the backup lock path, so a direct run
would not exclude a timer run.

## Remove

```sh
systemctl disable --now lite-docker-registry-backup.timer \
  lite-docker-registry-disk-monitor.timer lite-docker-registry-error-watch.timer
systemctl stop lite-docker-registry-backup.service \
  lite-docker-registry-disk-monitor.service lite-docker-registry-error-watch.service
rm /etc/systemd/system/lite-docker-registry-{backup,disk-monitor,error-watch}.{service,timer}
systemctl daemon-reload
systemctl reset-failed 'lite-docker-registry-*'
rm -r /usr/local/lib/lite-docker-registry
systemctl list-timers --all 'lite-docker-registry-*'      # expect 0 timers
systemctl list-unit-files 'lite-docker-registry-*'        # expect 0 unit files
```

`/etc/lite-docker-registry` (webhook URL, restic password, settings) and
`/var/lib/lite-docker-registry` (backup success time, alert states) stay; remove
them only when the host stops running the registry for good.
