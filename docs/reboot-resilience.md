# Reboot resilience

Three changes so that nothing here depends on a human remembering something after a power cut.
All three were verified with an **actual reboot**, not just `systemctl status`.

## 1. Docker starts at boot

```bash
sudo systemctl enable docker
```

Obvious, easy to assume, worth checking. `systemctl is-enabled docker` is one second of work.

## 2. Docker waits for the backup drive to mount

The problem this prevents is described in [storage.md](storage.md): if Docker
starts before `/mnt/timenest` is mounted, a bind mount creates an empty directory on the **root**
filesystem and the container comes up looking perfectly healthy while writing backups to the wrong
disk. Silent, and worse than a crash.

`/etc/systemd/system/docker.service.d/wait-for-timenest-drive.conf`:

```ini
[Unit]
After=mnt-timenest.mount
Requires=mnt-timenest.mount
```

- `After=` orders Docker behind the mount.
- `Requires=` makes it a hard dependency — if the mount fails, Docker does not start, and the
  failure is loud instead of silent.
- The unit name `mnt-timenest.mount` is systemd's escaped form of the mount path, generated
  automatically from `/etc/fstab`.

Apply and confirm it actually merged:

```bash
sudo systemctl daemon-reload
systemctl cat docker.service     # the drop-in should appear at the bottom
```

## 3. The account fix re-applies itself on every boot

The Samba Unix-account fix ([timenest-samba.md](timenest-samba.md)) lives in the
container's non-persistent writable layer, so container recreation silently undoes it. A oneshot
systemd unit re-applies it at every boot.

[`scripts/timenest-fix-accounts.sh`](../scripts/timenest-fix-accounts.sh) —
[`systemd/timenest-fix.service`](../systemd/timenest-fix.service)

Design notes:

- **Polls for readiness** (up to ~2 minutes) instead of `sleep 30` and hoping. `docker.service`
  being up does not mean a container inside it is accepting `exec`.
- **Idempotent.** It looks before it acts, so an already-correct system is a no-op and a
  half-broken one gets repaired. An account that drifted to another UID is moved back to the
  pinned one before any ownership is changed.
- **Fails loudly.** An account it could not repair gives exit code 1, so the unit shows as failed.
  The first version ended every command in `|| true` and logged "applied" either way.
- **Type=oneshot with RemainAfterExit=yes**, so systemd records it as completed rather than failed.
- **Logs to the journal** via `logger`, so `journalctl` shows whether it ran.

```bash
sudo systemctl daemon-reload
sudo systemctl enable timenest-fix.service
```

### Between boots

An image update or a `--force-recreate` loses the accounts without a reboot. A timer runs the same
repair every ten minutes; when nothing is wrong it only reads.

```bash
sudo cp systemd/timenest-recheck.* /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now timenest-recheck.timer
```

## Two consequences to know about

- **No backup drive means no DNS.** With `Requires=`, a dead backup drive also stops AdGuard, and
  with it name resolution for the whole house. That is the price of the loud failure. A second DNS
  server in the router's DHCP settings keeps the house online.
- **Immich has the same trap.** Only `/mnt/timenest` is covered here. If `/mnt/files` is missing,
  Immich writes to the boot disk in the same silent way. `scripts/health-check.sh` reports it. To
  make Docker wait for it too, add `mnt-files.mount` to both lines of the drop-in.

## Verification

```bash
systemctl is-enabled docker timenest-fix.service
systemctl status timenest-fix.service --no-pager
systemctl cat docker.service | head -40
findmnt /mnt/timenest        # is it the real drive, or an empty root-fs directory?
```

Post-reboot test result: drive mounted correctly, `timenest-fix.service` exited
`status=0/SUCCESS`, all three Unix accounts present, no port conflict, every container back up
unattended.

**The point of all of this:** a home server that needs an SSH session after every power cut isn't
a service, it's a hobby. Anything that has to be done by hand after a reboot is a bug.
