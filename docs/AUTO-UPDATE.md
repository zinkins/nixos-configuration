# Automatic NixOS configuration updates

The server watches the `master` branch of:

```text
https://github.com/zinkins/nixos-configuration
```

The local checkout is expected at:

```text
/etc/nixos
```

## How it works

`nixos-config-sync.timer` starts the updater roughly every 15 minutes (and shortly after boot).

The root-owned updater validates a clean checkout, branch, origin and fast-forward history. Before accepting a new revision it verifies that the local checkout evaluates to the running system. On first adoption/manual reconciliation or a changed running system path it also verifies an unchanged HEAD and runs the critical health checks before recording success.

1. Records a persistent recovery marker before changing HEAD.
2. Refuses a different NixOS release (including downgrades) before any build or activation.
3. Builds the candidate, retries a failed build once, then dry-activates it.
4. Only after preflight succeeds, records activation intent and runs `switch`.
5. Verifies the active system path, core service states, local DNS and the local Immich API before recording success.

Preflight build/dry-activation failures restore the old Git checkout only, and leave the running system untouched. **Once switch begins, neither the Git checkout nor the running system is automatically rolled back.** Applications can migrate durable data before a later service fails. A failed/interrupted switch, failed health check, release change, interrupted preflight or inconsistent checkout leaves a persistent marker at `/var/lib/nixos-config-sync/blocked`. Timer checks do not attempt deployment until an administrator resolves the failure. No automatic reboot is performed.

The critical health checks cover SSH, DNS, PostgreSQL, Redis, Immich API, VPN services, Caddy, Jellyfin, qBittorrent and Samba. They are bounded retries, not end-to-end tests of every application or external VPN endpoint. Mail.ru archive availability is intentionally excluded. The archive supervisor retries DNS/WebDAV without making cloud availability an activation dependency. A failed independent backup or any other nonzero switch result is still reported and blocks further deployments; do not silently treat an ambiguous switch status as success.

## Recovery and release upgrades

Inspect the marker and journal before doing anything else:

```bash
sudo cat /var/lib/nixos-config-sync/blocked
sudo journalctl -u nixos-config-sync.service -n 150 --no-pager
systemctl --failed
```

For a release change, stop the timer and ensure the service is idle. Verify recoverable database and application-state backups, keep the previous generation and matching private VPN profile, check ZFS, free disk space, and console access. Fetch and fast-forward to the reviewed target commit; run a full build and inspect dry activation. Use `sudo nixos-rebuild boot --flake /etc/nixos#nixos` to prepare a new boot generation instead of hot-switching across releases. Confirm the new loader default and arrange a controlled reboot; preserve the old generation, but never assume booting it will downgrade migrated data. Check SSH, ZFS, DNS, VPN, databases, Immich and other services. Do not upgrade ZFS pool features during the migration.

After a failed activation, determine which state and application versions are on disk before deciding on forward recovery or restoring a coordinated backup. Do not just run switch --rollback. Keep the candidate checkout for diagnosis. Before unblocking, ensure the checkout, running system and system profile match and critical services work; inspect failed units and logs. A preflight-only failure can be retried after correcting its cause. Only then remove the marker and resume:

```bash
sudo rm /var/lib/nixos-config-sync/blocked
sudo systemctl reset-failed nixos-config-sync.service
sudo systemctl start nixos-config-sync.service
sudo systemctl start nixos-config-sync.timer
```

If units were masked via kernel boot parameters, they cannot be resumed normally until a reboot into the verified normal entry. Never remove the marker merely to silence an error. When installing this safety change itself from the older updater, keep the old updater stopped/masked, build the reviewed revision manually, and activate it under supervision (or prepare a boot generation and boot it). Do not use the older updater to install its replacement: it would still execute the old rollback policy if activation fails. Confirm the boot entry and system profile before resuming the timer.

## Automatic Codex and Herdr updates

`.github/workflows/codex-update.yml` (the **Update Codex and Herdr** GitHub
Actions workflow) runs daily at **03:23 UTC**, or manually via
**Actions → Update Codex and Herdr → Run workflow**.

1. Updates **only** the `codex-nixpkgs` and `herdr-nix` flake inputs and
   Herdr's transitive flake dependencies; protects the stable host `nixpkgs`.
2. If `flake.lock` changes, runs `nix flake check --show-trace` and builds the
   **complete NixOS system** before publishing any PR.
3. Creates/updates one PR (`automation/update-codex-herdr`) using a dedicated
   GitHub token, which causes the normal `pull_request` **Validate** check to run.
4. Enables GitHub-native **auto-merge** for that PR with a locked head SHA.
   GitHub merges only when the required **Validate** check passes.
5. Once the PR is merged, `nixos-config-sync.timer` on the server pulls master,
   builds the full system, dry-activates and switches it (approximately every 15
   minutes). A failed preflight restores Git and blocks further attempts; a failed activation retains the candidate and blocks further attempts without rollback.

When a PR changes `nix/codex-package.nix`, the required **Validate** job also
updates `codex-nixpkgs` in its temporary CI checkout and builds the complete
system with that candidate. This detects package-recipe regressions even when
the PR still pins an older Codex version; the CI check does not commit the lock
file or deploy anything.

A failed flake check, system build or required PR check **blocks deployment**.
A failed PR remains for diagnosis. The updater does not alter network/VPN
settings, upgrade the stable Nixpkgs input, force-push master, or bypass rulesets.

Pi (`pi-coding-agent`) uses the same `codex-nixpkgs` input and is updated and built by this existing daily workflow; it needs no separate lock input or npm updater.
Updates follow Codex and Pi availability in `nixos-unstable` and Herdr availability
in `herdrdev/herdr-nix`: either may lag behind its upstream application release.
A new input revision does not always imply a different package version. An
already-running Codex, Pi or Herdr process may need restarting to use the upgraded
binary. Herdr's separate daily detection-manifest refresh is configured in
[`HERDR.md`](HERDR.md); it is not the application version updater.

## Immich release updates

`.github/workflows/immich-update.yml` (**Update Immich**) runs every Sunday
at **04:41 UTC** and supports manual execution under **Actions → Update Immich
→ Run workflow**.

1. Evaluates the currently pinned Immich package version.
2. Updates **only** `immich-nixpkgs` in `flake.lock`; refuses changes to other
   pinned sources. If the Immich application version is unchanged, the updater
   leaves the lock alone to avoid weekly dependency churn.
3. Rejects downgrades and unexpected version formats. Classifies version
   updates as patch (same major/minor), minor, or major.
4. Runs `nix flake check` and builds the full NixOS system before creating
   a PR against `master` on `automation/update-immich`. The normal required
   **Validate** check must then pass as well.
5. **Default: manual merge for every Immich update.** A patch release can
   optionally auto-merge after required checks if repository Actions variable
   `IMMICH_AUTO_MERGE_PATCH` is set to `true`. Minor/major updates **never**
   auto-merge. Deployment follows the existing 15-minute Git sync timer only
   after a PR merges.

The workflow uses the existing `AUTO_UPDATE_TOKEN` secret, with the same
permissions described below. If it is missing, the workflow fails closed.
The automated patch option is intentionally **off by default** because
Immich updates can change the PostgreSQL schema, including patch updates.
A successful system build, automatic Git revert, or NixOS rollback does **not**
roll back an application database migration. Before opting in, configure,
verify and periodically restore-test an independent backup of both the Immich
database and `/myraid1/nas/Photos`. The optional Mail.ru Cloud backup service
and its first-run requirements are documented in
[`IMMICH-MAILRU-BACKUP.md`](IMMICH-MAILRU-BACKUP.md); deploying the module
alone does not mean a working backup exists.

To opt in **only after verified backups exist**, go to GitHub repository
**Settings → Secrets and variables → Actions → Variables → New repository
variable**, set name `IMMICH_AUTO_MERGE_PATCH`, value `true`. Set it to
`false` or delete it to disable automatic patch merges. This option never
silently enables automatic minor or major upgrades.

This updates Immich **when it reaches the pinned `nixos-unstable` packaging
channel**. It does not pull releases directly from GitHub, force unsafe
version overrides, or upgrade the stable host package set.

### One-time GitHub authorization (required)

GitHub currently requires a successful `Validate` check **from GitHub
Actions** on any PR targeting master. PRs created using a workflow's default
`GITHUB_TOKEN` do not trigger an unattended regular `pull_request` check;
a manually dispatched workflow check does not satisfy this particular
required-check rule. The automation therefore needs a one-time repository
Actions secret named **`AUTO_UPDATE_TOKEN`**.

1. Create a **fine-grained GitHub personal access token** limited to the
   `zinkins/nixos-configuration` repository, with
   **Contents: Read and write** and **Pull requests: Read and write**.
   Choose an appropriate expiration and rotate before it expires.
2. Go to repository **Settings → Secrets and variables → Actions →
   New repository secret**, name it `AUTO_UPDATE_TOKEN` and paste the
   token **there**, not in Git, PR comments or chat.
3. Verify that **Settings → Actions → General → Workflow permissions →
   Allow GitHub Actions to create and approve pull requests** is enabled.
   Repository **Settings → General → Pull Requests → Allow auto-merge**
   must also be enabled (the workflow never bypasses branch protection).
4. Trigger **Update Codex and Herdr** once in GitHub Actions and verify that
   any generated PR receives a normal `Validate` check and auto-merges
   only after it succeeds.

If the secret is absent or expired, the workflow fails early without opening
a PR or altering master. This is intentional: no protection bypass and no
fallback to manual-approval bot PRs. If there is no changed input revision,
no PR is needed.

For an automatically merged update with runtime issues, inspect the system journal and recovery marker. A corrective PR may be appropriate, but do not revert a version that has migrated persistent data without checking compatibility or restoring a coordinated backup.

## First activation

Because the updater itself is part of the NixOS configuration, install this revision once manually. For recovery from a release migration, use the controlled boot procedure above instead of invoking the old updater:

```bash
sudo git config --global --add safe.directory /etc/nixos
sudo git -c safe.directory=/etc/nixos -C /etc/nixos pull --ff-only origin master
sudo nixos-rebuild switch --flake /etc/nixos#nixos
```

After that the timer handles later changes automatically.

If an older updater has already failed with `repository path '/etc/nixos' is not owned by current user`, bootstrap this setting once in root's Git configuration and retry the service:

```bash
sudo git config --global --add safe.directory /etc/nixos
sudo systemctl start nixos-config-sync.service
```

After the updated configuration is activated, the same exception is provided declaratively by `/etc/gitconfig`.

## Manual preflight check

To reproduce the updater checks manually, use:

```bash
(cd /var/tmp && nixos-rebuild build --flake /etc/nixos#nixos)
sudo nixos-rebuild dry-activate --flake /etc/nixos#nixos
```

`build` does not require root privileges. It creates a `result` symlink in the current working directory, so the example runs it from `/var/tmp` instead of `/etc/nixos`. The repository also ignores standard Nix build-result links (`result` and `result-*`) as an additional safeguard.

`dry-activate` does require root privileges: on NixOS 26.05 it invokes `switch-to-configuration` through `systemd-run`, which requires administrative privileges. Running `dry-activate` without `sudo` can fail with an `interactive authentication` / `Access denied` error even when the configuration itself is valid.

To apply the configuration manually after a successful preflight:

```bash
sudo nixos-rebuild switch --flake /etc/nixos#nixos
```

## Check status

```bash
systemctl status nixos-config-sync.timer
systemctl list-timers nixos-config-sync.timer
```

Run an update check immediately:

```bash
sudo systemctl start nixos-config-sync.service
```

Watch its log:

```bash
journalctl -u nixos-config-sync.service -f
```

Show the latest completed run:

```bash
journalctl -u nixos-config-sync.service -n 100 --no-pager
```

## Local changes

The updater intentionally stops when `/etc/nixos` is not clean. This prevents an automatic pull from overwriting work done directly on the server.

Inspect the changes with:

```bash
git -C /etc/nixos status
```

If the only untracked item is a `result` symlink left by a manual `nixos-rebuild build` run from `/etc/nixos`, it is safe to remove:

```bash
rm -f /etc/nixos/result
```

Then rerun `git -C /etc/nixos status`. After the `.gitignore` change in this repository is present locally, normal `result` and `result-*` build links no longer make the checkout dirty.

Commit, stash, or remove any other local changes before starting the updater again.

## Security note

An automatic `nixos-rebuild switch` runs configuration from `master` with root privileges. Treat write access to the GitHub repository and its `master` branch as administrative access to this server. The updater intentionally accepts only the configured repository, the `master` branch, and fast-forward history; it does not automatically resolve branch divergence or rewritten history.

## Stable host Nixpkgs updates

The `Update host Nixpkgs` workflow runs weekly (Wednesday 03:17 UTC) or
manually from Actions on master. It uses the existing `AUTO_UPDATE_TOKEN`
secret and updates only the stable host `nixpkgs` locked input. Independent
Codex, Immich and Herdr pins are preserved. The updater checks the flake
and builds the full NixOS system, including the selected kernel and ZFS
and AmneziaWG modules, before opening or updating a PR. The required
`Validate` PR check must also succeed.

Host package PRs require manual merge; no auto-merge or automatic reboot
is configured. Review changes and kernel/ZFS compatibility before merging.
After the server applies the merged configuration, compare
`readlink -f /run/booted-system/kernel` with
`readlink -f /run/current-system/kernel`. If different, schedule a
controlled reboot and verify ZFS, networking and services afterwards.
CI confirms build compatibility, not runtime behavior. For urgent security
updates, trigger the workflow manually instead of waiting for the schedule.
