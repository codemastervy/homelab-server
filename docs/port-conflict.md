# Two Samba daemons, one pair of ports

The most instructive problem in this build, because the *correct* fix was the one that didn't
work.

## Symptom

CasaOS shares and TimeNest shares kept breaking each other — intermittently, non-reproducibly, and
never both at once. A Mac could mount one, then the other, then neither, with no configuration
change in between.

## Root cause

Two independent Samba servers were running on one host:

- **CasaOS' native `smbd`/`nmbd`**, systemd services on the host, bound to `0.0.0.0:139` and
  `0.0.0.0:445` — the standard SMB ports.
- **`timenest-samba`**, configured with `network_mode: host` in the project's compose file, also
  binding 139/445.

`network_mode: host` was a deliberate upstream choice: Avahi's mDNS broadcast and Time Machine's
disk discovery both want real LAN-level access rather than a NAT'd bridge.

Two processes cannot reliably share a listening socket on the same address and port. Whichever one
bound first won, the other's failure was not loud, and incoming connections landed on whichever
daemon happened to be holding the socket. Hence the intermittency.

Confirming it takes one command:

```bash
sudo ss -tulpn | grep -E ':139|:445'
# Broken: two different smbd PIDs both on 0.0.0.0:139/445
```

## Attempt 1 — ipvlan (correct, and it failed)

The textbook fix: give each Samba stack its own IP on the LAN so both can own port 445 on
different addresses.

```yaml
networks:
  lan:
    driver: ipvlan
    driver_opts:
      parent: wlo1
    ipam:
      config:
        - subnet: 192.168.x.0/24
          gateway: 192.168.x.1
```

Containers were assigned dedicated LAN IPs and became **unreachable — including from the host
itself** (`No route to host`), and from every other device on the network.

**Why:** the server is on **Wi-Fi**. ipvlan and macvlan work by emitting frames with an address
other than the interface's own, and most Wi-Fi adapters and access points drop exactly those
frames — the client is associated with one MAC and the AP will not bridge others. This is a known
limitation of macvlan/ipvlan over 802.11, not a misconfiguration. Rolled back.

Keeping this in the write-up on purpose: it was the right architecture, defeated by a physical-layer
constraint. Recognising that distinction is the actual skill.

## Attempt 2 — bridge networking with explicit port mapping (working)

Stop competing for the ports at all. Move TimeNest's Samba to standard bridge networking on
non-standard host ports:

```yaml
  samba:
    # network_mode: host          <- removed
    # cap_add: [SYS_ADMIN, NET_ADMIN]  <- removed with it
    ports:
      - "4445:445"
      - "1390:139"
```

`timenest-avahi` was **left** on `network_mode: host` — it only binds mDNS on 5353, so it was never
part of the conflict, and mDNS genuinely needs host networking to broadcast.

Verified:

```bash
sudo ss -tulpn | grep -E ':139|:445|:1390|:4445'
# Healthy: CasaOS smbd on 0.0.0.0:139 and :445
#          docker-proxy on 0.0.0.0:1390 and :4445
```

## The trade-off, stated explicitly

Time Machine's automatic disk picker in macOS System Settings may no longer discover TimeNest,
because it is no longer on the standard SMB port. Manual connection via Finder
(`⌘K` → `smb://SERVER_IP:4445/<user>`) is confirmed working.

That is a real cost, accepted knowingly in exchange for both Samba stacks working deterministically
instead of one of them working at random. If the server is ever moved to Ethernet, ipvlan becomes
viable again and is the better long-term answer — both stacks on standard ports, separate IPs, no
trade-off.
