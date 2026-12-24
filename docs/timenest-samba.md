# TimeNest: self-hosted Time Machine, and an upstream bug

## What it is

A self-hosted replacement for Apple's discontinued Time Capsule: Samba with the `vfs_fruit`
module (which implements Apple's SMB extensions), Avahi for Bonjour/mDNS advertisement, and a web
admin panel for user and quota management. Three containers, one dedicated ext4 partition.

Macs connect with `smb://SERVER_IP:4445/<username>` and use it as a Time Machine destination.

## The bug: authentication silently broken for every user

**Symptom** — every login failed. `docker logs timenest-samba`:

```
Failed to find a Unix account for primary
User primary in passdb, but getpwnam() fails!
check_sam_security: make_server_info_sam() failed with 'NT_STATUS_NO_SUCH_USER'
```

**Root cause** — Samba needs *both* halves of a user's identity:

1. an entry in its own password database (`passdb` / `smbpasswd`), **and**
2. a Unix account resolvable inside the container via `getpwnam()`

TimeNest's web UI created (1) when you add a user, but did not reliably create (2). The user
therefore existed as far as the admin panel was concerned and did not exist as far as Samba's
authentication path was concerned. Classic half-provisioned state — and a genuine upstream bug,
not a misconfiguration.

**Fix**

```bash
docker exec timenest-samba useradd -M -u 2000 -s /usr/sbin/nologin primary
docker exec timenest-samba chown -R primary:primary /backup/primary
```

## Two things that made this more interesting than a one-line fix

### Pin the UIDs

A bare `useradd` takes the next free UID, which drifted across container recreations
(998 → 1000 → 2000). Every drift orphaned the ownership of the backup directories already on disk,
because the files remember the *number*, not the name. Fixed UIDs (2000/2001/2002) mean a
recreated account always reclaims its own data.

### The fix does not persist

`docker exec useradd` writes to the container's **writable layer**, which is discarded on
recreation — an image update, a `--force-recreate`, a compose change. So the fix silently
un-applied itself at unpredictable times.

Rather than remember to re-run it, I made the system re-apply it: an idempotent script
([`scripts/timenest-fix-accounts.sh`](../scripts/timenest-fix-accounts.sh)) run by a systemd
oneshot unit on every boot. It waits for the container to be genuinely running (polling, with a
timeout — not `sleep 30` and hope), and looks at each account before touching it, so a partial
state is repaired and a failure is reported. A timer repeats it every ten minutes, because the
container can be recreated without a reboot ([reboot-resilience.md](reboot-resilience.md)).

## Operational gotcha: username must match share name

Logging into share `primary` as user `laptop` fails with `NT_STATUS_ACCESS_DENIED`. This accounted
for most of the "it's broken" reports during setup and none of them were actually bugs. Documented
prominently because a confusing-but-correct error costs more time than an obvious one.

## Recovering a missing Samba password

If a user vanishes from `pdbedit -L` (its Unix account still present, its Samba password record
gone):

```bash
docker exec timenest-samba pdbedit -L            # confirm who's missing
docker exec -it timenest-samba smbpasswd -a <username>
```

Use the interactive form so the password is never written into shell history or a script.

## Status

Working and verified through a real reboot. One item remains open: whether macOS'
`tmutil setdestination` will accept a **non-standard SMB port** as a scheduled backup target.
Browsing and connecting manually via Finder (`⌘K`) is confirmed working; unattended scheduling on
port 4445 is untested end to end. It is listed as an open item rather than quietly assumed —
[runbook.md](runbook.md).
