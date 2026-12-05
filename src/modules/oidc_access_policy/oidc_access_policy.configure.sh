#!/usr/bin/env bash
# oidc_access_policy.configure.sh - Configure the oidc_access_policy module
#
# Sourced by pve-mods-configure. Requires CONFD_DIR and the helper functions
# (info, warn, ask) to be defined in the calling script before this file is
# sourced.
#
# Provides the standard four-function module API:
#   oidc_access_policy_defaults    — set variables to safe defaults
#   oidc_access_policy_load_conf   — parse the module configuration
#   oidc_access_policy_configure   — choose the trusted group and allowed features
#   oidc_access_policy_write_conf  — write the module configuration
#
OIDC_ACCESS_POLICY_CONF="${CONFD_DIR}/oidc_access_policy.conf"

oidc_access_policy_defaults() {
    OIDC_ACCESS_POLICY_GROUP=""
    OIDC_ACCESS_POLICY_UPGRADE=0
    OIDC_ACCESS_POLICY_SHELL=0
    OIDC_ACCESS_POLICY_UPS=0
}

_oidc_access_policy_read() {
    local line
    line=$(grep -E "^[[:space:]]*$1[[:space:]]*=" "$OIDC_ACCESS_POLICY_CONF" 2>/dev/null | head -n1)
    echo "${line#*=}" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g'
}

oidc_access_policy_load_conf() {
    [[ -f "$OIDC_ACCESS_POLICY_CONF" ]] || return 0
    OIDC_ACCESS_POLICY_GROUP="$(_oidc_access_policy_read group)"
    OIDC_ACCESS_POLICY_UPGRADE="$(_oidc_access_policy_read upgrade)"
    OIDC_ACCESS_POLICY_SHELL="$(_oidc_access_policy_read shell)"
    OIDC_ACCESS_POLICY_UPS="$(_oidc_access_policy_read ups)"
    return 0
}

oidc_access_policy_configure() {
    local input
    warn "These features grant root-equivalent access. Only use a group trusted with full node control."
    echo "Console features require Sys.Console; UPS management requires Sys.Modify on the node."
    echo "Choose the shared group explicitly; existing separate group lists are not merged."
    while true; do
        input=$(ask "Trusted Proxmox group (empty disables all features)")
        if [[ -z "$input" || "$input" =~ ^[A-Za-z0-9._-]+$ ]]; then
            OIDC_ACCESS_POLICY_GROUP="$input"
            break
        fi
        warn "Enter one valid Proxmox group name."
    done
    OIDC_ACCESS_POLICY_UPGRADE=0
    OIDC_ACCESS_POLICY_SHELL=0
    OIDC_ACCESS_POLICY_UPS=0
    [[ -n "$OIDC_ACCESS_POLICY_GROUP" ]] || return 0

    if _oidc_access_policy_ask_yes_no "Enable the node 'Upgrade' console? (Y/N)"; then
        OIDC_ACCESS_POLICY_UPGRADE=1
    fi
    if _oidc_access_policy_ask_yes_no "Enable passwordless ROOT access to the node 'Shell' tab? (Y/N)"; then
        OIDC_ACCESS_POLICY_SHELL=1
    fi
    if _oidc_access_policy_ask_yes_no "Enable UPS management? (Y/N)"; then
        OIDC_ACCESS_POLICY_UPS=1
    fi
    return 0
}

_oidc_access_policy_ask_yes_no() {
    local prompt="$1" input
    while true; do
        input=$(ask "$prompt")
        case "$input" in
            [Yy]) return 0 ;;
            [Nn]) return 1 ;;
            *) warn "Please enter Y or N." ;;
        esac
    done
}

oidc_access_policy_write_conf() {
    mkdir -p "$CONFD_DIR"
    cat > "$OIDC_ACCESS_POLICY_CONF" <<EOF
# pve-mods :: oidc_access_policy mod configuration
# Each enabled feature grants the trusted group root-equivalent access.
[access]
group=${OIDC_ACCESS_POLICY_GROUP}
upgrade=${OIDC_ACCESS_POLICY_UPGRADE}
shell=${OIDC_ACCESS_POLICY_SHELL}
ups=${OIDC_ACCESS_POLICY_UPS}
EOF
}
