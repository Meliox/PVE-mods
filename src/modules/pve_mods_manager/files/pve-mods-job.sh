#!/usr/bin/env bash
# /usr/lib/pve-mods/pve-mods-job.sh <job-dir>
#
# Runs one module change prepared by PVE::PVEMods::Manager. It is started in its own systemd
# unit so that the pveproxy/pvedaemon restarts done by apply-patches.sh cannot kill it.
#
# The job directory holds:
#   job.env         MOD, ACTION (apply|revert|reapply|configure), PACKAGES, HOOKS, CHECKS, WAS_ENABLED
#   new-main.conf   main configuration to install
#   new-mod.conf    module configuration to install
#   log, status     written here (status: queued, running, ok, warning, failed)
#
# Order: install packages (nothing is changed if this fails) -> install configuration -> revert/
# apply patches -> post-save hooks. If patching fails, the previous configuration and patch state
# are restored. Disabling a module always keeps it disabled; if its patches cannot be reverted the
# job ends with the status 'warning'.

set -u

JOB_DIR="${1:-}"
[[ -d "$JOB_DIR" && -f "$JOB_DIR/job.env" ]] || { echo "usage: $0 <job-dir>" >&2; exit 2; }

MAIN_CONF="${PVE_MODs_MAIN_CONF:-/etc/pve-mods/pve-mods.conf}"
CONFD_DIR="${PVE_MODs_CONFD_DIR:-/etc/pve-mods/conf.d}"
APPLY_PATCHES="${PVE_MODs_APPLY_PATCHES:-/usr/lib/pve-mods/apply-patches.sh}"
REVERT_PATCHES="${PVE_MODs_REVERT_PATCHES:-/usr/lib/pve-mods/revert-patches.sh}"
LOCK_FILE="${PVE_MODs_JOB_LOCK:-/run/lock/pve-mods-job.lock}"
STATE_DIR="${PVE_MODs_STATE_DIR:-/var/lib/pve-mods}"

exec >>"$JOB_DIR/log" 2>&1

say() { echo "[pve-mods] $*"; }
set_status() { printf '%s\n' "$1" > "$JOB_DIR/status"; }
fail() {
    say "ERROR: $*"
    set_status failed
    exit 1
}

MOD="" ACTION="" PACKAGES="" HOOKS="" CHECKS="" WAS_ENABLED=0
while IFS='=' read -r key value; do
    case "$key" in
        MOD) MOD="$value" ;;
        ACTION) ACTION="$value" ;;
        PACKAGES) PACKAGES="$value" ;;
        HOOKS) HOOKS="$value" ;;
        CHECKS) CHECKS="$value" ;;
        WAS_ENABLED) WAS_ENABLED="$value" ;;
    esac
done < "$JOB_DIR/job.env"

[[ "$MOD" =~ ^[a-z][a-z0-9_]{0,63}$ ]] || fail "invalid module name"
[[ "$ACTION" =~ ^(apply|revert|reapply|configure)$ ]] || fail "invalid action"
[[ "$WAS_ENABLED" =~ ^[01]$ ]] || fail "invalid state"
for package in $PACKAGES; do
    [[ "$package" =~ ^[a-z0-9][a-z0-9+.-]{0,99}$ ]] || fail "invalid package name"
done
for hook in $HOOKS; do
    [[ "$hook" =~ ^(dmi-cache)$ ]] || fail "unknown hook"
done
for check in $CHECKS; do
    [[ "$check" =~ ^(sensors)$ ]] || fail "unknown check"
done

mkdir -p "$(dirname "$LOCK_FILE")"
exec 9>"$LOCK_FILE"
flock -n 9 || fail "another pve-mods job is running"
set_status running
say "Change for module '$MOD': $ACTION"

MOD_CONF="$CONFD_DIR/$MOD.conf"
[[ -f "$MAIN_CONF" ]] && cp -p "$MAIN_CONF" "$JOB_DIR/prev-main.conf"
[[ -f "$MOD_CONF" ]] && cp -p "$MOD_CONF" "$JOB_DIR/prev-mod.conf"

install_conf() {
    local source="$1" target="$2"
    mkdir -p "$(dirname "$target")" || return 1
    install -m 644 "$source" "$target.pve-mods-new" && mv -f "$target.pve-mods-new" "$target"
}

restore_conf() {
    local saved="$1" target="$2"
    if [[ -f "$saved" ]]; then
        install_conf "$saved" "$target"
    else
        rm -f "$target"
    fi
}

# Back to the state before the job: previous configuration and patch state.
rollback() {
    say "Restoring the previous configuration"
    restore_conf "$JOB_DIR/prev-main.conf" "$MAIN_CONF"
    restore_conf "$JOB_DIR/prev-mod.conf" "$MOD_CONF"
    if [[ "$WAS_ENABLED" == 1 ]]; then
        "$REVERT_PATCHES" "$MOD" >/dev/null 2>&1
        "$APPLY_PATCHES" "$MOD"
    else
        "$REVERT_PATCHES" "$MOD"
    fi
}

if [[ -n "$PACKAGES" && "$ACTION" != revert ]]; then
    say "Installing packages: $PACKAGES"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq || fail "apt-get update failed; nothing was changed"
    # shellcheck disable=SC2086
    apt-get install -y $PACKAGES || fail "package installation failed; nothing was changed"
    for package in $PACKAGES; do
        [[ "$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null)" == installed ]] \
            || fail "package $package is not installed; nothing was changed"
    done
fi

# Checks of the features being turned on, after their packages are in place. Nothing is changed yet.
if [[ "$ACTION" != revert ]]; then
    for check in $CHECKS; do
        case "$check" in
            sensors)
                found="$(sensors -J 2>/dev/null | tr -d '[:space:]')"
                [[ -n "$found" && "$found" != "{}" ]] \
                    || fail "lm-sensors reports no sensors. Load the kernel sensor drivers (run sensors-detect), then try again. Nothing was changed."
                ;;
        esac
    done
fi

[[ -f "$JOB_DIR/new-main.conf" && -f "$JOB_DIR/new-mod.conf" ]] || fail "job files are missing"
install_conf "$JOB_DIR/new-mod.conf" "$MOD_CONF" || { rollback; fail "could not write $MOD_CONF"; }
install_conf "$JOB_DIR/new-main.conf" "$MAIN_CONF" || { rollback; fail "could not write $MAIN_CONF"; }
say "Configuration saved"

ok=1
revert_failed=0
case "$ACTION" in
    apply)
        "$APPLY_PATCHES" "$MOD" || ok=0
        ;;
    revert)
        # Disabling must stick even when the patches cannot be reverted (for example because they no
        # longer match this Proxmox VE version): rolling back would leave the module stuck on.
        "$REVERT_PATCHES" "$MOD" || revert_failed=1
        ;;
    reapply)
        # One restart for the whole change: only the final apply restarts the services.
        PVE_MODs_NO_RESTART=1 "$REVERT_PATCHES" "$MOD" || ok=0
        [[ "$ok" == 1 ]] && { "$APPLY_PATCHES" "$MOD" || ok=0; }
        ;;
    configure)
        ;;
esac

if [[ "$ok" == 1 ]]; then
    for hook in $HOOKS; do
        case "$hook" in
            dmi-cache)
                type="$(awk -F= '/^\[/ { s = ($0 == "[system_info]") } s && $1 == "type" { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$MOD_CONF")"
                [[ "$type" =~ ^[0-9]+$ ]] || type=1
                mkdir -p "$STATE_DIR"
                if dmidecode -t "$type" > "$STATE_DIR/dmidecode-type$type.txt" 2>/dev/null; then
                    chmod 644 "$STATE_DIR/dmidecode-type$type.txt"
                    say "DMI data cached"
                else
                    say "WARNING: could not read DMI data"
                fi
                ;;
        esac
    done
fi

if [[ "$ok" != 1 ]]; then
    say "Applying the change failed"
    rollback
    # The revert step of a reapply did not restart the services.
    if [[ "$ACTION" == reapply && "${PVE_MODs_ROOT:-/}" == "/" ]]; then
        systemctl restart pveproxy 2>/dev/null || true
    fi
    fail "the change was rolled back"
fi

if [[ "$revert_failed" == 1 ]]; then
    say "WARNING: the module is disabled, but some of its patches could not be reverted."
    say "They probably do not match this Proxmox VE version. Check the messages above."
    set_status warning
    exit 0
fi

say "Done. Reload the browser (Ctrl+Shift+R) to load the updated interface."
set_status ok
exit 0
