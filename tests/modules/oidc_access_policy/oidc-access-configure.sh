#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -r "$WORK"' EXIT
CONFD_DIR="$WORK"
warn() { printf '%s\n' "$*" >&2; }
ask() { local answer; read -r answer; printf '%s\n' "$answer"; }
source "$ROOT/src/modules/oidc_access_policy/oidc_access_policy.configure.sh"

cat > "$OIDC_ACCESS_POLICY_CONF" <<'CONF'
[access]
upgrade=1
upgrade_groups=old-upgrade
shell=1
shell_groups=old-shell
CONF
cp "$OIDC_ACCESS_POLICY_CONF" "$WORK/legacy"
oidc_access_policy_defaults
oidc_access_policy_load_conf
cmp "$OIDC_ACCESS_POLICY_CONF" "$WORK/legacy"

oidc_access_policy_configure <<< $'trusted,other\ntrusted\nn\nn\ny'
oidc_access_policy_write_conf
grep -q '^group=trusted$' "$OIDC_ACCESS_POLICY_CONF"
grep -q '^upgrade=0$' "$OIDC_ACCESS_POLICY_CONF"
grep -q '^shell=0$' "$OIDC_ACCESS_POLICY_CONF"
grep -q '^ups=1$' "$OIDC_ACCESS_POLICY_CONF"
! grep -q '^upgrade_groups=\|^shell_groups=' "$OIDC_ACCESS_POLICY_CONF"
oidc_access_policy_configure <<< ''
[[ -z "$OIDC_ACCESS_POLICY_GROUP" && "$OIDC_ACCESS_POLICY_UPS" == 0 ]]
echo 'OIDC shared access configuration tests passed.'
