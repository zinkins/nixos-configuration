# Real Git, Nix, systemd and generation activation, with a populated Immich DB.
{ pkgs, production, inputs, registration ? null }:
let
  # The repository's last 3.3.6 pin, before PR's 3.4.1 upgrade.
  # Test-only fixed input; never changes the production flake.lock.
  previousImmichSource = builtins.fetchTree {
    type = "github";
    owner = "NixOS";
    repo = "nixpkgs";
    rev = "f9a75f41be3a74eab55d3a7679d34ad6cc0da977";
    narHash = "sha256-Wojg9lIH/hDH91iDVH2/EPw8oDSpxjxhXONbU1yf4Zg=";
  };
  previousImmich = (import previousImmichSource.outPath {
    system = pkgs.stdenv.hostPlatform.system;
  }).immich;
  currentImmich = inputs.immich-nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system}.immich;
  apiModule = pkgs.writeTextDir "immich_api.py" (builtins.readFile ./immich-api.py);
  generationDerivations = cfg:
    [ cfg.system.build.toplevel cfg.system.build.nixos-rebuild ]
    ++ pkgs.lib.mapAttrsToList (_: spec: spec.configuration.system.build.toplevel)
         cfg.specialisation;
  optionalUnits = [
    "media-vpn-proxy" "podman-byparr" "prowlarr-configure"
    "homepage-redsocks" "immich-family-archive"
  ];
  healthFixtures = [
    "NetworkManager" "adguardhome" "caddy" "amneziawg"
    "ai-vpn-namespace" "wg-quick-wg-home"
  ];
in
assert previousImmich.version == "3.3.6";
assert pkgs.lib.versionAtLeast currentImmich.version "3.4.2";
pkgs.testers.runNixOSTest ({ config, ... }: {
  imports = [ (import ./common.nix { inherit production; }) ];
  name = "nixos-generation-upgrade-recovery";
  globalTimeout = pkgs.lib.mkForce 1800;
  passthru.upgradeDerivations = map
    (drv: builtins.unsafeDiscardStringContext drv.drvPath)
    (generationDerivations config.nodesCompat.machine);

  nodes.machine = { config, lib, pkgs, ... }:
    let
      readyUnit = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.coreutils}/bin/true";
        };
      };
      generation = label: {
        services.immich.package = lib.mkForce currentImmich;
        environment.etc."upgrade-fixture-generation".text = lib.mkForce label;
      };
    in {
      _module.args.inputs = inputs;
      imports = [ ../nix/auto-update.nix ../nix/immich.nix ];
      system.switch.enable = true;
      # The test framework forces the suffix "test" (e.g. 26.11test).
      # Use a dot-delimited test suffix like a real release generation so
      # the production updater's strict release guard is exercised unchanged.
      system.nixos.versionSuffix = lib.mkOverride 40 ".test";
      nix.enable = true;
      nix.settings = {
        experimental-features = [ "nix-command" "flakes" ];
        substituters = lib.mkForce [];
        connect-timeout = 2;
      };
      virtualisation.writableStore = true;
      # The base system already includes its specialisations. Register only
      # realized outputs via the VM framework; exportReferencesGraph expands
      # .drv paths to all build-time outputs, even ones that were never built.
      virtualisation.additionalPaths = [ config.system.build.nixos-rebuild ];

      services.immich.package = lib.mkOverride 90 previousImmich;
      services.immich.machine-learning.enable = lib.mkForce false;
      services.immich.environment.IMMICH_MACHINE_LEARNING_ENABLED = "false";
      environment.etc."upgrade-fixture-generation".text = "old";

      # Persist data on the VM disk through every switch. ZFS and Restic
      # already have separate tests, so a private bind mount is sufficient
      # to exercise the production Immich storage preflight.
      systemd.tmpfiles.rules = [
        "d /var/lib/upgrade-media 0755 root root -"
        "d /var/lib/upgrade-media/nas 0755 root root -"
        "d /myraid1 0755 root root -"
      ];
      systemd.mounts = [{
        what = "/var/lib/upgrade-media";
        where = "/myraid1";
        type = "none";
        options = "bind";
        # Avoid local-fs ordering cycle: this test mount is prepared by tmpfiles.
        unitConfig.DefaultDependencies = false;
        after = [ "systemd-tmpfiles-setup.service" ];
        requires = [ "systemd-tmpfiles-setup.service" ];
        wantedBy = [ "multi-user.target" ];
      }];

      # Real sshd provides the isolated Git origin, with runtime-only keys.
      # The canonical GitHub SSH URL stays unchanged for the updater's
      # origin guard; only this VM's SSH configuration maps it to localhost.
      services.openssh = {
        enable = true;
        authorizedKeysInHomedir = true;
        settings.PasswordAuthentication = false;
      };
      users.users.git = {
        isNormalUser = true;
        home = "/var/lib/upgrade-git";
        createHome = true;
        shell = pkgs.bashInteractive;
      };
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          port = 53;
          listen-address = "127.0.0.1";
          bind-interfaces = true;
          no-resolv = true;
          address = [ "/nixos.home/192.0.2.1" ];
        };
      };

      # Deliberately substitute unrelated services, not PostgreSQL, Redis,
      # Immich, sshd, DNS, Nix, Git or the updater. The media/web/backup
      # tests already cover those real services independently.
      systemd.services =
        (lib.genAttrs healthFixtures (_: readyUnit))
        // (lib.genAttrs optionalUnits (_: readyUnit // {
          unitConfig.ConditionPathExists = "!/run/nixos-config-sync/hold-optional";
        }))
        // {
          restic-backups-immich-mailru = {
            unitConfig.ConditionPathExists = "!/run/nixos-config-sync/hold-optional";
            serviceConfig = {
              Type = "simple";
              ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
            };
          };
        };
      systemd.timers.nixos-config-sync.wantedBy = lib.mkForce [];
      environment.systemPackages = [
        config.services.postgresql.package pkgs.curl pkgs.jq pkgs.python3
        pkgs.imagemagick pkgs.git pkgs.openssh pkgs.util-linux
      ];

      specialisation = {
        good.configuration = generation "good";
        broken.configuration = lib.recursiveUpdate (generation "broken") {
          systemd.services.upgrade-fixture-failure = {
            wantedBy = [ "multi-user.target" ];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${pkgs.coreutils}/bin/false";
            };
          };
        };
        # Only the updater starting from repaired sees the permanently
        # unhealthy fixture. Exercise all twelve retries with shorter pauses.
        repaired.configuration = (generation "repaired") // {
          systemd.services.nixos-config-sync.environment.NIXOS_SYNC_HEALTH_DELAY = "1";
        };
        unhealthy.configuration = lib.recursiveUpdate (generation "unhealthy") {
          systemd.services.ai-vpn-namespace.serviceConfig.RemainAfterExit = lib.mkForce false;
        };
      };
    };

  testScript = { nodes, ... }:
    let
      cfg = nodes.machine;
      ref = drv: {
        out = builtins.unsafeDiscardStringContext drv.outPath;
        # Include the exact .drv reference closure in the host sandbox, without
        # demanding that all of its build-time outputs be realized.
        drv = builtins.unsafeDiscardOutputDependency drv.drvPath;
        release = cfg.system.nixos.release;
      };
      registrationFile = if registration == null then
        throw "Run tests/run-upgrade.sh to prepare the derivation registration"
      else registration;
      manifest = pkgs.writeText "upgrade-closures.json" (builtins.toJSON (
        { old = ref cfg.system.build.toplevel; rebuild = ref cfg.system.build.nixos-rebuild; }
        // pkgs.lib.mapAttrs (_: spec: ref spec.configuration.system.build.toplevel) cfg.specialisation
      ));
    in ''
      import json
      import shlex

      machine.start()
      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit("register-nix-paths.service")
      machine.wait_for_unit("sshd.service")
      machine.wait_for_unit("postgresql.service")
      machine.wait_for_unit("redis-immich.service")
      machine.wait_for_unit("myraid1.mount")
      ping = "curl -fsS --max-time 10 http://127.0.0.1:2283/api/server/ping | jq -e '.res == \"pong\"'"
      version = "curl -fsS http://127.0.0.1:2283/api/server/version"
      manifest_file = "/var/lib/upgrade-fixture/closures.json"
      machine.succeed("mkdir -p /var/lib/upgrade-fixture /var/lib/immich-vm")
      machine.copy_from_host("${manifest}", manifest_file)
      closures = json.loads(machine.succeed("cat " + manifest_file))
      registration_file = "/var/lib/upgrade-fixture/derivation-registration"
      machine.copy_from_host("${registrationFile}", registration_file)
      machine.succeed("test -s " + registration_file + "; nix-store --load-db < " + registration_file)
      machine.succeed("nix-store --check-validity " + shlex.join(
          [item["drv"] for item in closures.values()] + [item["out"] for item in closures.values()]
      ))
      machine.wait_until_succeeds(ping, timeout=300)
      state = "/var/lib/nixos-config-sync/"
      profile = "/nix/var/nix/profiles/system"
      updater = "nixos-config-sync.service"
      publisher = "${pkgs.python3}/bin/python3 ${./upgrade-publish.py}"
      api = "PYTHONPATH=${apiModule} ${pkgs.python3}/bin/python3 ${./upgrade-api.py}"
      psql = "runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -At -d immich -c "
      backup = "restic-backups-immich-mailru.service"
      previous = "/nix/var/nix/gcroots/nixos-config-sync-previous"

      def query(sql):
          return machine.succeed(psql + shlex.quote(sql)).strip()

      def git_head():
          return machine.succeed("git -C /etc/nixos rev-parse HEAD").strip()

      def publish(variant, label, release=None):
          args = [variant, label] + ([release] if release else [])
          return machine.succeed(publisher + " " + shlex.join(args)).strip().splitlines()[-1]

      def deployed(variant):
          path = closures[variant]["out"]
          assert machine.succeed("readlink -f /run/current-system").strip() == path
          assert machine.succeed("readlink -f " + profile).strip() == path
          assert machine.succeed("cat /etc/upgrade-fixture-generation").strip() == variant

      def run_update(success=True):
          command = "systemctl reset-failed " + updater + " 2>/dev/null || true; systemctl start " + updater
          if success:
              machine.succeed(command, timeout=480)
          else:
              machine.fail(command, timeout=480)

      def assert_latch(phase, good_rev, candidate_rev, prior, candidate):
          values = dict(line.split("=", 1) for line in machine.succeed("cat " + state + "blocked").splitlines())
          assert values == {
              "phase": phase, "previous_revision": good_rev, "candidate_revision": candidate_rev,
              "previous_system": closures[prior]["out"], "candidate_system": closures[candidate]["out"],
          }, values
          assert git_head() == candidate_rev
          assert machine.succeed("readlink -f " + previous).strip() == closures[prior]["out"]
          assert machine.succeed("cat " + state + "last-successful-revision").strip() == good_rev
          machine.succeed("test -x " + closures[prior]["out"] + "/bin/switch-to-configuration")
          machine.succeed("test -x " + closures[candidate]["out"] + "/bin/switch-to-configuration")

      def clear_after_manual_recovery(variant, revision):
          # Only same-Immich-version rollback is performed in this test.
          # Never automatically restore a SQL dump or downgrade the schema.
          machine.succeed("nixos-rebuild switch --rollback --no-reexec", timeout=240)
          deployed(variant)
          machine.wait_until_succeeds(ping, timeout=300)
          machine.succeed(api + " check")
          machine.succeed("git -C /etc/nixos reset --keep " + revision)
          assert git_head() == revision
          machine.succeed("rm " + state + "blocked")
          machine.succeed("systemctl reset-failed " + updater + " 2>/dev/null || true")

      with subtest("Seed old Immich and initialize actual Git origin and system profile"):
          machine.succeed(version + " | jq -e '.major == 3 and .minor == 3 and .patch == 6'")
          assert query("SELECT to_regclass('public.passkey') IS NULL") == "t"
          machine.succeed("magick -size 320x240 gradient:red-blue /var/lib/immich-vm/managed.jpg; magick -size 320x240 gradient:green-yellow /var/lib/immich-vm/after.jpg")
          machine.succeed(api + " seed", timeout=300)
          assert query("SELECT count(*) FROM asset") == "1"
          machine.succeed("nix-env -p " + profile + " --set " + closures["old"]["out"])
          deployed("old")
          assert machine.succeed("nixos-version").strip().startswith(closures["old"]["release"] + ".")
          machine.succeed('install -d -m 0700 /root/.ssh; ssh-keygen -q -t ed25519 -N "" -f /root/.ssh/upgrade-key')
          machine.succeed("install -d -m 0700 -o git -g users /var/lib/upgrade-git/.ssh; install -m 0600 -o git -g users /root/.ssh/upgrade-key.pub /var/lib/upgrade-git/.ssh/authorized_keys")
          machine.succeed("ssh-keyscan -t ed25519 127.0.0.1 > /root/.ssh/known_hosts")
          machine.succeed("printf 'Host github.com\\n  HostName 127.0.0.1\\n  HostKeyAlias 127.0.0.1\\n  IdentityFile /root/.ssh/upgrade-key\\n  IdentitiesOnly yes\\n  StrictHostKeyChecking yes\\n  BatchMode yes\\n' > /root/.ssh/config; chmod 0600 /root/.ssh/config")
          machine.succeed("runuser -u git -- mkdir -p /var/lib/upgrade-git/zinkins; runuser -u git -- git init --bare --initial-branch=master /var/lib/upgrade-git/zinkins/nixos-configuration.git")
          old_rev = machine.succeed(publisher + " init").strip().splitlines()[-1]
          machine.succeed("git clone --branch master git@github.com:zinkins/nixos-configuration.git /etc/nixos")
          assert git_head() == old_rev
          # Actual Nix commands resolve prebuilt real derivations in the VM.
          attr = "/etc/nixos#nixosConfigurations.nixos.config.system.build.toplevel"
          assert machine.succeed("nix eval --raw --no-update-lock-file " + attr + ".outPath").strip() == closures["old"]["out"]
          assert machine.succeed("nix build --no-update-lock-file --no-link --print-out-paths " + attr).strip() == closures["old"]["out"]
          run_update()
          deployed("old")

      with subtest("Release transition is rejected before activation, same candidate is suppressed"):
          release_rev = publish("old", "unsupported-release", "27.05")
          run_update(False)
          deployed("old")
          assert git_head() == old_rev
          assert machine.succeed("cat " + state + "failed-revision").strip() == release_rev
          machine.succeed("test ! -e " + state + "blocked")
          run_update()
          deployed("old")

      with subtest("Active backup defers deployment without stopping the backup"):
          good_rev = publish("good", "upgrade-immich")
          machine.succeed("systemctl start " + backup)
          backup_pid = machine.succeed("systemctl show -p MainPID --value " + backup).strip()
          assert int(backup_pid) > 0
          run_update()
          deployed("old")
          assert git_head() == old_rev
          assert machine.succeed("systemctl show -p MainPID --value " + backup).strip() == backup_pid
          machine.succeed("systemctl is-active --quiet " + backup + "; test ! -e " + state + "blocked")
          machine.succeed("systemctl stop " + backup)

      with subtest("Actual production updater switches to the candidate and migrates populated Immich"):
          run_update()
          deployed("good")
          assert git_head() == good_rev
          assert machine.succeed("cat " + state + "last-successful-revision").strip() == good_rev
          assert machine.succeed("readlink -f " + previous).strip() == closures["old"]["out"]
          machine.succeed("test ! -e " + state + "blocked; test ! -e " + state + "failed-revision")
          machine.wait_until_succeeds(ping, timeout=300)
          machine.succeed(version + " | jq -e '.major > 3 or (.major == 3 and (.minor > 4 or (.minor == 4 and .patch >= 2)))'")
          # These are genuine migrations added after 3.3.6.
          assert query("SELECT to_regclass('public.passkey') IS NOT NULL") == "t"
          assert query("SELECT to_regclass('public.\"asset_ownerId_updateId_idx\"') IS NOT NULL") == "t"
          assert query("SELECT count(*) FROM asset") == "1"
          assert query("SELECT count(*) FROM album") == "1"
          assert query("SELECT count(*) FROM pg_available_extensions WHERE name IN ('vector','vchord') AND installed_version = default_version") == "2"
          machine.succeed(api + " check")
          machine.succeed(api + " add", timeout=240)
          assert query("SELECT count(*) FROM asset") == "2"
          machine.wait_for_unit("media-vpn-proxy.service")
          run_update()
          deployed("good")

      with subtest("Failed activation latches, never automatically reverses migrated state"):
          bad_rev = publish("broken", "failed-unit")
          run_update(False)
          assert_latch("activation-failed", good_rev, bad_rev, "good", "broken")
          assert machine.succeed("readlink -f " + profile).strip() == closures["broken"]["out"]
          machine.succeed("systemctl is-failed --quiet upgrade-fixture-failure.service")
          repaired_rev = publish("repaired", "corrected-candidate")
          run_update()
          assert_latch("activation-failed", good_rev, bad_rev, "good", "broken")
          # Manual rollback is restricted to the known compatible package.
          machine.succeed("systemctl reset-failed upgrade-fixture-failure.service")
          clear_after_manual_recovery("good", good_rev)
          run_update()
          deployed("repaired")
          assert git_head() == repaired_rev
          machine.succeed(api + " check")
          assert query("SELECT count(*) FROM asset") == "2"

      with subtest("Successful switch but failed health check blocks further updates"):
          health_rev = publish("unhealthy", "missing-critical-health")
          run_update(False)
          deployed("unhealthy")
          assert_latch("health-failed", repaired_rev, health_rev, "repaired", "unhealthy")
          machine.fail("systemctl is-active --quiet ai-vpn-namespace.service")
          run_update()
          assert_latch("health-failed", repaired_rev, health_rev, "repaired", "unhealthy")
          clear_after_manual_recovery("repaired", repaired_rev)
          machine.succeed("systemctl is-active --quiet ai-vpn-namespace.service")
          assert query("SELECT count(*) FROM asset") == "2"
          assert query("SELECT to_regclass('public.passkey') IS NOT NULL") == "t"
          machine.succeed(api + " check")
    '';
})
