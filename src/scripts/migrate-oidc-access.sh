#!/bin/bash
set -euo pipefail

CONF_DIR="${PVE_MODs_CONF_DIR:-/etc/pve-mods}"
DEFAULT_DIR="${PVE_MODs_DEFAULT_DIR:-/usr/share/pve-mods}"
STATE_DIR="${PVE_MODs_STATE_DIR:-/var/lib/pve-mods}"
main="$CONF_DIR/pve-mods.conf"
old="$CONF_DIR/conf.d/oidc_console_access.conf"
new="$CONF_DIR/conf.d/oidc_access_policy.conf"
default="$DEFAULT_DIR/conf.d/oidc_access_policy.conf.default"
marker="$STATE_DIR/oidc-access-policy-migrated"

[[ -f "$main" ]] || exit 0
keys="$(awk -F= '
    /^\[/ { in_modules = ($0 == "[modules]") }
    in_modules && /^[^#=]+=/ {
        key = $1; gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
        if (key == "oidc_console_access" || key == "oidc_access_policy") {
            value = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            print key "=" value
        }
    }
' "$main")"
old_count="$(grep -c '^oidc_console_access=' <<< "$keys" || true)"
new_count="$(grep -c '^oidc_access_policy=' <<< "$keys" || true)"
if [[ "$old_count" != 0 && ( "$old_count" != 1 || "$new_count" != 0 ) ]]; then
    echo "pve-mods: ERROR: Conflicting OIDC access module keys in $main; resolve them before applying patches." >&2
    exit 1
fi

copy_policy() {
    if [[ -e "$new" ]] && ! cmp -s "$new" "$old" && \
        { [[ ! -f "$default" ]] || ! cmp -s "$new" "$default"; }; then
        echo "pve-mods: ERROR: Both $old and a different $new exist; resolve the policy conflict manually." >&2
        return 1
    fi
    if [[ ! -e "$new" ]] || ! cmp -s "$new" "$old"; then
        mkdir -p "$(dirname "$new")"
        tmp="$(mktemp "${new}.XXXXXX")"
        trap 'rm -f -- "$tmp"' EXIT
        cp -p -- "$old" "$tmp"
        mv -f -- "$tmp" "$new"
        trap - EXIT
    fi
}
mark_migrated() {
    mkdir -p "$STATE_DIR"
    touch "$marker"
}

if [[ "$old_count" == 0 ]]; then
    # dpkg may replace an unmodified, disabled main config with its new default.
    # Preserve a separately modified legacy policy only on the first upgrade.
    if [[ ! -e "$marker" && "$keys" == 'oidc_access_policy=0' && -f "$old" ]]; then
        copy_policy
        echo "pve-mods: Migrated the disabled OIDC Console Access policy to OIDC Access Policy."
    fi
    mark_migrated
    exit 0
fi

old_state="${keys#oidc_console_access=}"
if [[ "$old_state" != 0 && "$old_state" != 1 && "$old_state" != 2 ]]; then
    echo "pve-mods: ERROR: Invalid OIDC access module state in $main." >&2
    exit 1
fi
if [[ -f "$old" ]]; then
    copy_policy
elif [[ "$old_state" != 0 ]]; then
    echo "pve-mods: ERROR: Enabled legacy OIDC access configuration is missing: $old." >&2
    exit 1
fi

tmp="$(mktemp "${main}.XXXXXX")"
trap 'rm -f -- "$tmp"' EXIT
awk '
    /^\[/ { in_modules = ($0 == "[modules]") }
    in_modules && /^[[:space:]]*oidc_console_access[[:space:]]*=/ {
        sub(/oidc_console_access/, "oidc_access_policy")
    }
    { print }
' "$main" > "$tmp"
chmod --reference="$main" "$tmp"
mv -f -- "$tmp" "$main"
trap - EXIT
mark_migrated
echo "pve-mods: Migrated OIDC Console Access settings to OIDC Access Policy."
