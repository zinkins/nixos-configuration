# NixOS runtime testing

## Goal

Test the actual candidate NixOS service modules and locked packages before
merging an update. Avoid copying production settings into test-only modules.
The tests deliberately do not use the home server's disks, secrets, live
VPN configuration, personal data or production auto-update process.

## CI gates

`.github/workflows/nixos-check.yml` runs on PRs to master and pushes to master.
The Byparr, Media/VPN and Storage NixOS VM integration jobs run on
GitHub-hosted Linux runners with KVM. All three results gate the required **Validate**
check: a failed, skipped or cancelled VM job does not count as success.
The Validate job then runs the existing updater tests, flake check and full
system build. No branch protection bypass or deployment is introduced.

The Byparr job has a 60-minute CI timeout and a 15-minute guest test timeout.
The Media/VPN job allows 120 minutes for the patched Prowlarr build and
20 minutes for the guest test. The Storage job allows 90 minutes in CI
and 20 minutes in the guest.
These checks run even for lock-file updates; a broken registry or unavailable KVM
is a test failure, not a reason to silently skip validation.

## First scenario: Byparr

- `tests/common.nix`: shared VM defaults, production kernel and stateVersion.
- `tests/byparr.nix`: imports the actual `nix/byparr.nix` module, inherits
  production Podman and CA settings, substitutes a local SOCKS5 endpoint
  and HTTP fixture, and loads the candidate image offline.
- `tests/run-byparr-vm.sh`: prepares the OCI archive from the configured
  production image reference and runs the NixOS test.

The test checks the systemd-managed container, image ID, seccomp rules,
zero capability masks, no-new-privileges, mandatory proxy environment,
read-only NSS distrust profile, rejection of proxy overrides, and
successful browser navigation through the real Byparr API. The fixture
blocks direct origin connections from the application UID. The test fails
on new Firefox sandbox crashes in the kernel journal.

The production image currently uses a version tag, not a manifest digest.
The test logs its resolved image ID and verifies it inside the VM; it
cannot guarantee that a mutable registry tag resolves to the same image
later on the home server. Pinning the manifest digest is a separate
reproducibility improvement.

The separate Docker/NSS test still exercises real certificate rejection.
It is complementary, not a replacement for the NixOS VM test.

## Second scenario: media and VPN

`tests/media.nix` imports the production media, Byparr and AmneziaWG
modules into two isolated NixOS guests. It generates disposable tunnel
keys, a test-only TLS CA and local HTTPS fixtures for Servarr endpoints.
The real Prowlarr, qBittorrent, Jellyfin, Podman, Firefox and AmneziaWG
services are used. Only hardware-specific Jellyfin acceleration, external
endpoints, certificates and data are substituted. The test CA must never
be trusted in production.

The scenarios verify proxy settings and credential preservation across
reconciliation and restart, successful health/definition commands
with fixture requests received from the tunnel source, direct local
provider checks, the externally managed package policy, and fail-closed
IPv4 routing when the tunnel route disappears. ApplicationUpdateCheck
is intentionally not run: application updates are managed by NixOS.
The fixture returns no available update for any incidental CheckHealth
request.
Stopping the tunnel must prevent indexer definition downloads, while qBittorrent
and the host's direct route remain available. Restarting restores the
proxy and Byparr.

This checks the controlled tunnel topology, not the live external VPN
provider, Cloudflare challenges, or all possible IPv6/DNS paths.

## Third scenario: storage and SMB

`tests/storage.nix` uses two isolated guests. The storage guest imports
the real ZFS/Sanoid, Samba, media and Homepage modules and the production
kernel/ZFS package. It creates a new mirror named `myraid1` on two blank
2 GiB QEMU disk images. No physical devices, host data, live credentials
or production hardware module are imported.

The test covers the dataset hierarchy and property inheritance, the
real Sanoid unit (automatic snapshots of NAS/Photos but not films or
archive), single-file snapshot recovery verified by SHA-256, and clean
export followed by automatic import after reboot. It exercises SMB from
another guest with disposable credentials, rejects unauthorized users,
guest access and an out-of-LAN source, and verifies read/write/rename/delete,
the setgid media group, and qBittorrent write access and Jellyfin read access under their real
service accounts. Both media services actually start and their
local APIs are checked; a live torrent transfer, Jellyfin library scan
and GPU transcoding are not part of this test.

The real `family-status` endpoint is checked against ZFS snapshot counts
and space from the actual pool, plus ARC and missing-pool reporting.
Only a smaller VM ARC limit, initial blank-disk provisioning, software
media acceleration, and disabling unrelated external services are test
overrides. The Sanoid timer is not allowed to race explicit test steps;
the actual snapshot unit and production dataset policy are exercised.

## Run locally

From the repository root on x86_64 Linux with Nix flakes, Docker and
access to /dev/kvm:

```bash
bash tests/run-byparr-vm.sh
bash tests/run-byparr-vm.sh media

# Storage does not require the OCI image or Docker.
nix build --impure --no-link --print-build-logs --expr '
  let production = (builtins.getFlake (toString ./.)).nixosConfigurations.nixos;
  in import ./tests/storage.nix { pkgs = production.pkgs; production = production.config; }'
```

Nix must be configured with the `nixos-test` and `kvm` system features.
The runner downloads the OCI image before building the test; the guest
does not pull images or need public Internet access. The archive is
content-addressed in the Nix store and the VM consumes that exact file.
The test is invoked separately from `nix flake check` because its OCI
archive is staged explicitly.

## Next scenarios (not implemented yet)

1. Immich: real PostgreSQL and Redis, synthetic database and migrations.
2. DNS, reverse proxy and web applications with local fixtures.
3. Upgrade and rollback: boot a prior generation with synthetic state,
   switch to the candidate configuration and verify recovery.

Keep scenarios small and independent; reuse production modules rather
than copying the full hardware-specific host configuration. A successful
VM test does not guarantee real GPU/firmware, physical ZFS, provider
connectivity or live data migrations. Continue production health checks
and controlled rollback after activation.
