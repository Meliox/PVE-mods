#!/usr/bin/env bash
# Protected UPS routes need a deferred pvedaemon reload as well as a pveproxy reload.

set -u

if ! systemd-run --quiet --on-active=5s --unit=pve-mods-ups-reload-pvedaemon \
    systemctl reload-or-try-restart pvedaemon; then
    echo "[pve-mods] WARNING: Could not schedule pvedaemon reload. Run 'systemctl reload-or-try-restart pvedaemon' after the package operation finishes." >&2
fi

exit 100
