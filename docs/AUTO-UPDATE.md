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

For each run the updater locks itself, validates the clean master checkout and
origin, fetches a fixed candidate commit, and rejects non-fast-forward history.
It verifies the checkout, current system and system profile agree before
deployment. A durable recovery latch is written before changing the checkout.

- A change of NixOS release is **never hot-activated automatically**. It requires
  a scheduled, backup-verified, boot-based migration (see below).
- A full closure build is retried once on failure, then dry activation must pass.
  Only before activation may Git be restored, and only if it is still clean.
  A failed candidate is remembered; the timer will not repeat that exact
  candidate every 15 minutes. A different commit may be tried.
- Before activation, the previous closure is pinned as a GC root and the
  activation phase is recorded persistently. After activation begins, the
  updater **never automatically reverses the system or resets Git**.
- A successful switch must pass bounded local health checks: critical service
  states, ZFS mount, local DNS and Immich API. The media SOCKS proxy, Byparr,
  weather redirector, cloud archive and remote backup are optional. These
  checks do not
  establish remote reachability, VPN handshake freshness or backup restorability.
- An activation error, health failure, or interruption leaves a persistent
  block. The systemd condition skips further timer-triggered runs, and the script
  also checks the latch defensively. The updater does not proceed even if
  master moves or the host reboots.
  Any nonzero switch result is treated conservatively, not ignored.
- Before switching, the updater briefly stops the optional media/cloud chain
  and inhibits its starts through declarative unit conditions. This also clears
  previous optional failures which NixOS would otherwise report at activation.
  After local health checks pass, it queues optional services independently.
  The VPN dependency and fail-closed routing are preserved. An in-progress
  Restic backup postpones deployment instead of being interrupted; a scheduled
  backup falling within the short activation window can be skipped. After
  an activation failure, optional services may require a manual start.

State is stored in `/var/lib/nixos-config-sync` (root-only):
`blocked` records phase, previous/candidate revisions and system paths;
`failed-revision` suppresses a failed preflight candidate;
`last-successful-revision` is written only after verified activation;
`candidate` and the GC root
`/nix/var/nix/gcroots/nixos-config-sync-previous` preserve build outputs.
These are not application data backups.

The root service uses the declarative Git safe.directory setting for
`/etc/nixos`. The journal contains the stage and reason for each failure.

### Telegram and backup email alerts on the server

The local updater triggers `nixos-config-alert-record.service` on failure.
Its independent timer also checks one minute after boot and every five minutes.
Incidents are recorded locally in `/var/lib/nixos-config-alert/queue.json`
even if the VPN namespace is missing. A healthy check resets the current
incident but does not discard unsent alerts. Identical pending incidents are
coalesced; distinct pending failures are combined in one message when possible.
The sender removes them only after Telegram confirms success. Repeated checks
of the same persistent incident do not send duplicates. Manual release holds
do not create new alerts.
Messages include only predefined reasons, a validated short revision when
available and a journal command. No repository secrets or GitHub Actions
configuration are involved.

Start the bot in the destination chat. On the host, create the credential
file outside the repository. For initial setup only:

```bash
sudo touch /etc/nixos-telegram.conf
sudo chown root:root /etc/nixos-telegram.conf
sudo chmod 600 /etc/nixos-telegram.conf
sudoedit /etc/nixos-telegram.conf
```

Enter exactly two lines, the bot token and then the numeric chat ID, without
quotes or variable names. The file is read via systemd LoadCredential at
each start. Removing it disables delivery. After the new generation is active,
test without running a deployment:

```bash
sudo systemctl start nixos-config-alert-test.service
systemctl list-timers nixos-config-alert.timer
sudo journalctl -u nixos-config-alert-record -u nixos-config-alert-test -u nixos-config-alert -n 20 --no-pager
```

Confirm receipt in Telegram. Both Telegram services use the [VPN namespace](AI-VPN.md)
and its DNS configuration for HTTPS to `api.telegram.org`. They do not use
the media proxy, which can be stopped during activation. If the namespace
is missing, systemd skips the job. A successful start command alone does
not prove delivery. Check `systemctl status ai-vpn-namespace amneziawg`
and the alert journal if no message arrives. There is no direct fallback.
The timer retries queued incidents when the VPN recovers, even if the updater
is healthy by then. If the connection drops after Telegram accepts a message
but before the sender receives confirmation, a retry can duplicate that
message (Telegram does not provide an idempotency key). After correcting a
failed test, rerun it to clear the failed unit.

#### Backup email without VPN

Optionally configure an authenticated SMTP relay in a root-only file on
the server. The fallback runs on the normal host network after the Telegram
attempt, including when that unit is skipped because the VPN namespace is
missing. It sends a copy of pending incidents once, then remembers the SMTP
acknowledgment across restarts. When the VPN returns, Telegram still delivers
its queued copy; subsequent retry checks do not repeatedly email the same
pending incident. Both channels require a working route to their respective
services. A powered-off server or loss of all network access needs an external
monitor.

For initial setup (do not put addresses or credentials in Git):

```bash
sudo touch /etc/nixos-email.conf
sudo chown root:root /etc/nixos-email.conf
sudo chmod 600 /etc/nixos-email.conf
sudoedit /etc/nixos-email.conf
```

The file contains JSON, for example with an SMTP account used as sender
and your chosen destination:

```json
{
  "host": "smtp.example.net",
  "port": 465,
  "security": "ssl",
  "username": "sender@example.net",
  "password": "SMTP_APP_PASSWORD",
  "from": "sender@example.net",
  "to": "recipient@example.net"
}
```

Use the relay's actual SMTP settings; `security` must be `ssl` (implicit TLS)
or `starttls` (typically port 587). SMTP authentication always uses TLS with
certificate verification. For Gmail, an app password may be needed. The
recipient address alone does not provide permission to use a mail relay.
Removing this credential file disables SMTP fallback. After activation,
test direct delivery without a production failure:

```bash
sudo systemctl start nixos-config-alert-email-test.service
sudo journalctl -u nixos-config-alert-email-test -u nixos-config-alert-email -n 20 --no-pager
```

Confirm actual receipt in the destination mailbox. SMTP accepting a message
does not guarantee inbox delivery. As with Telegram, a lost confirmation
after acceptance can lead to a duplicate on retry.

### Recover from a blocked deployment

Stop the timer and inspect the state before taking further action:

```bash
sudo systemctl stop nixos-config-sync.timer
sudo cat /var/lib/nixos-config-sync/blocked
sudo journalctl -u nixos-config-sync.service -n 150 --no-pager
systemctl --failed
readlink -f /run/current-system
readlink -f /nix/var/nix/profiles/system
sudo git -C /etc/nixos log -1 --oneline
```

A system rollback is not an application-data rollback. Prefer repairing the
candidate forward if persistent formats changed; otherwise restore compatible
data from verified backups before any downgrade. Do not delete the block
until the running system, system profile, boot default, Git revision and
critical services are reconciled. Preserve the journal and block record for
diagnosis. After manual recovery, record the accepted revision if needed,
then explicitly remove the block and any failed-revision marker you intend
to retry, reset the service failure and start the timer. A block persists
across reboots; a stopped timer alone does not.

### Controlled release transition (manual maintenance only)

Before merging a release PR, stop the timer, ensure the updater is idle, take
verified database/configuration/media backups, check ZFS, and preserve the
current system generation. Keep deployment blocked across the maintenance reboot using a persistent
`blocked` record (not just systemctl stop). For example, after stopping the
timer and confirming the service is idle, create it with root-only permissions:

```bash
sudo install -d -m 0700 /var/lib/nixos-config-sync
sudo bash -c 'set -C; umask 077; printf "phase=manual-release-maintenance\n" > /var/lib/nixos-config-sync/blocked'
```

Do not overwrite a pre-existing recovery block. Record the old/new revisions
and systems separately, and inspect them before clearing the block. With the merged commit checked out, build
the candidate and run dry-activate. Stage the new generation using
`sudo nixos-rebuild boot --flake /etc/nixos#nixos` rather than a live switch.
Verify the boot entry and arrange an independent recovery/access path before
rebooting. Never assume an SSH-only reboot is risk-free. Do not upgrade ZFS
pool features as part of this migration.

After boot, verify local services, actual VPN traffic, DNS, storage, database
extensions and collation; reconcile the boot default and checkout. Keep the
block until these checks pass. No automatic reboot or downgrade is performed.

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
   minutes). Preflight failures restore only Git; activation/health failures leave a persistent deployment block.

When a PR changes `nix/codex-package.nix`, the system build required by **Validate** also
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

To reverse an automatically merged update, first verify that the older packages can read the current persistent data. Use a revert PR only after that check; a blocked deployment requires manual reconciliation before resuming the timer. CI does not establish runtime compatibility.

## First activation

Because the updater itself is part of the NixOS configuration, install this revision once manually:

```bash
sudo git config --global --add safe.directory /etc/nixos
sudo git -c safe.directory=/etc/nixos -C /etc/nixos pull --ff-only origin master
sudo nixos-rebuild switch --flake /etc/nixos#nixos
```

For an existing host with an older updater, stop its timer and ensure it is idle before installing this safety change manually; do not let the old updater deploy its replacement. Check local service health and the running/expected system paths before resuming automatic deployment. For the first manual switch, after building and checking that no Restic backup is in progress, create `/run/nixos-config-sync/hold-optional`, stop the optional units and clear any failed states, then switch. Remove the hold file afterwards (including on failure) and start the optional services separately. Never leave a running backup interrupted.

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
