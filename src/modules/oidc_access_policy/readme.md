# OIDC Access Policy

Allows members of a trusted Proxmox group to use selected root-equivalent
features: the node Upgrade console, passwordless root Shell, and UPS management.
Each feature is enabled independently.

## Table of contents

- [Security](#security)
- [Configuration](#configuration)
- [OIDC group synchronization](#oidc-group-synchronization)
- [Required Proxmox permissions](#required-proxmox-permissions)

| Feature | UI location | Setting |
|---|---|---|
| Upgrade console (`pveupgrade --shell`) | Node → Updates → **Upgrade** | `upgrade` |
| Passwordless root shell | Node → **Shell** | `shell` |
| UPS management | Node → UPS → **Configuration** | `ups` |

All enabled features use the same `group`. Console users also need
`Sys.Console`, and UPS managers need `Sys.Modify`, on `/nodes/<node>`.
UPS status viewing separately requires `Sys.Audit`.

<p align="center"><img src="images/oidc-upgrade.png" alt="Node Updates tab with the Upgrade console button"></p>

<p align="center"><img src="images/oidc-shell.png" alt="Node Shell tab with a passwordless root shell"></p>

## Security

- All three features grant root-equivalent access. The Upgrade console can open
  a root shell; the Shell tab provides one directly. UPS management exposes
  NUT credentials and permits configuration of commands run by NUT.
- Only include users you trust with full control of the node, and keep the
  group narrowly scoped.
- The checks apply only to enabled, non-expired Proxmox users who belong to a
  configured group. API tokens do not qualify. Other shell commands retain
  Proxmox's normal `root@pam` restriction.
- Disabling a feature or the module denies new delegated requests immediately.
  Running tasks are not cancelled. A console patch may remain installed until
  patches are reapplied.

## Configuration

Use `pve-mods-configure` on each node to enter the trusted Proxmox group and
choose which features to enable. An empty group disables delegated access.
UPS management can be enabled without enabling either console feature; the UPS
mod must also be enabled.

The script stores the settings in
`/etc/pve-mods/conf.d/oidc_access_policy.conf`, using this format:

```ini
[access]
group=pve-admins-authentik
upgrade=1
shell=0
ups=1
```

The `upgrade`, `shell` and `ups` flags are checked on each request. The console
flags also control their patches. `group` contains one Proxmox group name.
Existing configurations using separate `upgrade_groups` and
`shell_groups` retain their console behavior until reconfigured; they do not
grant UPS access. Reconfiguration requires explicitly selecting the shared
group and features; the old lists are not merged.

On package upgrade, the former `oidc_console_access` module state and policy
are migrated to `oidc_access_policy`. The old policy file is retained. If both
module keys exist or the new policy differs from both the old policy and the
packaged default, migration stops and reports the conflict instead of
overwriting settings. After resolving the conflict, rerun
`/usr/lib/pve-mods/migrate-oidc-access.sh`, then
`/usr/lib/pve-mods/apply-patches.sh` as root.

An OIDC-synced group name includes the realm suffix. For example, provider
group `pve-admins` synced through realm `authentik` becomes
`pve-admins-authentik`. Use that full Proxmox group name in the configuration.

## OIDC group synchronization

The OIDC realm must receive the user's group names in a groups claim and sync
them into Proxmox. For example, configure the realm to use the `groups` claim
and create Proxmox groups on login:

```sh
pveum realm modify <realm> --groups-claim groups --groups-autocreate 1
```

The claim must contain group names as a JSON array of strings. In Authentik,
the default `profile` scope mapping supplies a `groups` claim; other providers
may require a claim or scope mapping.

To overwrite a user's existing Proxmox group memberships on each login, the
realm can also use `--groups-overwrite 1`. This removes memberships assigned
manually, so leave it off if manual and synced memberships should coexist.

If the identity provider does not supply groups, create a Proxmox group and add
the OIDC user manually:

```sh
pveum group add upgraders
pveum user modify <user>@<realm> --groups upgraders
```

Use the corresponding group name in `group`.
Do not use this method with `groups-overwrite` enabled, as the manual
membership will be removed at the next login.

## Required Proxmox permissions

This module lifts selected `root@pam` restrictions; it does not grant Proxmox
ACLs. Give the group the required privileges on each node, for example:

```sh
pveum acl modify /nodes/<node> --groups pve-admins-authentik --roles PVEAdmin
```

Use `/` instead of `/nodes/<node>` to apply the ACL to all nodes. The
`Administrator` and `PVEAdmin` roles include `Sys.Console`, `Sys.Modify`
and `Sys.Audit`. Grant only privileges appropriate for the enabled features.
