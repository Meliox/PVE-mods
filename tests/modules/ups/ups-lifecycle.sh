#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -r "$WORK"' EXIT

mkdir -p "$WORK/root/usr/share/perl5/PVE/API2" "$WORK/root/usr/share/pve-manager/js" \
    "$WORK/patches/ups" "$WORK/conf.d" "$WORK/bin"
cp "${PVE_NODES_PM:-/usr/share/perl5/PVE/API2/Nodes.pm}" "$WORK/root/usr/share/perl5/PVE/API2/Nodes.pm"
cp "${PVE_MANAGER_JS:-/usr/share/pve-manager/js/pvemanagerlib.js}" "$WORK/root/usr/share/pve-manager/js/pvemanagerlib.js"
cp "$WORK/root/usr/share/perl5/PVE/API2/Nodes.pm" "$WORK/nodes-before"
cp "$WORK/root/usr/share/pve-manager/js/pvemanagerlib.js" "$WORK/js-before"
cp "$ROOT/src/modules/ups/patches/01-ups-api.patch" "$ROOT/src/modules/ups/patches/02-ups-menu.patch" \
    "$ROOT/src/modules/ups/patches/patches.list" \
    "$ROOT/src/modules/ups/patches/post-apply.sh" "$ROOT/src/modules/ups/patches/post-revert.sh" \
    "$WORK/patches/ups/"
chmod +x "$WORK/patches/ups/post-apply.sh" "$WORK/patches/ups/post-revert.sh"
printf '[modules]\nups=1\n' > "$WORK/pve-mods.conf"
cat > "$WORK/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$PVE_TEST_LOG"
if [[ "${PVE_TEST_FAIL:-}" == systemctl ]]; then exit 1; fi
STUB
cat > "$WORK/bin/systemd-run" <<'STUB'
#!/usr/bin/env bash
printf 'systemd-run %s\n' "$*" >> "$PVE_TEST_LOG"
if [[ "${PVE_TEST_FAIL:-}" == systemd-run ]]; then exit 1; fi
STUB
chmod +x "$WORK/bin/systemctl" "$WORK/bin/systemd-run"
export PATH="$WORK/bin:$PATH"
export PVE_MODs_ROOT="$WORK/root" PVE_MODs_PATCHES_DIR="$WORK/patches"
export PVE_MODs_MAIN_CONF="$WORK/pve-mods.conf" PVE_MODs_CONFD_DIR="$WORK/conf.d"
export PVE_TEST_LOG="$WORK/services"

printf '%s\n' \
    'systemd-run --quiet --on-active=5s --unit=pve-mods-ups-reload-pvedaemon systemctl reload-or-try-restart pvedaemon' \
    'systemctl reload-or-try-restart pveproxy' > "$WORK/expected-refresh"

export PVE_TEST_FAIL=systemd-run
bash "$ROOT/src/scripts/apply-patches.sh" ups > "$WORK/failed-apply" 2>&1
grep -qF 'WARNING: Could not schedule pvedaemon reload.' "$WORK/failed-apply"
grep -qF "Run 'systemctl reload-or-try-restart pvedaemon' after the package operation finishes." "$WORK/failed-apply"
cmp "$WORK/expected-refresh" "$PVE_TEST_LOG"
unset PVE_TEST_FAIL
: > "$PVE_TEST_LOG"
bash "$ROOT/src/scripts/apply-patches.sh" ups
cmp "$WORK/expected-refresh" "$PVE_TEST_LOG"

: > "$PVE_TEST_LOG"
bash "$ROOT/src/scripts/revert-patches.sh" ups
cmp "$WORK/expected-refresh" "$PVE_TEST_LOG"
cmp "$WORK/nodes-before" "$WORK/root/usr/share/perl5/PVE/API2/Nodes.pm"
cmp "$WORK/js-before" "$WORK/root/usr/share/pve-manager/js/pvemanagerlib.js"

bash "$ROOT/src/scripts/apply-patches.sh" ups
: > "$PVE_TEST_LOG"
PVE_TEST_FAIL=systemd-run bash "$ROOT/src/scripts/revert-patches.sh" ups > "$WORK/failed-revert" 2>&1
grep -qF 'WARNING: Could not schedule pvedaemon reload.' "$WORK/failed-revert"
cmp "$WORK/expected-refresh" "$PVE_TEST_LOG"
cmp "$WORK/nodes-before" "$WORK/root/usr/share/perl5/PVE/API2/Nodes.pm"
cmp "$WORK/js-before" "$WORK/root/usr/share/pve-manager/js/pvemanagerlib.js"

bash "$ROOT/src/scripts/apply-patches.sh" ups
: > "$PVE_TEST_LOG"
bash "$ROOT/debian/pve-mods.preinst" upgrade 2.0.0 2.1.0
printf 'systemctl reload-or-try-restart pveproxy\n' > "$WORK/expected-preinst"
cmp "$WORK/expected-preinst" "$PVE_TEST_LOG"
cmp "$WORK/nodes-before" "$WORK/root/usr/share/perl5/PVE/API2/Nodes.pm"
cmp "$WORK/js-before" "$WORK/root/usr/share/pve-manager/js/pvemanagerlib.js"
echo 'UPS privileged API daemon lifecycle tests passed.'
