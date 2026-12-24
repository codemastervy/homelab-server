#!/bin/bash
#
# Health report for the home server.
# Read-only: makes no changes, safe to run at any time.
#
#   health-check.sh           full report, ending with a list of problems
#   health-check.sh --quiet   print only the problems (for the timer)
#
# Exit code: 0 all good, 1 something needs attention.
#
# Settings (environment, optional):
#   SERVER_IP        address AdGuard answers on              (127.0.0.1)
#   MOUNTS           drives that must really be mounted      (/mnt/timenest /mnt/files)
#   DISK_LIMIT       percent full that counts as a problem   (90)
#   BACKUP_ROOT      where the Time Machine folders are      (/mnt/timenest)
#   BACKUP_USERS     whose backups to look at                (primary admin laptop)
#   BACKUP_MAX_DAYS  how old the newest backup may be        (3)
#   NOTIFY_URL       POST the problems here as plain text, e.g. an ntfy topic.
#                    Treat it as a secret: anyone who has it can read or send.
#
set -uo pipefail

SERVER_IP="${SERVER_IP:-127.0.0.1}"
MOUNTS="${MOUNTS:-/mnt/timenest /mnt/files}"
DISK_LIMIT="${DISK_LIMIT:-90}"
BACKUP_ROOT="${BACKUP_ROOT:-/mnt/timenest}"
BACKUP_USERS="${BACKUP_USERS:-primary admin laptop}"
BACKUP_MAX_DAYS="${BACKUP_MAX_DAYS:-3}"
NOTIFY_URL="${NOTIFY_URL:-}"

quiet=""
case "${1:-}" in
  "") ;;
  --quiet) quiet=1 ;;
  *) sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'; [ "$1" = --help ]; exit $(($? * 2)) ;;
esac

problems=()
problem() { problems+=("$1"); [ -n "$quiet" ] || echo "!! $1"; }
hr() { [ -n "$quiet" ] || printf '\n\033[1m== %s ==\033[0m\n' "$1"; }
# Runs a command for the full report only.
show() { [ -n "$quiet" ] || "$@"; }

hr "Containers"
if ! names=$(docker ps -a --format '{{.Names}}|{{.State}}|{{.Status}}' 2>&1); then
  problem "Docker is not answering: ${names%%$'\n'*}"
else
  show docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
  while IFS='|' read -r name state status; do
    [ -n "$name" ] || continue
    case "$state" in
      running)
        case "$status" in *"(unhealthy)"*) problem "$name is running but unhealthy" ;; esac ;;
      # "restarting" is a crash loop; docker ps makes it look nearly alive.
      *) problem "$name is $state ($status)" ;;
    esac
  done <<< "$names"
fi

hr "Drives"
for mount in $MOUNTS; do
  if findmnt "$mount" >/dev/null 2>&1; then
    show findmnt "$mount"
  else
    problem "$mount is NOT mounted. Containers using it are writing to the boot disk: stop Docker first, then fix the drive"
  fi
done
# shellcheck disable=SC2086  # a list of paths
show df -h / $MOUNTS 2>/dev/null
# shellcheck disable=SC2086
while read -r used target; do
  used="${used%\%}"
  [[ "$used" =~ ^[0-9]+$ ]] || continue
  [ "$used" -lt "$DISK_LIMIT" ] || problem "$target is $used% full"
done < <(df --output=pcent,target / $MOUNTS 2>/dev/null | sort -u)

hr "Newest Time Machine backup"
if findmnt "$BACKUP_ROOT" >/dev/null 2>&1; then
  for user in $BACKUP_USERS; do
    folder="$BACKUP_ROOT/$user"
    [ -d "$folder" ] || { show echo "$user: no backups yet"; continue; }
    # macOS rewrites these files in the bundle on every backup, so there is no
    # need to walk the hundreds of thousands of band files.
    newest=$(find "$folder" -maxdepth 2 -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -1)
    if [ -z "$newest" ]; then
      show echo "$user: no backups yet (or this needs sudo to see)"
      continue
    fi
    days=$(( ($(date +%s) - ${newest%.*}) / 86400 ))
    show echo "$user: $days day(s) ago"
    [ "$days" -le "$BACKUP_MAX_DAYS" ] || problem "no backup from $user for $days days"
  done
fi

hr "Samba ports"
show echo "Healthy: CasaOS smbd on :139/:445, docker-proxy on :1390/:4445"
ports=$(ss -tln 2>/dev/null | awk '{print $4}')
for port in 139 445 1390 4445; do
  if grep -q ":$port\$" <<< "$ports"; then
    show echo "ok      :$port"
  else
    problem "nothing is listening on :$port"
  fi
done

hr "Unix accounts inside the samba container"
for user in $BACKUP_USERS; do
  if account=$(docker exec timenest-samba id "$user" 2>/dev/null); then
    show echo "ok      $account"
  else
    problem "$user has no Unix account in timenest-samba, so cannot log in: run scripts/timenest-fix-accounts.sh"
  fi
done

hr "DNS"
if answer=$(dig @"$SERVER_IP" example.com +short +time=2 +tries=1 2>/dev/null) && [ -n "$answer" ]; then
  show echo "$answer"
else
  problem "AdGuard at $SERVER_IP did not answer a DNS query"
fi
failures=$(docker logs --tail 200 adguardhome 2>&1 | grep -ci "exchange failed")
show echo "upstream 'exchange failed' lines in the last 200: $failures"

hr "Units that must survive a reboot"
for unit in docker timenest-fix.service; do
  if state=$(systemctl is-enabled "$unit" 2>/dev/null); then
    show echo "$unit: $state"
  else
    problem "$unit is not enabled, so it won't start after a reboot"
  fi
done
if systemctl is-failed --quiet timenest-fix.service 2>/dev/null; then
  problem "timenest-fix.service failed: journalctl -u timenest-fix.service"
fi

hr "Docker disk use"
show docker system df

hr "Summary"
if [ "${#problems[@]}" -eq 0 ]; then
  show echo "All good."
  exit 0
fi
printf -- '- %s\n' "${problems[@]}"
if [ -n "$NOTIFY_URL" ]; then
  # From stdin, so the address isn't in the process list.
  printf 'url = "%s"\n' "$NOTIFY_URL" \
    | curl -fsS -m 10 -o /dev/null -H "Title: Home server needs attention" \
        --data-binary "$(printf -- '- %s\n' "${problems[@]}")" --config - \
    || echo "(could not send the notification)" >&2
fi
exit 1
