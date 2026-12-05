#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export PVE_MODs_CONF_DIR="$WORK/etc"
export PVE_MODs_DEFAULT_DIR="$WORK/default"
export PVE_MODs_STATE_DIR="$WORK/state"
mkdir -p "$PVE_MODs_CONF_DIR/conf.d" "$PVE_MODs_DEFAULT_DIR/conf.d"
main="$PVE_MODs_CONF_DIR/pve-mods.conf"
old="$PVE_MODs_CONF_DIR/conf.d/oidc_console_access.conf"
new="$PVE_MODs_CONF_DIR/conf.d/oidc_access_policy.conf"
default="$PVE_MODs_DEFAULT_DIR/conf.d/oidc_access_policy.conf.default"
migrate() { bash "$ROOT/src/scripts/migrate-oidc-access.sh"; }
fail() { echo "[test] $*" >&2; exit 1; }

printf '[access]\ngroup=\nupgrade=0\nshell=0\n' > "$default"
printf '[access]\nupgrade=1\nupgrade_groups=old-admins\nshell=1\nshell_groups=other-admins\n' > "$old"
for state in 0 1 2; do
    printf '[modules]\nnode_info=1\noidc_console_access=%s\n\n[other]\noidc_console_access=untouched\n' "$state" > "$main"
    cp "$default" "$new"
    migrate
    grep -qx "oidc_access_policy=$state" "$main" || fail "state $state was not preserved"
    grep -qx 'oidc_console_access=untouched' "$main" || fail 'unrelated section was modified'
    cmp "$old" "$new" || fail 'legacy policy was not preserved'
    migrate
done

# An interrupted migration can retry after the policy was copied.
printf '[modules]\noidc_console_access=1\n' > "$main"
cp "$old" "$new"
migrate
grep -qx 'oidc_access_policy=1' "$main" || fail 'retry did not complete'

printf '[modules]\noidc_console_access=1\n' > "$main"
printf '[access]\ngroup=another-group\nupgrade=1\n' > "$new"
if migrate; then fail 'conflicting policy was overwritten'; fi
grep -qx 'oidc_console_access=1' "$main" || fail 'conflict modified module state'
grep -qx 'group=another-group' "$new" || fail 'conflict modified new policy'

printf '[modules]\noidc_console_access=1\noidc_access_policy=0\n' > "$main"
if migrate; then fail 'conflicting module keys were accepted'; fi
grep -qx 'oidc_console_access=1' "$main" || fail 'conflicting keys modified state'

printf '[modules]\noidc_console_access=1\n' > "$main"
rm "$old"
if migrate; then fail 'missing enabled legacy policy was accepted'; fi
grep -qx 'oidc_console_access=1' "$main" || fail 'missing policy modified state'

# An unmodified disabled main config may have been replaced by dpkg, while the
# separate policy was customized. Migrate it once, without resurrecting it later.
printf '[access]\nupgrade=1\nupgrade_groups=old-admins\n' > "$old"
printf '[modules]\noidc_access_policy=0\n' > "$main"
cp "$default" "$new"
rm "$PVE_MODs_STATE_DIR/oidc-access-policy-migrated"
migrate
cmp "$old" "$new" || fail 'disabled legacy policy was not preserved'
cp "$default" "$new"
migrate
cmp "$default" "$new" || fail 'legacy policy was resurrected on a later upgrade'

echo '[test] OIDC access migration passed'
