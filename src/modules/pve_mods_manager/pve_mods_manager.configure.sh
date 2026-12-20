#!/usr/bin/env bash

PVE_MODS_MANAGER_CONF="${CONFD_DIR}/pve_mods_manager.conf"

pve_mods_manager_defaults() { :; }
pve_mods_manager_load_conf() { :; }
pve_mods_manager_configure() { :; }
pve_mods_manager_write_conf() {
    if [[ ! -f "$PVE_MODS_MANAGER_CONF" ]]; then
        cat > "$PVE_MODS_MANAGER_CONF" <<EOT
# pve-mods :: pve_mods_manager
# No tunable settings. Enable or disable this module in the main configuration.
EOT
    fi
}
