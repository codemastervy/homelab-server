# Architecture

> Addresses below are placeholders. `SERVER_IP` = the server's LAN address.

## Hardware

| | |
|---|---|
| Host | Intel NUC 11 (NUC11PAHi5), Core i5 |
| OS | Ubuntu 24.04.4 LTS |
| Boot disk | 500 GB NVMe SSD — OS, Docker engine, container configs |
| Data disk | 4 TB external SATA SSD — split into backup and media partitions |
| Network | Wi-Fi (`wlo1`) — see the note below, it matters |
| Remote access | Tailscale (WireGuard mesh), no ports forwarded on the router |
| Container runtime | Docker CE, native `.deb` install, systemd-managed |

### The Wi-Fi constraint

The server is on Wi-Fi rather than Ethernet. This is not a detail — it is the reason the
ipvlan approach to the Samba port conflict failed
([port-conflict.md](port-conflict.md)). Wi-Fi adapters and access points generally
reject frames sourced from a MAC address other than the one the card associated with, which is
exactly what ipvlan/macvlan need to do. On Ethernet, ipvlan would be the cleaner fix and is
recorded as a future improvement.

## Container inventory

| Container | Image | Network | Port(s) |
|---|---|---|---|
| `immich_server` | `ghcr.io/immich-app/immich-server:release` | bridge | 2283 |
| `immich_postgres` | `ghcr.io/immich-app/postgres` (pgvecto.rs) | bridge | internal 5432 |
| `immich_redis` | `redis:7.2-alpine` | bridge | internal 6379 |
| `timenest-samba` | `ghcr.io/momenbasel/timenest-samba` | bridge + port map | `1390:139`, `4445:445` |
| `timenest-avahi` | `ghcr.io/momenbasel/timenest-avahi` | **host** | mDNS 5353 |
| `timenest-web` | `ghcr.io/momenbasel/timenest-web` | bridge | 8090 → 8080 |
| `adguardhome` | `adguard/adguardhome` | bridge | 53 (DNS), 80, 3000 |
| `homeassistant` | `homeassistant/home-assistant` | **host** | 8123 |
| `papra` | `ghcr.io/papra-hq/papra` | bridge | 1221 |
| `homer` | `b4bz/homer` | bridge | 8080 |
| `bambustudio` | `lscr.io/linuxserver/bambustudio` | bridge | 3010–3012 |

**CasaOS is not a container.** It runs as native systemd services on the host — which is why it
never appears in `docker ps`, and why its Samba daemon collides with TimeNest's
([port-conflict.md](port-conflict.md)).

## Port allocation

Port assignment on a single host is a real design constraint once you pass about six services.
The two decisions worth noting:

| Port | Owner | Why |
|---|---|---|
| 53 | AdGuard Home | Must be 53 — it is the LAN's DNS server |
| 80 | AdGuard Home | Taken first; forced everything else to move |
| 81 | CasaOS dashboard | Moved off its default 80, which AdGuard already held |
| 139 / 445 | CasaOS native Samba | Standard SMB ports, kept by the incumbent |
| 1390 / 4445 | TimeNest Samba | Non-standard, to end the conflict |

## Data flow

```
                    ┌─────────────────────────────┐
  Phones ──────────►│ Immich (2283)               │──► /mnt/files  (3.1 TB, exFAT)
                    ├─────────────────────────────┤
  Macs   ──SMB─────►│ TimeNest Samba (4445)       │──► /mnt/timenest (293 GB, ext4)
                    ├─────────────────────────────┤
  All devices ─DNS─►│ AdGuard Home (53) ──DoH────►│──► Cloudflare
                    ├─────────────────────────────┤
  Browsers ────────►│ Homer (8080) → links to all │
                    └─────────────────────────────┘
  Remote ──Tailscale─► the whole thing, no port forwarding
```
