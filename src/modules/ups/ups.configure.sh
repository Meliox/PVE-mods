#!/usr/bin/env bash

UPS_CONF="${CONFD_DIR}/ups.conf"

ups_defaults() { :; }
ups_load_conf() { :; }
ups_configure() {
    local package choice
    local -a missing=()
    for package in nut-client nut-server; do
        if [[ "$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true)" != "installed" ]]; then
            missing+=("$package")
        fi
    done
    [[ ${#missing[@]} -gt 0 ]] || return 0

    warn "NUT packages are required: ${missing[*]}."
    choice=$(ask "Install the missing NUT packages now? (y/N)")
    case "$choice" in
        [yY]|[yY][eE][sS])
            if ! apt-get update -qq || ! apt-get install -y "${missing[@]}"; then
                warn "NUT installation failed; UPS was not enabled."
                return 1
            fi
            for package in "${missing[@]}"; do
                if [[ "$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true)" != "installed" ]]; then
                    warn "NUT package $package is not installed; UPS was not enabled."
                    return 1
                fi
            done
            ;;
        *)
            warn "NUT installation was declined; UPS was not enabled."
            return 1
            ;;
    esac
}
ups_write_conf() {
    if [[ ! -f "$UPS_CONF" ]]; then
        printf '# pve-mods :: ups\n# No module-specific settings.\n' > "$UPS_CONF"
    fi
}
