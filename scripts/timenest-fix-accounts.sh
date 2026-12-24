#!/bin/bash
#
# Re-apply the Samba Unix-account fix inside the timenest-samba container.
#
# Why this exists:
#   Samba needs BOTH a passdb entry AND a resolvable Unix account (getpwnam) to
#   authenticate a user. TimeNest's web UI creates the former but not reliably the
#   latter, and any account created with `docker exec useradd` lives in the
#   container's non-persistent writable layer -- so it disappears whenever the
#   container is recreated (image update, --force-recreate, compose change).
#
#   Rather than remember to re-run it, this script is invoked by
#   timenest-fix.service on every boot.
#
# Design notes:
#   - UIDs are PINNED. A bare useradd takes the next free UID, which orphans the
#     ownership of backup directories already on disk (files remember the number,
#     not the name).
#   - Idempotent: it looks before it acts, so a correct system is left alone and a
#     partly broken one is repaired.
#   - An account that exists with the WRONG uid is moved to the pinned one before
#     anything is chowned. Otherwise the repair itself would hand the backups to
#     the drifted uid.
#   - Failures are reported and give exit code 1, so systemd shows the unit as
#     failed. It must never log "applied" when a login still won't work.
#   - Readiness is POLLED, not slept. docker.service being active does not mean a
#     container inside it will accept `exec` yet.
#
# Settings (environment, optional):
#   CONTAINER, BACKUP_ROOT, USERS ("name:uid name:uid"), WAIT_SECONDS
#
set -uo pipefail

CONTAINER="${CONTAINER:-timenest-samba}"
BACKUP_ROOT="${BACKUP_ROOT:-/backup}"
WAIT_SECONDS="${WAIT_SECONDS:-120}"

# username:uid
read -ra USERS <<< "${USERS:-primary:2000 admin:2001 laptop:2002}"

say() { echo "$*"; logger -t timenest-fix -- "$*" 2>/dev/null || true; }
inside() { docker exec "$CONTAINER" "$@"; }

for entry in "${USERS[@]}"; do
  if ! [[ "$entry" =~ ^[a-z_][a-z0-9_-]*:[0-9]+$ ]]; then
    say "ERROR: '$entry' is not name:uid"
    exit 1
  fi
done

# --- wait until the container accepts commands --------------------------------
waited=0
until inside true >/dev/null 2>&1; do
  if [ "$waited" -ge "$WAIT_SECONDS" ]; then
    say "ERROR: $CONTAINER never became ready; giving up"
    exit 1
  fi
  sleep 2
  waited=$((waited + 2))
done

# --- ensure a Unix account exists for each Samba user, with a pinned UID ------
failed=()
changed=()
for entry in "${USERS[@]}"; do
  user="${entry%%:*}"
  uid="${entry##*:}"
  current=$(inside id -u "$user" 2>/dev/null) || current=""

  if [ -z "$current" ]; then
    if error=$(inside useradd -M -u "$uid" -s /usr/sbin/nologin "$user" 2>&1); then
      changed+=("$user created")
    else
      say "ERROR: could not create $user with uid $uid: $error"
      failed+=("$user")
      continue
    fi
  elif [ "$current" != "$uid" ]; then
    if error=$(inside usermod -u "$uid" "$user" 2>&1); then
      changed+=("$user moved from uid $current to $uid")
    else
      say "ERROR: $user has uid $current, not $uid, and could not be moved: $error"
      failed+=("$user")
      continue
    fi
  fi

  # A Time Machine backup is hundreds of thousands of small files, so only walk
  # it when the top folder says the ownership is wrong.
  folder="$BACKUP_ROOT/$user"
  owner=$(inside stat -c %u "$folder" 2>/dev/null) || owner=""
  if [ -z "$owner" ]; then
    say "note: no $folder yet; it appears with the first backup"
  elif [ "$owner" != "$uid" ]; then
    if error=$(inside chown -R "$user:" "$folder" 2>&1); then
      changed+=("$folder given to $user")
    else
      say "ERROR: could not chown $folder: $error"
      failed+=("$user")
    fi
  fi
done

if [ "${#failed[@]}" -gt 0 ]; then
  say "ERROR: not fixed: ${failed[*]}"
  exit 1
fi
if [ "${#changed[@]}" -gt 0 ]; then
  for line in "${changed[@]}"; do say "fixed: $line"; done
else
  say "all accounts correct: ${USERS[*]%%:*}"
fi
