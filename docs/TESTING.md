# NixOS runtime testing

## Goal

Test the actual candidate NixOS service modules and locked packages before
merging an update. Avoid copying production settings into test-only modules.
The tests deliberately do not use the home server's disks, secrets, live
VPN configuration, personal data or production auto-update process.

## CI gates

`.github/workflows/nixos-check.yml` runs on PRs to master and pushes to master.
The Byparr and Media/VPN NixOS VM integration jobs run on GitHub-hosted
Linux runners with KVM. Both results gate the existing required **Validate**
check: a failed, skipped or cancelled VM job does not count as success.
The Validate job then runs the existing updater tests, flake check and full
system build. No branch protection bypass or deployment is introduced.

The Byparr job has a 60-minute CI timeout and a 15-minute guest test timeout.
The Media/VPN job allows 120 minutes for the patched Prowlarr build and
20 minutes for the guest test.
It runs even for lock-file updates; a broken registry or unavailable KVM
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

## Run locally

From the repository root on x86_64 Linux with Nix flakes, Docker and
access to /dev/kvm:

```bash
bash tests/run-byparr-vm.sh
bash tests/run-byparr-vm.sh media
```

Nix must be configured with the `nixos-test` and `kvm` system features.
The runner downloads the OCI image before building the test; the guest
does not pull images or need public Internet access. The archive is
content-addressed in the Nix store and the VM consumes that exact file.
The test is invoked separately from `nix flake check` because its OCI
archive is staged explicitly.

## Next scenarios (not implemented yet)

1. Storage and media: temporary virtual disks, ZFS datasets, snapshots,
   Samba and Jellyfin access checks.
2. Immich: real PostgreSQL and Redis, synthetic database and migrations.
3. DNS, reverse proxy and web applications with local fixtures.
4. Upgrade and rollback: boot a prior generation with synthetic state,
   switch to the candidate configuration and verify recovery.

Keep scenarios small and independent; reuse production modules rather
than copying the full hardware-specific host configuration. A successful
VM test does not guarantee real GPU/firmware, physical ZFS, provider
connectivity or live data migrations. Continue production health checks
and controlled rollback after activation.
