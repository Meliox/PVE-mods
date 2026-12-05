#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -r "$WORK"' EXIT

TARGET="$WORK/usr/share/pve-manager/js/pvemanagerlib.js"
PATCH="$ROOT/src/modules/network_topology/patches/01-network-topology-menu.patch"
mkdir -p "$(dirname "$TARGET")"
cp "${PVE_MANAGER_JS:-/usr/share/pve-manager/js/pvemanagerlib.js}" "$TARGET"
cp "$TARGET" "$WORK/before.js"
patch -d "$WORK" -p1 -F0 --batch --forward < "$PATCH"
node --check "$TARGET"
node --check "$ROOT/src/modules/network_topology/files/PveMods_NetworkTopology.js"
node --test "$ROOT/tests/modules/network_topology/network-topology.test.js"
patch -d "$WORK" -p1 -F0 --batch --reverse < "$PATCH"
cmp "$WORK/before.js" "$TARGET"

mkdir -p "$WORK/configure.d" "$WORK/conf.d"
cp "$ROOT/src/modules/network_topology/network_topology.configure.sh" "$WORK/configure.d/network_topology.sh"
for mod in node_info nag_screen oidc_access_policy guest_summary node_search ups; do
    printf '%s_defaults() { :; }\n%s_load_conf() { :; }\n' "$mod" "$mod" > "$WORK/configure.d/$mod.sh"
done
export PVE_MODs_CONFIGURE_D="$WORK/configure.d"
sed '$d' "$ROOT/src/scripts/pve-mods-configure" > "$WORK/configure-functions.sh"
source "$WORK/configure-functions.sh"
CONF_FILE="$WORK/pve-mods.conf"
CONFD_DIR="$WORK/conf.d"
NETWORK_TOPOLOGY_CONF="$CONFD_DIR/network_topology.conf"
NODES_PM="$WORK/Nodes.pm"
APPLY_PATCHES="$WORK/apply.sh"
REVERT_PATCHES="$WORK/revert.sh"
: > "$NODES_PM"
printf '#!/bin/bash\nprintf "apply:%%s\\n" "$1" >> "%s"\n' "$WORK/actions" > "$APPLY_PATCHES"
printf '#!/bin/bash\nprintf "revert:%%s\\n" "$1" >> "%s"\n' "$WORK/actions" > "$REVERT_PATCHES"
chmod +x "$APPLY_PATCHES" "$REVERT_PATCHES"
MOD_NODE_INFO=1; MOD_NAG_SCREEN=0; MOD_OIDC_ACCESS_POLICY=0; MOD_GUEST_SUMMARY=0
MOD_NODE_SEARCH=0; MOD_UPS=1; MOD_NETWORK_TOPOLOGY=0; PVE_TRIGGER_ENABLED=0
write_main_conf
main <<< 8 > "$WORK/enable"
_load_main_conf
[[ "$MOD_NETWORK_TOPOLOGY/$MOD_NODE_INFO/$MOD_UPS" == "1/1/1" ]]
main <<< 8 > "$WORK/disable"
_load_main_conf
[[ "$MOD_NETWORK_TOPOLOGY/$MOD_NODE_INFO/$MOD_UPS" == "0/1/1" ]]
MOD_NETWORK_TOPOLOGY=2
write_main_conf
main <<< $'8\nr' > "$WORK/retry-incompatible"
_load_main_conf
[[ "$MOD_NETWORK_TOPOLOGY" == 1 ]]
MOD_NETWORK_TOPOLOGY=2
write_main_conf
main <<< $'8\nd' > "$WORK/disable-incompatible"
_load_main_conf
[[ "$MOD_NETWORK_TOPOLOGY" == 0 ]]
printf 'apply:network_topology\nrevert:network_topology\napply:network_topology\nrevert:network_topology\n' > "$WORK/expected-actions"
cmp "$WORK/actions" "$WORK/expected-actions"
echo 'Network Topology patch and configuration tests passed.'
