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
#   - Every operation is idempotent (`|| true`), so a correct system is a no-op and
#     a partially broken one is repaired instead of aborting on "already exists".
#   - Readiness is POLLED, not slept. docker.service being active does not mean a
#     container inside it will accept `exec` yet.
#
set -uo pipefail

CONTAINER="timenest-samba"
BACKUP_ROOT="/backup"

# username:uid
USERS=(
  "primary:2000"
  "admin:2001"
  "laptop:2002"
)

# --- wait for the container to be genuinely running (up to ~120s) -------------
for _ in $(seq 1 60); do
  if docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; then
    break
  fi
  sleep 2
done

if ! docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; then
  logger -t timenest-fix "ERROR: $CONTAINER never became ready; giving up"
  exit 1
fi

# Container "running" precedes Samba being ready to serve; small settle margin.
sleep 5

# --- ensure a Unix account exists for each Samba user, with a pinned UID ------
for entry in "${USERS[@]}"; do
  user="${entry%%:*}"
  uid="${entry##*:}"

  docker exec "$CONTAINER" useradd -M -u "$uid" -s /usr/sbin/nologin "$user" 2>/dev/null || true
  docker exec "$CONTAINER" chown -R "$user":"$user" "$BACKUP_ROOT/$user" 2>/dev/null || true
done

logger -t timenest-fix "applied Unix account fix for: ${USERS[*]%%:*}"
