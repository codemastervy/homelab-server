# Storage layout

## Partitions

| Device | Label | Size | Filesystem | Mount | Used by |
|---|---|---|---|---|---|
| `nvme0n1p1` | EFI | 1 GB | vfat | `/boot/efi` | boot |
| `nvme0n1p2` | root | 465 GB | ext4 | `/` | OS, Docker engine, container configs |
| `sda2` | Backup1 | 293 GB | **ext4** | `/mnt/timenest` | TimeNest / Time Machine |
| `sda3` | Backup2 | 293 GB | exFAT | (auto) | spare, unused |
| `sda4` | Files | 3.1 TB | **exFAT** | `/mnt/files` | Immich photo library |

## Filesystem choices

**Time Machine target → ext4.** Time Machine over Samba with `vfs_fruit` depends on POSIX
ownership and permissions, and on extended attributes for its metadata. exFAT has no concept of
either, so per-user ownership of backup directories is impossible on it. ext4 was not optional
here.

**Media library → exFAT.** Retained so the 3.1 TB partition remains readable if the disk is
plugged directly into a Mac. The trade-off is accepted knowingly: no ownership, no permissions,
no journal. It is acceptable for a library that is written by exactly one service and backed by
the original devices anyway; it would not be acceptable for the backup target.

## `/etc/fstab`

```fstab
UUID=<files-uuid>     /mnt/files     exfat  defaults,nofail  0  2
UUID=<timenest-uuid>  /mnt/timenest  ext4   defaults,nofail  0  2
```

Two things matter here:

**`UUID=` not `/dev/sdX`.** Device names are assigned in probe order and will change. A UUID
won't.

**`nofail`.** Without it, a not-yet-ready external disk at boot drops the machine into an
emergency shell — a headless server that requires a keyboard to boot is a broken server.

## The bind-mount trap

`nofail` solves boot hangs but creates a subtler problem: the system will happily boot *without*
the drive. If Docker then starts a container with `-v /mnt/timenest:/backup`, Docker creates
`/mnt/timenest` as an empty directory **on the root filesystem** and mounts that.

The result is a service that looks completely healthy while writing backups to the boot disk. No
error, no alert — just backups that aren't where you think they are, and a root filesystem
quietly filling up.

The fix is an explicit ordering dependency between Docker and the mount unit, in
[reboot-resilience.md](reboot-resilience.md).

## Quota reporting caveat

Samba reports the size of the *underlying filesystem* to a connecting Mac, not the per-user quota.
Every TimeNest user therefore sees the full 293 GB regardless of their configured quota — quotas
are enforced by the application layer only, and all users share the same physical space. Worth
knowing before you promise someone 273 GB.
