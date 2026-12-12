# NixOS runtime testing

## Goal

Test the actual candidate NixOS service modules and locked packages before
merging an update. Avoid copying production settings into test-only modules.
The tests deliberately do not use the home server's disks, secrets, live
VPN configuration, personal data or production auto-update process.

## CI gates

`.github/workflows/nixos-check.yml` runs on PRs to master and pushes to master.
The Byparr NixOS VM integration job runs on a GitHub-hosted Linux runner
with KVM. Its result gates the existing required **Validate** check:
a failed, skipped or cancelled VM job does not count as success.
The Validate job then runs the existing updater tests, flake check and full
system build. No branch protection bypass or deployment is introduced.

The VM job has a 60-minute CI timeout and a 15-minute guest test timeout.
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

## Run locally

From the repository root on x86_64 Linux with Nix flakes, Docker and
access to /dev/kvm:

```bash
bash tests/run-byparr-vm.sh
```

Nix must be configured with the `nixos-test` and `kvm` system features.
The runner downloads the OCI image before building the test; the guest
does not pull images or need public Internet access. The archive is
content-addressed in the Nix store and the VM consumes that exact file.
The test is invoked separately from `nix flake check` because its OCI
archive is staged explicitly.

## Next scenarios (not implemented yet)

1. Media and VPN: real AmneziaWG with synthetic peers and keys, Prowlarr
   API, qBittorrent, failure and local routing tests.
2. Storage and media: temporary virtual disks, ZFS datasets, snapshots,
   Samba and Jellyfin access checks.
3. Immich: real PostgreSQL and Redis, synthetic database and migrations.
4. DNS, reverse proxy and web applications with local fixtures.
5. Upgrade and rollback: boot a prior generation with synthetic state,
   switch to the candidate configuration and verify recovery.

Keep scenarios small and independent; reuse production modules rather
than copying the full hardware-specific host configuration. A successful
VM test does not guarantee real GPU/firmware, physical ZFS, provider
connectivity or live data migrations. Continue production health checks
and controlled rollback after activation.
