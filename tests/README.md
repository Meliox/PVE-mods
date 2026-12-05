# Tests

## Layout

- `modules/<mod>/` contains tests for one mod and its fixtures. Add new mod-specific fixtures alongside those tests.
- `integration/` contains shared patching, configuration and package-upgrade tests, plus Proxmox test helpers.
- `build/` contains tests for build and repository tooling.

Tests that exercise multiple modules may call tests in another module's directory. Keep shared fixtures with the integration tests if they are needed across modules.

## Running tests

Run tests from the repository root. Shell runners group related tests; individual Perl and JavaScript tests can be run with `prove` and `node --test`. See the runners and [CI workflow](../.github/workflows/validate-mods.yml) for commands.

Tests generally require Bash, Perl and/or Node.js. Some also require Proxmox files, Perl modules or root privileges; see the relevant runner for details. Mod runners that need upstream files use the installed Proxmox files by default and patch temporary copies.

**Use a disposable environment** for `tests/integration/test-patches.sh` and `tests/integration/fetch-proxmox-files.sh`: they modify system configuration or files.

## CI

The `make-test-build` pull request label runs the release build and `validate-mods` workflow, including selected mod, build-tool and integration tests. The daily mods test checks each mod's patches and syntax against current Proxmox packages. The APT repository test workflow runs when relevant files change, and the publishing workflow also runs the test.
