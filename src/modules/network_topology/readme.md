# network_topology

Adds a **Network Topology** view under **System** in the node menu. It shows the node's interfaces, bridges and connected VMs and containers as a diagram.

<p align="center"><img src="images/network-topology.png" alt="Network Topology view in the Proxmox web interface with simulated data"></p>

The screenshot uses simulated data.

## Features

- Shows Linux and OVS interfaces, bonds, VLANs, bridges and their guest connections, including VLAN tags, trunks and firewall status.
- Displays interface and guest status, comments and available IP addresses. Running VMs need the QEMU Guest Agent for IP addresses.
- Hover to highlight connections or double-click a guest to open it.
- Filter by VLAN or guest status, and use **Fit** or zoom controls to adjust the view.
- The toolbar reports pending network changes and guests that cannot be shown.

## Requirements

| Requirement | Purpose |
|-------------|---------|
| `Sys.Audit` | Show the item and read the node's network configuration. |
| `VM.Audit` | Read guest network configuration and container interfaces. |
| `VM.GuestAgent.Audit` | Read VM addresses from the QEMU Guest Agent. |

The view refreshes every 30 seconds. **Reload** bypasses the guest configuration and address caches.

## Configuration

The module has no settings. Enable or disable it with option **[8] Network Topology** in `pve-mods-configure`, or set `network_topology=1` under `[modules]` in `/etc/pve-mods/pve-mods.conf`. It is disabled by default and independent of the other mods. Reload the browser without cache afterwards.
