#!/usr/bin/env bash
# Revert hooks run before patches are removed, so defer the API reload.

set -u

if ! systemd-run --quiet --on-active=5s --unit=pve-mods-ups-reload-pvedaemon \
    systemctl reload-or-try-restart pvedaemon; then
    echo "[pve-mods] WARNING: Could not schedule pvedaemon reload. Run 'systemctl reload-or-try-restart pvedaemon' after the package operation finishes." >&2
fi

exit 100
