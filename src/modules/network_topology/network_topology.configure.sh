#!/usr/bin/env bash

NETWORK_TOPOLOGY_CONF="${CONFD_DIR}/network_topology.conf"

network_topology_defaults() { :; }
network_topology_load_conf() { :; }
network_topology_configure() { :; }
network_topology_write_conf() {
    if [[ ! -f "$NETWORK_TOPOLOGY_CONF" ]]; then
        cat > "$NETWORK_TOPOLOGY_CONF" <<EOT
# pve-mods :: network_topology
# No tunable settings. Enable or disable this module in the main configuration.
EOT
    fi
}
