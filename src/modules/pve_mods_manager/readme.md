# pve_mods_manager

Adds a **PVE-mods** page to the node menu, directly below **Subscription**. It lists every pve-mods module with a short description and its state, and lets you enable, disable and configure them without the `pve-mods-configure` wizard. Each change is applied immediately and restarts the services it needs.

## Features

- One row per module, sorted by name (click a column header to sort differently): name, description, state and an on/off switch. The state is **Active**, **Disabled**, or a warning:
  - **Enabled, but patches are not applied**: for example after a Proxmox VE update replaced the patched files and automatic re-patching is off.
  - **Incompatible with this Proxmox VE version**: a patch no longer fits the updated files. Hover over the state to see which patches do not apply.
  - **Disabled; would not apply to this Proxmox VE version**: the same check for a disabled module, so you know before you try.
- Clicking the switch of a module with a warning offers **Retry** (apply it again), **Disable** or **Cancel**. Retry only starts when its patches fit this Proxmox VE version; otherwise you are told which ones do not and nothing is changed. Enabling or changing a module is checked the same way before anything is installed or restarted.
- **Settings** opens a form built from the module's metadata. Sub-options are greyed out while the option they belong to is off. Values are validated in the browser and again on the node.
- Before anything changes you see what will happen: packages that will be installed and the services that will be restarted. Nothing is installed or restarted without your confirmation.
- A progress window follows the change, shows its log and survives the `pveproxy` restart. When it is done, reload the page (Ctrl+Shift+R) to load the updated interface.
- If a change fails, the previous configuration and patch state are restored and the log says so. Disabling is the exception: a module is always left disabled, even when its patches cannot be reverted (for example because they no longer match). The job then ends with a warning and the log lists what could not be reverted.
- The **PVE-mods manager** row has its own **Settings**: **Re-apply enabled mods after Proxmox VE updates** is the same switch as option 4 of `pve-mods-configure` (`[pve_trigger] enabled` in `/etc/pve-mods/pve-mods.conf`). Changing it only saves the setting; it does not touch any patch or restart a service. Only `root@pam` can change it.

The manager itself is always on while it is installed. To remove it, use option 9 of `pve-mods-configure`.

## Who can change modules

| User | Allowed |
|------|---------|
| `root@pam` | Everything. |
| Members of a group that is enabled in `oidc_console_access` (Upgrade or Shell groups), with `Sys.Modify` on the node | Every module except `oidc_console_access` and this manager. |
| Anyone with `Sys.Audit` | Read-only view. |

Enabling a module patches Proxmox files and can install packages, which is root-level. Members of the `oidc_console_access` groups already have root access through the Upgrade console or the root Shell, so they may use this page as well. They cannot change `oidc_console_access` itself, so nobody can grant root-equivalent access to further groups from the web interface. The check is made on the node for every request, not only in the interface.

## How it works

- Module list, descriptions and settings come from `/usr/lib/pve-mods/meta/<mod>.json`, one file per module. Settings are the same INI files that `pve-mods-configure` uses (`/etc/pve-mods/pve-mods.conf` and `conf.d/<mod>.conf`), edited in place so comments and unknown keys are kept.
- A change starts a job in its own systemd unit (`pve-mods-job-<id>`), because applying patches restarts `pveproxy` and `pvedaemon`. The job installs packages first (nothing is changed if that fails), writes the configuration, then runs the existing `revert-patches.sh` and `apply-patches.sh`. A settings change on an enabled module reverts and re-applies it, so patches that depend on a setting follow it, with one restart for the whole change.
- Only one job runs at a time. Logs are kept in `/var/lib/pve-mods/jobs/<id>/log`; the last 20 jobs are kept.
- REST endpoints on the node: `GET pve-mods`, `POST pve-mods-apply` (supports `dry-run` and `retry`) and `GET pve-mods-job`. `pvedaemon` is restarted when this module's API patch is applied or reverted.

## Limits

- The page manages the node it is opened on. In a cluster, open it on each node: `/etc/pve-mods` is local to a node.
- Hardware is mostly not probed. Turning on temperatures is refused when `sensors` finds no sensors (load the drivers with `sensors-detect` first), as the wizard does. Other features are not checked: you can enable Intel GPU monitoring on a node without an Intel GPU, and the mod then shows no data. The NVIDIA driver is not installed from the page. `pve-mods-configure` still detects GPUs and UPS devices and is the more careful way to enable `node_info` features.
- The developer-only `[debug]` settings of `node_info` are not shown.

## Adding a module to the page

Put `<mod>.meta.json` next to `<mod>.conf` in the module directory. `build/gen-rules.sh` installs it to `/usr/lib/pve-mods/meta/<mod>.json`.

```json
{
  "id": "my_mod",
  "title": "My module",
  "description": "One or two sentences.",
  "restarts": ["pveproxy"],
  "notes": "Shown in the confirmation and settings dialogs.",
  "requires": { "packages": ["some-package"] },
  "settings": [
    { "key": "section.key", "type": "boolean", "label": "Do the thing", "default": 0, "group": "General",
      "requires_packages": ["other-package"], "depends": "section.parent_key" }
  ]
}
```

- `type` is `boolean` (0/1), `integer` (`min`, `max`), `enum` (`values`) or `string` (`pattern`, `max_length`). `key` is `section.key` in the module's `conf.d` file.
- `requires.packages` are installed when the module is enabled. `requires_packages` on a setting are installed only while that setting is on (and the setting it `depends` on is on).
- `root_only` limits changes to `root@pam`. `locked` makes a module permanent. `enabled_from` lists settings of which at least one must be on for the module to be enabled (used by `oidc_console_access`). A setting with `derived` and `from` is set to 1 when the `from` setting is not empty. `constraints` can require one value to be at most another. `hooks` run a named post-save action (`dmi-cache`) while a setting has a given value.
- Package names, setting keys and values are validated before anything is written; nothing from the browser is passed to a shell.
- A setting with `"file": "main"` is stored in `/etc/pve-mods/pve-mods.conf` instead of the module's own file. A `locked` module can still have settings; only its switch is fixed.

## Configuration

The module has no settings. Enable it with option **[9] PVE-mods manager** in `pve-mods-configure`, or set `pve_mods_manager=1` under `[modules]` in `/etc/pve-mods/pve-mods.conf` and run `/usr/lib/pve-mods/apply-patches.sh pve_mods_manager`. It is disabled by default. Reload the browser without cache afterwards.

## Tests

Run `bash build/test/pve-mods-manager.sh` from the repository root. It covers the patches (apply, reverse, and together with the other mods in either order), the Perl manager and API, the job runner with rollback, an end-to-end run with the real apply/revert scripts against a temporary root, service restarts, the web interface logic, module metadata and the configurator option.
