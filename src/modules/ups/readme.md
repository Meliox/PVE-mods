# UPS

Adds a **UPS** item to the Proxmox VE node menu for monitoring and configuring
Network UPS Tools (NUT). Supports one local UPS per node and multiple remote
monitor connections.

## Features

- Displays UPS status, battery charge, runtime, load and power when reported.
  Double-click a UPS to view all reported properties.
- Configures NUT files through guided tabs or an Advanced editor.
- Automatically stages valid edits; **Apply staged changes** applies them.
- Shows NUT service status and apply progress in a Proxmox task viewer.

The UPS view refreshes every 3 seconds while open. In `standalone` and
`netserver` modes, it lists locally served UPS devices using recognized USB
drivers with `port=auto` or serial drivers with a `/dev/` port. In `netclient`
mode, it lists live `MONITOR` connections. Network and simulated drivers are
not listed as local devices. Unreachable devices are shown as **Unavailable**.
The `node_info` UPS summary is configured separately.

<p align="center"><img src="images/ups-status.png" alt="UPS status view with simulated readings"></p>

For `root@pam`, **Overall status** checks required services, UPS reachability
and whether node shutdown is configured. It is a point-in-time indication, not
proof that monitoring or shutdown will work: monitor authentication and
battery health are not checked.

## Requirements

| Requirement | Purpose |
|-------------|---------|
| `nut-client`, `nut-server` | NUT tools, monitoring and server. |
| `nut-scanner` | Optional USB discovery. |
| `Sys.Audit` | View UPS status on the selected node. |
| `root@pam` and `Sys.Modify` | Configure NUT on the selected node. |

Enable the module on each node with `pve-mods-configure`. It offers to install
missing NUT packages; declining or an installation failure leaves the module
disabled. Installing packages can start NUT services. Enabling, disabling or
reapplying the module restarts `pvedaemon` and `pveproxy`.

NUT 2.8.4 is the tested version. If either installed tool is untested or its
version cannot be read, applying requires confirmation. The warning shows the
current versions when available and the tested version. This checks installed
binaries, which may differ from running daemons.

## Getting started

1. Open **Node > UPS > Configuration** as `root@pam` and select the NUT mode
   on **Common**.
2. In `standalone` or `netserver` mode, enter the device on **UPS device**, or
   use **Scan USB** and select a result. In `netclient` mode, configure the
   remote system on **Monitor**.
3. Configure the matching server user, monitor connection and shutdown
   settings. Creating a local device does not create its user or monitor.
4. Review the settings and select **Apply staged changes**. Verify the task
   output, monitoring and shutdown behavior.

USB scanning probes devices and may affect active devices. Review the driver,
port and identifiers before using a result. Client mode requires network access
to the remote NUT server and matching monitor credentials.

## Configuration

<p align="center"><img src="images/ups-configuration.png" alt="UPS configuration window with simulated status"></p>

The screenshots show simulated data.

Valid edits are staged after a short pause; Advanced edits stage when the editor
loses focus. Staging does not change live NUT files. Invalid edits and staging
errors remain unstaged. **Apply staged changes** applies *all* staged files,
not just the current tab. **Advanced > Discard** removes staged changes.

| Tab | Settings |
|-----|----------|
| **Common** | NUT mode, versions, overall status and services. |
| **UPS device** | Device name, driver, port, identifiers and supported overrides. |
| **Server** and **Monitor** | Server settings, users and monitoring connections. |
| **Shutdown triggers** and **Shutdown timing** | Low-battery thresholds and monitor timing. |
| **Node shutdown** and **UPS shutdown** | Node shutdown command and UPS power-off settings. |
| **UPS polling** and **Notifications** | Driver polling and notification actions. |

The guided device tabs require at most one local UPS section. Existing
configurations with multiple sections are preserved and must be resolved in
Advanced. Renaming a UPS updates matching local monitor systems using no host,
`localhost`, `127.0.0.1` or `[::1]`; other connections must be updated
separately. Changing mode does not configure service dependencies, boot
enablement or network access.

Existing user and monitor passwords are not returned by the guided forms;
leave them blank to retain them. New users and connections require passwords
and an explicit **Add user** or **Add connection**. Server permissions,
including the primary role, can allow forced shutdown; limit network exposure.

**Advanced** edits `nut.conf`, `ups.conf`, `upsd.conf`, `upsd.users`,
`upsmon.conf` and `upssched.conf` under `/etc/nut/`. It displays complete
files, including passwords: use a trusted screen and session. Missing files,
symbolic links, unsupported syntax and external-edit conflicts are reported
rather than silently overwritten.

## Safety and recovery

**Applying changes can interrupt monitoring or cause an immediate node and
guest shutdown.** If the driver target is active, Apply re-enumerates drivers;
it then restarts running NUT server and monitor services. NUT may also start
other services. Files are not replaced as one transaction from NUT's point of
view, and a successful restart does not prove that the shutdown policy works.
Review the power state and configuration before applying or starting/stopping
services. Test shutdown behavior on a disposable node.

Threshold mode ignores the UPS low-battery flag and relies on charge or
runtime readings. Missing or inaccurate readings can prevent or trigger
shutdown. Disabling **Node shutdown enabled** replaces the command with
`/bin/true`, but does not stop NUT's shutdown sequence or guarantee that the
UPS stays on. UPS shutdown settings can affect all connected equipment.

On failure, Apply attempts to restore the original files and services.
Staged files and recovery data may contain passwords and are stored locally
under `/var/lib/pve-mods/ups` with root-only permissions. If recovery fails or
is interrupted, other edits are blocked until recovery succeeds. On the
affected node, an administrator can request recovery and inspect the task:

```sh
pvesh create /nodes/NODE/pve-mods-ups-config --action recover --confirm 1
```

Replace `NODE` with the node name. Recovery may restart NUT services and cause
shutdown; it will not overwrite files changed externally since the operation.

