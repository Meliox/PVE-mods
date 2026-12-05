#!/usr/bin/env bash
# Downloads upstream Proxmox VE packages and extracts all their files to real
# system paths, so the patch engine can be exercised on a plain CI runner.

set -euo pipefail

SUITE="${PVE_SUITE:-trixie}"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

echo "[fetch] Configuring Proxmox no-subscription repo ($SUITE)..."
sudo wget -q "https://enterprise.proxmox.com/debian/proxmox-archive-keyring-${SUITE}.gpg" \
    -O /usr/share/keyrings/proxmox-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/proxmox-archive-keyring.gpg] http://download.proxmox.com/debian/pve $SUITE pve-no-subscription" \
    | sudo tee /etc/apt/sources.list.d/pve-test.list >/dev/null
sudo apt-get update -qq

echo "[fetch] Downloading pve-manager, proxmox-widget-toolkit, pve-yew-mobile-gui, libjson-perl, libpve-common-perl, libclone-perl, liblinux-inotify2-perl, libcommon-sense-perl, libhttp-message-perl, libstring-shellquote-perl, libencode-locale-perl, libdevel-cycle-perl, liburi-perl, libnet-ip-perl, libtimedate-perl and libfilesys-df-perl..."
cd "$WORKDIR"
apt-get download pve-manager proxmox-widget-toolkit pve-yew-mobile-gui libjson-perl libpve-common-perl libclone-perl liblinux-inotify2-perl libcommon-sense-perl libhttp-message-perl libstring-shellquote-perl libencode-locale-perl libdevel-cycle-perl liburi-perl libnet-ip-perl libtimedate-perl libfilesys-df-perl

echo "[fetch] Downloading PVE::RPCEnvironment and its runtime dependencies..."
# Resolve the full dependency chain, but do not install or start Proxmox services.
sudo apt-get install --download-only --no-install-recommends -y \
    -o Dir::Cache::archives="$WORKDIR" libpve-access-control

echo "[fetch] Extracting to system paths..."
for deb in *.deb; do
    echo "[fetch]  $deb"
    sudo dpkg-deb -x "$deb" /
done

if [[ -n "${PVE_MODS_PACKAGE_DIR:-}" ]]; then
    mkdir -p "$PVE_MODS_PACKAGE_DIR"
    mv -- *.deb "$PVE_MODS_PACKAGE_DIR/"
fi

echo "[fetch] Done."