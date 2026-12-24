# Runbook

Copy-paste diagnostics, ordered by how often they're needed.

## Overall health

```bash
sudo ./scripts/health-check.sh           # full report, ending with a list of problems
sudo ./scripts/health-check.sh --quiet   # only the problems; exit code 1 if there are any
```

It looks for stopped, crash-looping and unhealthy containers, drives that are not really mounted,
disks over 90% full, old Time Machine backups, missing Samba ports and accounts, DNS, and units
that won't survive a reboot. `sudo` lets it see into the backup folders.

### Every morning, by itself

```bash
sudo install -m 755 scripts/health-check.sh /usr/local/bin/
sudo cp systemd/health-check.* /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now health-check.timer
```

To get a message when something is wrong, put an address that accepts a plain text POST (an
[ntfy](https://ntfy.sh) topic, for example) in a root-only file. Anyone with the address can read
or send, so keep it out of this repo:

```bash
sudo install -m 600 /dev/null /etc/health-check.env
sudo nano /etc/health-check.env          # NOTIFY_URL=https://...
```

Or by hand:

```bash
docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}\t{{.Ports}}'
docker stats --no-stream
df -h / /mnt/timenest /mnt/files
sudo ss -tulpn | grep LISTEN
docker system df -v
```

## Samba login broken / "Unix account" errors

```bash
docker logs --tail 50 timenest-samba
docker exec timenest-samba pdbedit -L          # who does Samba think exists?
sudo /usr/local/bin/timenest-fix-accounts.sh   # re-apply the account fix
```

Missing Samba password for a user:

```bash
docker exec -it timenest-samba smbpasswd -a <username>
```

Reminder: the **username must match the share name** or you get
`NT_STATUS_ACCESS_DENIED` with nothing actually wrong.

## Port conflict between the two Samba stacks

```bash
sudo ss -tulpn | grep -E ':139|:445|:1390|:4445'
```

- **Healthy** — CasaOS `smbd` on `0.0.0.0:139` / `:445`; `docker-proxy` on `:1390` / `:4445`.
- **Broken** — two different `smbd` PIDs on 139/445, meaning the Samba container is back on
  `network_mode: host`. See [port-conflict.md](port-conflict.md).

## Is the backup drive actually mounted?

```bash
findmnt /mnt/timenest
ls -la /mnt/timenest
```

If `findmnt` returns nothing but the directory exists and is empty, you are in the failure mode
described in [storage.md](storage.md) — stop Docker before writing anything else.

## DNS resolution failures

AdGuard Home logged repeated upstream failures against a DoH provider:

```
dnsproxy: exchange failed upstream=https://<provider>/dns-query ... unexpected EOF
```

Resolved by switching the upstream resolver (dashboard → *Settings → DNS settings*). Worth
knowing that a DoH upstream can fail while plain connectivity is fine, so "the internet works"
does not rule out a DNS problem.

```bash
docker logs --tail 100 adguardhome | grep -i "exchange failed"
dig @SERVER_IP example.com +short
```

## Reclaim disk space (safe)

```bash
docker image prune -af      # freed ~9.5 GB of orphaned images here
docker system df -v         # see what's actually using space first
```

Safe against running containers; it only removes images nothing references.

## Watch logs while reproducing a fault

```bash
docker logs -f timenest-samba
journalctl -u docker -f
journalctl -u timenest-fix.service -n 50
```

## Restore a broken compose file

```bash
cd ~/timenest/source
cp docker-compose.yml.bak docker-compose.yml
docker compose up -d --force-recreate samba avahi
sudo /usr/local/bin/timenest-fix-accounts.sh   # recreation wipes the account fix
```

## Open items

1. **`tmutil setdestination` on a non-standard SMB port (4445)** — manual Finder connection is
   confirmed; unattended scheduled backups on a non-standard port are untested end to end.
2. **Report the provisioning bug upstream** to the TimeNest project
   ([timenest-samba.md](timenest-samba.md)) — reproduced and root-caused, not yet filed.
3. **Revisit ipvlan if the server moves to Ethernet** — the cleaner fix for the Samba split, only
   blocked by Wi-Fi ([port-conflict.md](port-conflict.md)).
4. **Off-site backup.** Everything here is redundancy against device loss, not against loss of the
   server itself. Currently the largest gap.
