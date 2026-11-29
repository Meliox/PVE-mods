# UPS

Adds a **UPS** item to the node menu. Every 3 seconds while the panel is open,
it queries the selected node's local NUT server, or the live `MONITOR` entries
in `netclient` mode. Local queries first try loopback, then locally assigned
addresses with an active NUT-port listener. Double-click a UPS to see its
reported properties. Runtime is shown as hours, minutes and seconds; power
readings are shown when the UPS provides them. Status requires `Sys.Audit` on
the node and runs in the privileged daemon to read monitor addresses; it does
not return monitor credentials.

Enable **UPS** with `pve-mods-configure`. If `nut-client` or `nut-server` is
missing, the configurator offers to install the missing packages; declining
or an installation failure leaves the mod disabled. Package installation can
start NUT services according to the host's package and service settings.
Install and enable the module on every node where it will be used. Enabling,
disabling or reapplying the module restarts `pvedaemon` and `pveproxy`.

In standalone and server modes, only devices served locally by recognized USB drivers using `port=auto`, or
recognized serial drivers using a `/dev/` port, are shown. Remote NUT clients,
network UPS drivers and simulated UPS drivers are excluded in those modes.
In client mode, the list instead shows the UPS systems configured in live
`upsmon.conf`; configure remote connections on **Monitor**, and apply the staged
changes before they appear. Client mode needs network access to the remote NUT
server and matching monitor credentials. Devices without a
verifiable connection type are skipped with a warning. A configured local USB or
serial UPS, or client monitor, that cannot be queried remains visible as
**Unavailable**, without stale readings. If the status request itself fails,
previously displayed names remain visible as unavailable until the next successful
refresh. A physically connected UPS must first be configured. After listing devices,
collection starts no further queries after 15 seconds and reports any devices
not queried; an individual query may take up to 5 seconds. The existing
`node_info` UPS summary remains independent and retains its own configuration.
For `root@pam`, the UPS list shows the node's overall status in a column,
refreshing it every 30 seconds. The same node-wide status appears for each UPS;
hover over it for warnings. These checks use protected configuration APIs and
are not shown to other users.

## NUT configuration

The **Configuration** button is available only to `root@pam`. Its protected
API also requires `Sys.Modify` on the selected node and runs on that node.
The node API patch loads the UPS route definitions from
[`files/UpsAPI.pm`](files/UpsAPI.pm).
The interface manages these existing files under `/etc/nut/`: `nut.conf`, `ups.conf`,
`upsd.conf`, `upsd.users`, `upsmon.conf` and `upssched.conf`. Missing files and
symbolic links are reported rather than created or followed.

### Common settings

The **Common** tab shows the NUT mode.
It also shows the installed `upsc` client and `upsd` server versions; a failed
version query is reported without blocking configuration edits. The versions
and service-dependency reminder appear above the mode selector.
Mode can be staged without a local UPS. Client mode disables local server,
driver threshold, UPS shutdown and polling tabs; `none` disables the settings
tabs. Changing mode does not configure systemd dependencies, boot enablement or
network access. Manage those separately according to the host's NUT packaging.
Applying still re-enumerates active drivers and restarts running NUT services as
described below.
In standalone and server modes, **Server > Manage users** creates and edits NUT
server accounts. Assign a monitoring role and, only when needed, SET, FSD or
specific instant-command permissions. These permissions can shut down nodes or
change UPS power; the primary monitoring role also permits forced shutdown.
Existing passwords are not returned; leave the password blank
to retain one. New users require a password. User changes are staged, and their
credentials must match each monitoring connection. Limit network exposure to
trusted clients. In client mode, manage accounts on the remote NUT server.
The **UPS device** tab edits the UPS name, driver and port; if there are multiple
devices, choose one there. Renaming also updates matching local monitor systems
without a hostname or using `localhost`, `127.0.0.1` or `[::1]`. Connections using other addresses,
including on other nodes, must be updated separately.
Valid edits are staged automatically after a short pause:
**Apply staged changes** applies every staged file after confirmation, not
just the settings visible in the form. It can interrupt monitoring or cause
an immediate shutdown. Advanced configuration can discard staged changes.
The basic form refuses ambiguous or unsupported syntax rather than overwriting
it. Advanced configuration is also available from this window.

In standalone and server modes, **UPS device > Add UPS** stages a new named
device, either entered manually or populated from an explicit USB scan using
`nut-scanner -U`. **UPS device > Scan USB** asks for confirmation before
scanning. For an existing UPS, select a discovery and use it to fill the
driver, port and device identification fields, which are staged automatically.
The scan
dialog remains open for review. If no UPS exists, it opens the new-device
workflow. A single discovery is selected automatically; when several are found, select one.
Scanning probes USB devices and may affect active devices;
it does not configure or start a driver. Review the discovered driver, port
and identifiers before staging. USB IDs and serials are driver-specific
regular expressions; use a unique serial to distinguish identical devices.
The **UPS device** tab edits the selected UPS's description, USB identifiers,
`pollonly`, APC-related battery-delay and calibration flags, and battery
manufacture-date override. Driver support varies. The **Shutdown triggers**
tab separately controls the charge and runtime overrides and `ignorelb`.
Other `override.*` directives can be edited in the multiline box, one
directive per line; the three separately exposed battery overrides must be
edited in their dedicated fields. Unsupported or duplicate syntax is reported.
Changes to calibration or low-battery detection can delay or trigger shutdown.
Creating a device does not create its server user or monitor connection;
configure those separately. Nothing is applied until **Apply staged changes**.

The **Server**, **Shutdown timing**, **Notifications** and **UPS polling**
tabs expose server listeners, `MAXAGE` and `MAXCONN`; monitor timing and shutdown
values; notification actions; and polling options for the UPS selected on
**UPS device**. Wait for automatic staging before switching tabs. Invalid edits
and staging errors remain unstaged; correct the fields or edit them again to
retry. A blank field removes that
directive so NUT uses its default.
Listeners use one address and optional port per line. Notification actions use
one event and action list per line, such as `ONBATT SYSLOG+WALL`; `EXEC`
requires a separately configured `NOTIFYCMD` and does not configure email.
Driver support for `pollinterval` and `pollfreq` varies. Unsupported syntax,
duplicate scalar directives and changes to directives with inline comments
require Advanced; unrelated settings and comments are preserved.

The **Shutdown triggers** tab edits `ignorelb`, `override.battery.charge.low`
and `override.battery.runtime.low` for the UPS selected on **UPS device**.
It does not change the UPS's stored thresholds. The default source is the
UPS low-battery signal; select threshold mode explicitly to enable `ignorelb`.
In threshold mode NUT ignores the UPS low-battery flag and reports low battery
if charge **or** runtime is below the corresponding threshold. Blank override
fields use UPS-reported threshold values when available. This requires a
compatible driver and reliable battery charge or runtime readings; missing or
inaccurate readings can prevent shutdown or cause an immediate shutdown.
Threshold mode must not be used without verifying those readings. NUT monitor
configuration and service state also determine whether the node shuts down.
The UPS may still switch itself off independently. Changing these settings
is staged and only takes effect when the staged files are applied; applying
can restart the driver and monitor.

The **Node shutdown** tab exposes `SHUTDOWNCMD` and `POWERDOWNFLAG` in
`upsmon.conf`. The command runs as root when NUT initiates shutdown. The flag
is used by late-shutdown integration; its presence alone does not guarantee
that the UPS will power off. Monitor role and system shutdown integration also
matter. Unchecking **Node shutdown enabled** and applying the change substitutes
`/bin/true` and preserves the original directive in a marked comment so it can
be restored. This disables protection for the node, not NUT's shutdown sequence:
other hosts may receive FSD, a power-down flag may be created, monitoring may
exit, and the UPS may cut power. It is not a complete dry run. Verify the
restored command before applying. **UPS shutdown** exposes the selected UPS's `sdorder`, `sdcommands`,
`offdelay` and `ondelay` in `ups.conf`. A shutdown order of `-1` excludes the
UPS from `upsdrvctl shutdown`. The delays and commands are driver- and
device-dependent; `-1` can have special effects. Turning off the UPS can
affect all connected equipment. Blank fields remove the corresponding
directive. Unsupported syntax or inline comments on edited directives require
Advanced. Review changes carefully before staging and applying them.

The **Monitor** tab shows configured `MONITOR` systems, power values,
usernames and roles, without retrieving their passwords. Select an existing
connection or enter a new system. Leave the password blank to preserve an
existing password; a new connection requires one and an explicit **Add
connection**. New server users also require an explicit **Add user**.
Existing password changes are staged when the field loses focus. The matching server account
must be configured separately using **Server > Manage users**, and the
two passwords must agree. Removing or renaming connections requires Advanced.

The **Common** tab shows whether the NUT target, driver target, server and
monitor are running, together with their systemd state and boot enablement.
Its overall status checks the services required by the on-disk mode, whether
an UPS reports a status, and whether a node shutdown command is configured.
Green checks indicate successful checks, red crosses indicate failed checks,
and yellow warnings indicate unknown results.
It is a point-in-time check, not proof that monitoring or shutdown will work;
monitor authentication and battery health are not checked.
Staged mode or monitor configuration makes the corresponding check unknown.
Use the controls beside the service selector to refresh status after external
changes or start and stop a service. Confirmed start/stop actions run as tasks; they do
not change boot enablement or unmask services. Dependencies may start or stop
other units. Stage any unsaved common edits first; staged changes must then be
applied or discarded before a service action. Stopping the
server or drivers can make a monitored UPS appear dead, and starting or
stopping services can cause an immediate node and guest shutdown. Inspect the
power state and NUT configuration before acting.

Previously guided installations retain their configuration and service state.
If the monitor was masked, NUT will not shut down the node on low battery;
changing that state requires separate system administration.

### Advanced configuration and recovery

Select a file in **Advanced** and edit it. Since the complete file can contain
passwords, its edits stage automatically when the editor loses focus. Staging never
changes live NUT configuration. The editor shows the
complete selected file, including comments, passwords and other secrets.
Use it only on a trusted screen and session. Files outside the six listed above
are not managed by this interface.

Use **Server > Manage users** for server accounts and **Monitor** for
connections. The Advanced editor shows existing passwords. Unsupported syntax
is left untouched and reported. Other directives can be added in the editor.
External edits cause a conflict rather than being overwritten.

**Apply staged changes** in the main or Advanced configuration window applies
all staged files after confirmation, with rollback on
failure. File replacement is not isolated from NUT or other processes: NUT
file watchers may react before every file is written. If `nut-driver.target`
is active, the module re-enumerates drivers using the active enumerator mode,
then tries to restart running `nut-server` and `nut-monitor` services. The NUT
enumerator itself may start newly configured drivers or a failed data server;
the exact behavior depends on the installed NUT version and configuration.
Restarting monitoring can cause an immediate shutdown if NUT judges
the power supply insufficient: review the configuration and power state before
applying. Changes to `MODE` may require manually starting or stopping services.
The operation runs as a Proxmox task.

The module checks `MODE`, basic UPS sections and file conflicts, but NUT does
not provide a complete offline validation for all these files. A successful
service restart is not proof that the shutdown policy is correct. Test changes
on a disposable node and confirm NUT monitoring and shutdown behavior manually.
Files with extended attributes or ACLs are refused to avoid losing metadata.
Normal owner, group and mode are preserved.

Staged files and recovery data can contain passwords and are stored locally
under `/var/lib/pve-mods/ups` with root-only permissions. On a failed apply the
module attempts to restore all original files and restart the services. If
recovery fails or the process is interrupted, other edits remain blocked until
recovery succeeds. On the affected node, an administrator can restore the
journal with `pvesh create /nodes/NODE/pve-mods-ups-config --action recover --confirm 1`,
replacing `NODE` with the node name. Check the returned task for
the result. Recovery may restart running NUT services and cause an immediate
shutdown; inspect the power state before running it.
Recovery will not overwrite a file changed externally since the operation.
Purging the package retains `/var/lib/pve-mods` if recovery data exists.

Run isolated tests from the project root:

```sh
bash build/test/ups.sh
```
