#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -r "$WORK"' EXIT

mkdir -p "$WORK/usr/share/perl5/PVE/API2" "$WORK/usr/share/pve-manager/js"
cp "${PVE_NODES_PM:-/usr/share/perl5/PVE/API2/Nodes.pm}" "$WORK/usr/share/perl5/PVE/API2/Nodes.pm"
cp "${PVE_MANAGER_JS:-/usr/share/pve-manager/js/pvemanagerlib.js}" "$WORK/usr/share/pve-manager/js/pvemanagerlib.js"
cp "$WORK/usr/share/perl5/PVE/API2/Nodes.pm" "$WORK/nodes-before"
cp "$WORK/usr/share/pve-manager/js/pvemanagerlib.js" "$WORK/js-before"
for patch_name in 01-ups-api.patch 02-ups-menu.patch; do
    patch -d "$WORK" -p1 -F0 -f < "$ROOT/src/modules/ups/patches/$patch_name"
done
node --check "$WORK/usr/share/pve-manager/js/pvemanagerlib.js"
PVE_UPS_PATCH_ROOT="$WORK" prove "$ROOT/tests/modules/ups/ups-api.t"
for patch_name in 02-ups-menu.patch 01-ups-api.patch; do
    patch -d "$WORK" -p1 -F0 -f -R < "$ROOT/src/modules/ups/patches/$patch_name"
done
cmp "$WORK/nodes-before" "$WORK/usr/share/perl5/PVE/API2/Nodes.pm"
cmp "$WORK/js-before" "$WORK/usr/share/pve-manager/js/pvemanagerlib.js"
node --test "$ROOT/tests/modules/ups/ups-gui.test.js" "$ROOT/tests/modules/node_info/ups-details.test.js"
bash "$ROOT/tests/modules/oidc_access_policy/oidc-access-configure.sh"
prove "$ROOT/tests/modules/oidc_access_policy/oidc-access-policy.t" "$ROOT/tests/modules/ups/ups-config.t" "$ROOT/tests/modules/ups/ups-edit.t" "$ROOT/tests/modules/ups/ups-manager.t" \
    "$ROOT/tests/modules/ups/ups-status.t" "$ROOT/tests/modules/ups/ups-legacy-recovery.t"

mkdir -p "$WORK/configure.d" "$WORK/conf.d"
cp "$ROOT/src/modules/ups/ups.configure.sh" "$WORK/configure.d/ups.sh"
for mod in node_info nag_screen oidc_access_policy guest_summary node_search network_topology; do
    printf '%s_defaults() { :; }\n%s_load_conf() { :; }\n' "$mod" "$mod" > "$WORK/configure.d/$mod.sh"
done
export PVE_MODs_CONFIGURE_D="$WORK/configure.d"
sed '$d' "$ROOT/src/scripts/pve-mods-configure" > "$WORK/configure-functions.sh"
source "$WORK/configure-functions.sh"
CONF_FILE="$WORK/pve-mods.conf"
CONFD_DIR="$WORK/conf.d"
UPS_CONF="$CONFD_DIR/ups.conf"
NODES_PM="$WORK/Nodes.pm"
APPLY_PATCHES="$WORK/apply.sh"
REVERT_PATCHES="$WORK/revert.sh"
: > "$NODES_PM"
printf '#!/bin/bash\nprintf "apply:%%s\\n" "$1" >> "%s"\n' "$WORK/actions" > "$APPLY_PATCHES"
printf '#!/bin/bash\nprintf "revert:%%s\\n" "$1" >> "%s"\n' "$WORK/actions" > "$REVERT_PATCHES"
chmod +x "$APPLY_PATCHES" "$REVERT_PATCHES"
MOD_NODE_INFO=1; MOD_NAG_SCREEN=0; MOD_OIDC_ACCESS_POLICY=0; MOD_GUEST_SUMMARY=0
MOD_NODE_SEARCH=1; MOD_UPS=0; PVE_TRIGGER_ENABLED=0
MOD_NETWORK_TOPOLOGY=0
write_main_conf
(
    dpkg-query() { printf installed; }
    main <<< 7 > "$WORK/menu-enable"
    _load_main_conf
    [[ "$MOD_UPS/$MOD_NODE_INFO/$MOD_NODE_SEARCH" == "1/1/1" ]]
    main <<< 7 > "$WORK/menu-disable"
    _load_main_conf
    [[ "$MOD_UPS/$MOD_NODE_INFO/$MOD_NODE_SEARCH" == "0/1/1" ]]
)
printf 'apply:ups\nrevert:ups\n' > "$WORK/expected-actions"
cmp "$WORK/actions" "$WORK/expected-actions"

(
    dpkg-query() { return 1; }
    apt-get() { printf '%s\n' "$*" >> "$WORK/apt-actions"; return 1; }
    MOD_UPS=0
    cp "$CONF_FILE" "$WORK/config-before-install"
    if (main <<< $'7\nn' > "$WORK/menu-decline"); then
        echo 'Enabling UPS unexpectedly succeeded without NUT' >&2
        exit 1
    fi
    cmp "$CONF_FILE" "$WORK/config-before-install"
    [[ ! -e "$WORK/apt-actions" ]]
    if (main <<< $'7\ny' > "$WORK/menu-install-failure"); then
        echo 'Enabling UPS unexpectedly succeeded after an installation failure' >&2
        exit 1
    fi
    cmp "$CONF_FILE" "$WORK/config-before-install"
    grep -q '^update -qq$' "$WORK/apt-actions"
)
(
    installed=0
    dpkg-query() { [[ "$installed" == 1 ]] && printf installed; }
    apt-get() {
        printf '%s\n' "$*" >> "$WORK/apt-success-actions"
        [[ "$1" != install ]] || installed=1
        return 0
    }
    ups_configure <<< y > "$WORK/install-success"
    grep -q '^install -y nut-client nut-server$' "$WORK/apt-success-actions"
)
echo 'UPS isolated integration tests passed.'
