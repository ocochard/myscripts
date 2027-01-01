#!/bin/sh
#
# monit check: /etc/rc still running long after boot.
#
# monit starts early in rc and restarts the services it knows about, so a boot
# blocked on a later step (e.g. an NFS mount retrying forever) looks healthy
# while cron, smartd, jails, etc. never start.
#
# Install:
#   cp monit_boot.sh /usr/local/bin/
#   chmod +x /usr/local/bin/monit_boot.sh
# Then in /usr/local/etc/monitrc:
#
#   check program boot with path /usr/local/bin/monit_boot.sh
#       if status != 0 then alert
#
# Usage: monit_boot.sh [max_seconds]
# Exit 0 = boot finished or still within the limit, 1 = stuck (alert).

set -u

MAX=${1:-600}

pid=$(pgrep -o -f '^/bin/sh (-o verify )?/etc/rc( autoboot)?$')
[ -n "$pid" ] && age=$(ps -o etimes= -p "$pid" | tr -d ' ')

if [ -z "${age:-}" ]; then
	echo "OK: boot finished"
	exit 0
fi

if [ "$age" -lt "$MAX" ]; then
	echo "OK: booting for ${age}s"
	exit 0
fi

# The deepest descendant is what rc is waiting for.
while child=$(pgrep -o -P "$pid"); do
	pid=$child
done

echo "CRITICAL: /etc/rc still running after ${age}s, blocked on pid ${pid}: $(ps -ww -o command= -p "$pid")"
exit 1
