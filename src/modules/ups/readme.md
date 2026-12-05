# UPS

Adds a **UPS** item to the Proxmox VE node menu for monitoring and configuring
Network UPS Tools (NUT). Supports one local UPS per node and multiple remote
monitor connections.

## Features

- Displays UPS status, battery charge, runtime, load and power when reported.
  Double-click a UPS to view the supported reported properties.
- Configures NUT files through guided tabs or an Advanced editor.
- Automatically stages valid edits; **Apply staged changes** applies them.
- Shows NUT service status and apply progress in a Proxmox task viewer.

In `standalone` and `netserver` modes, it lists locally served UPS devices using recognized USB drivers with `port=auto` or serial drivers with a `/dev/` port. In `netclient` mode, it queries UPS systems from the live `MONITOR` configuration; this does not verify active monitor sessions. Network and simulated drivers are not listed as local devices. Unreachable devices are shown as **Unavailable**. The `node_info` UPS summary is configured separately.

<p align="center"><img src="images/ups-status.png" alt="UPS status view with simulated readings"></p>

For users allowed to manage UPS, **Overall status** checks required services, UPS reachability
and whether node shutdown is configured. It is a point-in-time indication, not
proof that monitoring or shutdown will work: monitor authentication and
battery health are not checked.

## Requirements

| Requirement | Purpose |
|-------------|---------|
| `nut-client`, `nut-server` | NUT tools, monitoring and server. |
| `nut-scanner` | Optional USB discovery. |
| `Sys.Audit` | View UPS status on the selected node. |
| `root@pam` or delegated access | Manage UPS configuration and services. |

Delegated management requires the OIDC Access Policy mod, its UPS feature and
a trusted group, plus `Sys.Modify` on the selected node. See
[OIDC Access Policy](../oidc_access_policy/readme.md). Managing UPS is
root-equivalent: it exposes credentials and can configure commands run by NUT.

Enable the module on each node with `pve-mods-configure`. It offers to install
missing NUT packages; declining or an installation failure leaves the module
disabled. Installing packages can start NUT services. Enabling, disabling or
reapplying the module requests a reload or restart of `pveproxy` and schedules
a deferred reload or restart of `pvedaemon`. Failures produce a warning.

NUT 2.8.4 is the tested version. If either installed tool is untested or its
version cannot be read, applying requires confirmation. The warning shows the
current versions when available and the tested version. This checks installed
binaries, which may differ from running daemons.

## Getting started

1. Open **Node > UPS > Configuration** as `root@pam` or an authorized user and select the NUT mode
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

Valid guided edits are staged after a short pause; Advanced edits stage when
the editor loses focus. Staging does not change live NUT files. Invalid guided
edits and edits rejected during staging remain unstaged. Advanced edits receive
limited validation, so review their syntax before applying. **Apply staged
changes** applies *all* staged files, not just the current tab. Closing Advanced
returns to Configuration and discards its text draft and all staged changes
after confirmation. A discard task runs only when changes are staged.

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
symbolic links and external-edit conflicts are reported rather than silently
overwritten. The guided forms report syntax they cannot safely handle; Advanced
does not validate all NUT syntax.

## Safety

**Applying changes can interrupt monitoring or cause an immediate node and
guest shutdown.**

If applying fails, changes may be partially applied and are not rolled back.
Review the NUT files and services manually. Applying does not start inactive NUT
services; verify that the required services are running afterward.