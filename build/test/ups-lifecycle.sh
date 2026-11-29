#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -r "$WORK"' EXIT

mkdir -p "$WORK/root/usr/share/perl5/PVE/API2" "$WORK/root/usr/share/pve-manager/js" \
    "$WORK/patches/ups" "$WORK/conf.d" "$WORK/bin"
cp "${PVE_NODES_PM:-/usr/share/perl5/PVE/API2/Nodes.pm}" "$WORK/root/usr/share/perl5/PVE/API2/Nodes.pm"
cp "${PVE_MANAGER_JS:-/usr/share/pve-manager/js/pvemanagerlib.js}" "$WORK/root/usr/share/pve-manager/js/pvemanagerlib.js"
cp "$ROOT/src/modules/ups/patches/01-ups-api.patch" "$ROOT/src/modules/ups/patches/02-ups-menu.patch" \
    "$ROOT/src/modules/ups/patches/patches.list" "$WORK/patches/ups/"
printf '[modules]\nups=1\n' > "$WORK/pve-mods.conf"
cat > "$WORK/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PVE_TEST_LOG"
if [[ "${PVE_TEST_FAIL:-}" == "$*" ]]; then exit 1; fi
STUB
chmod +x "$WORK/bin/systemctl"
export PATH="$WORK/bin:$PATH"
export PVE_MODs_ROOT="$WORK/root" PVE_MODs_PATCHES_DIR="$WORK/patches"
export PVE_MODs_MAIN_CONF="$WORK/pve-mods.conf" PVE_MODs_CONFD_DIR="$WORK/conf.d"
export PVE_TEST_LOG="$WORK/services"

export PVE_TEST_FAIL='restart pvedaemon'
if bash "$ROOT/src/scripts/apply-patches.sh" ups > "$WORK/failed-apply" 2>&1; then
    echo 'Expected pvedaemon restart failure to be reported' >&2
    exit 1
fi
unset PVE_TEST_FAIL
: > "$PVE_TEST_LOG"
bash "$ROOT/src/scripts/apply-patches.sh" ups
grep -qFx 'restart pvedaemon' "$PVE_TEST_LOG"

: > "$PVE_TEST_LOG"
bash "$ROOT/src/scripts/revert-patches.sh" ups
grep -qFx 'restart pvedaemon' "$PVE_TEST_LOG"

bash "$ROOT/src/scripts/apply-patches.sh" ups
: > "$PVE_TEST_LOG"
bash "$ROOT/debian/pve-mods.preinst" upgrade 2.0.0 2.1.0
grep -qFx 'restart pvedaemon' "$PVE_TEST_LOG"
echo 'UPS privileged API daemon lifecycle tests passed.'
