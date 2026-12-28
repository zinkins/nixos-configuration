# NixOS runtime testing

## Goal

Test the actual candidate NixOS service modules and locked packages before
merging an update. Avoid copying production settings into test-only modules.
The tests deliberately do not use the home server's disks, secrets, live
VPN configuration, personal data or production auto-update process.

## CI gates

`.github/workflows/nixos-check.yml` runs on PRs to master and pushes to master.
Six isolated KVM scenarios run in four jobs alongside the full NixOS build,
updater tests and flake checks. Byparr and Media/VPN use the same Docker
export and verify the image ID in each guest. The media guest imports it
once and reuses it on restart. Storage and Web share a runner as well.
Each pair requests both test derivations in one Nix build with `--keep-going`.
The guests, networks and disks remain separate. Run both image scenarios
locally with `bash tests/run-byparr-vm.sh both`.

Immich and Generation Upgrade each have their own runner. In the repaired
test generation only, the updater pauses one second between health probes
for the deliberately unhealthy switch. It still makes twelve attempts.
Production keeps the five-second interval.

The required **Validate** job requires successful results from the VM
matrix and the system job, even on lock-only changes. Fail-fast is off.
Every build job has a 120-minute timeout. Guest limits are 15 minutes
for Byparr, 20 for Media/VPN, Storage and Web, and 30 for Immich and
Generation Upgrade. Missing KVM or a registry failure fails validation.

## Telegram alerts for CI failures

After merging `.github/workflows/nixos-telegram.yml` to master, **NixOS
Telegram alerts** listens for completed **Validate NixOS configuration**
runs on PRs and master. Keep the workflow name and file path in sync with
the listener if either changes. Each failed or timed-out attempt sends one
summary with the commit, PR number when available, failed jobs and run link.
Successes and cancellations are silent. Delivery runs independently of the
**Validate** gate and never checks out PR code or downloads artifacts.
This monitors GitHub Actions only. The server updater runs independently.

1. Start a private chat with the monitoring bot and send `/start`.
2. In **Settings → Secrets and variables → Actions**, create two repository
   secrets. Use the bot token from BotFather for `TELEGRAM_BOT_TOKEN` and
   the numeric destination chat ID for `TELEGRAM_CHAT_ID`. For an existing
   monitor, reuse its destination. Never commit these values or print them
   in logs.
3. In **Actions → NixOS Telegram alerts → Run workflow**, select master.
   Confirm the test message arrives. This does not run a NixOS build.
   Check the notification run if delivery fails. A missing secret fails
   the notification job without changing the original validation result.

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

## Fourth scenario: Immich, PostgreSQL, Redis and recovery

`tests/immich.nix` uses the real production Immich, storage preparation,
archive mount, Restic backup and operator modules and both locked Nixpkgs
inputs. The server guest creates a disposable 16 GiB sparse QEMU ZFS disk.
A second guest runs an isolated WebDAV server with synthetic photographs.
The real Mail.ru hostname is mapped to that guest only; no production
credentials or public cloud requests are required.

The test checks:

- fail-closed storage preparation when ZFS is absent or contains an
  existing collection belonging to another user; private media permissions;
- real PostgreSQL and Redis socket connectivity, initial Immich schema
  migrations, all required PostgreSQL extensions, vector/vchord version
  consistency and database collation version consistency;
- real HTTP uploads and thumbnail generation, duplicate detection,
  two normal user accounts plus an admin, private asset access and
  shared album permissions;
- the production read-only rclone mount, external library indexing
  without copying the original into managed storage, and persistence
  after service restart;
- the actual encrypted Restic backup via rclone/WebDAV, PostgreSQL custom
  dump, exclusion of regenerable data while preserving integrity markers,
  cleanup of the staged dump and successful-backup marker;
- local uploads during a WebDAV outage, failure of the backup without
  advancing the success marker, and recovery after WebDAV comes back;
- restore of the actual Restic snapshot, pg_restore into a fresh test
  database, and restart of Immich with restored media and database,
  checking the same users, album and original bytes through the API.

Machine learning and scheduled jobs are disabled in this isolated test
to avoid downloads and races; the backup and archive services are
started explicitly with their production commands. The database starts
fresh, so migrations from a populated older Immich version, PostgreSQL
major-version transitions, concurrent-upload backup consistency,
real Mail.ru behavior, public HTTPS, and ML inference remain outside
this scenario. No production database or data are mutated.

## Fifth scenario: DNS, Caddy and Homepage

`tests/web.nix` imports the production AdGuard Home/dnsmasq, Caddy,
Homepage, family-status, school-diary, family-location and Immich
remote-access/Fail2ban modules. Two isolated guests use the actual LAN
firewall and a synthetic external DNS upstream. Tests check:

- Dynamic dnsmasq records from the default-route interface, UDP/TCP
  DNS through AdGuard, split DNS for local and public names, unknown
  local names not forwarded to the external upstream, filtering, restart,
  and AdGuard admin authentication with disposable credentials.
- Local HTTP virtual host routing, qBittorrent Host/Origin/Referer
  rewrites, and denial of direct LAN access to private backend ports.
- Real Homepage rendering/API and Host allow-list; real diary
  import, origin validation and persistence; the local location
  page and API without 2GIS credentials; status when ZFS is absent.
- Real redsocks and the production iptables redirect rules for the
  weather endpoint, using a local source-bound SOCKS5 fixture and
  HTTPS weather server. Check timestamped rows, source address,
  no direct weather fallback during proxy outage, and recovery.
- Real Caddy TLS routing with a disposable CA, separate public share
  and mobile backend routes, activation marker, blocked public admin
  signup, HSTS, forwarded IP replacement and real Fail2ban login jail.

Only external DNS, online filter lists/services, weather, the VPN exit,
and upstream application responses are substituted. The real media and
Immich applications are covered in the earlier VMs. The TLS certificates
and credentials here are deliberately synthetic; real ACME issuance,
Quad9 DNS-over-TLS, 2GIS data, public share application authorization,
browser rendering of individual widgets and the home router's WAN
forwarding/firewall are not validated by this scenario.

## Sixth scenario: generation upgrade and controlled recovery

`tests/upgrade.nix` imports the production updater and Immich modules and
uses the actual Git, Nix, nixos-rebuild, systemd, PostgreSQL, Redis and Immich
programs. A disposable local SSH Git origin uses the canonical production
remote URL (mapped to the guest's own sshd, with runtime-generated keys).
The fixture flake refers to real NixOS generation derivations prebuilt by
the host and registered in the guest's Nix store database. The launcher
exports the exact .drv reference closure with the host's Nix database
metadata separately from the already-realized runtime output closure;
this avoids pulling in unbuilt outputs of build-time-only dependencies.
The updater
uses real Nix eval/build, dry-activate and switch; no mock commands are
in its PATH. Tests cover activation and recovery rather than recompiling
the system inside QEMU.

The base system uses Immich 3.3.6 from the historical production lock
revision f9a75f41be3a74eab55d3a7679d34ad6cc0da977 (test-only fixed
Nar hash). The candidate uses the current pinned Immich package
(initially 3.4.2). PostgreSQL/Redis use the candidate stable Nixpkgs
packages in all generations. This exercises an actual populated older
schema upgrade, including the passkey table and asset index migrations.

- Verify initial profile, live closure and Git checkout agreement.
- Reject release changes before activation and suppress a failed candidate.
- Defer deployment while a backup is running without interrupting it.
- Switch to the actual candidate, check successful revision, profile,
  closure, previous GC root, PostgreSQL extensions, users, shared album
  and a synthetic original through the real Immich API.
- Upload another synthetic original after migration.
- Inject a failed systemd unit and a separate post-activation health
  failure. Verify the durable recovery latch, preservation of both
  closures and refusal to deploy even when a new commit is available.
- Perform **manual**, compatible-version generation rollback, check
  the migrated database and both originals, reconcile Git explicitly,
  clear the latch and verify that a repaired candidate can deploy.

The production updater intentionally forbids automatic reverse activation
after a failed switch or health check; this protects migrated databases.
The test never switches back to Immich 3.3.6 after migrating its schema,
restores no old database dump, and does not erase post-upgrade uploads.
ZFS, snapshots and Restic recovery already have their own integration
scenarios; this VM uses a disposable persistent bind mount and a running
backup fixture. Other unrelated network and optional service units are
represented by test fixtures; the real DNS, web, media and cloud stacks
remain covered by the preceding scenarios. The real timer's manual service
trigger is used here to avoid races. Cross-release bootloader maintenance,
rebooting through a previous kernel, PostgreSQL major-version migrations,
arbitrary future migration pairs, live data and production hardware are
not covered. There is no registry of hashes of actual family photos.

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

# Immich uses its separately pinned package input; no Docker needed.
nix build --impure --no-link --print-build-logs --expr '
  let flake = builtins.getFlake (toString ./.); production = flake.nixosConfigurations.nixos;
  in import ./tests/immich.nix { inherit (flake) inputs; pkgs = production.pkgs; production = production.config; }'

# DNS / web integration does not require Docker.
nix build --impure --no-link --print-build-logs --expr '
  let flake = builtins.getFlake (toString ./.); production = flake.nixosConfigurations.nixos;
  in import ./tests/web.nix { inherit (flake) inputs; pkgs = production.pkgs; production = production.config; }'

# Real generation switching and recovery with a populated older Immich.
bash tests/run-upgrade.sh
```

Nix must be configured with the `nixos-test` and `kvm` system features.
The runner downloads the OCI image before building the test; the guest
does not pull images or need public Internet access. The archive is
content-addressed in the Nix store and the VM consumes that exact file.
The test is invoked separately from `nix flake check` because its OCI
archive is staged explicitly.

## Scope and future improvements

Keep scenarios small and independent; reuse production modules rather
than copying the full hardware-specific host configuration. A successful
VM test does not guarantee real GPU/firmware, physical ZFS, provider
connectivity or live data migrations. Continue production health checks
and controlled rollback after activation.
