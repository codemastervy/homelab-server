#!/bin/bash
#
# One-shot health report for the home server.
# Read-only: makes no changes, safe to run at any time.
#
set -uo pipefail

SERVER_IP="${SERVER_IP:-127.0.0.1}"

hr() { printf '\n\033[1m== %s ==\033[0m\n' "$1"; }

hr "Containers"
docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'

hr "Containers not running"
if [ -z "$(docker ps -aq --filter status=exited --filter status=dead)" ]; then
  echo "none"
else
  docker ps -a --filter status=exited --filter status=dead \
    --format 'table {{.Names}}\t{{.Status}}'
fi

hr "Disk usage"
df -h / /mnt/timenest /mnt/files 2>/dev/null

hr "Backup drive actually mounted?"
if findmnt /mnt/timenest >/dev/null 2>&1; then
  findmnt /mnt/timenest
else
  echo "!! /mnt/timenest is NOT a mount point."
  echo "!! Bind mounts are writing to the ROOT filesystem. Stop Docker before writing more."
fi

hr "Samba port allocation"
echo "Healthy: CasaOS smbd on :139/:445, docker-proxy on :1390/:4445"
sudo ss -tulpn 2>/dev/null | grep -E ':139|:445|:1390|:4445' || echo "nothing listening"

hr "Samba users known to Samba"
docker exec timenest-samba pdbedit -L 2>/dev/null || echo "container unavailable"

hr "Unix accounts inside the samba container"
for u in primary admin laptop; do
  if docker exec timenest-samba id "$u" >/dev/null 2>&1; then
    echo "ok      $(docker exec timenest-samba id "$u")"
  else
    echo "MISSING $u  -> run scripts/timenest-fix-accounts.sh"
  fi
done

hr "DNS"
dig @"$SERVER_IP" example.com +short +time=2 +tries=1 2>/dev/null || echo "DNS query failed"
docker logs --tail 200 adguardhome 2>/dev/null | grep -ci "exchange failed" \
  | xargs -I{} echo "upstream 'exchange failed' lines in last 200: {}"

hr "Reboot-resilience units"
systemctl is-enabled docker timenest-fix.service 2>/dev/null
systemctl is-active timenest-fix.service 2>/dev/null

hr "Docker disk reclaimable"
docker system df

echo
