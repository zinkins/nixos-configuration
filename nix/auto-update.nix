{ config, pkgs, ... }:

let
  repoPath = "/etc/nixos";
  flakeHost = "nixos";
  branchName = "master";
  stateDir = "/var/lib/nixos-config-sync";
  runtimeDir = "/run/nixos-config-sync";
  nixosRebuild = "${config.system.build.nixos-rebuild}/bin/nixos-rebuild";

  updateScript = pkgs.writeShellScript "nixos-config-sync" (builtins.readFile ./scripts/nixos-config-sync.sh);
in
{
  # The updater runs as root, while /etc/nixos may be owned by the admin user.
  # Nix opens local Git flakes through libgit2, so git_cmd's per-command
  # safe.directory setting is not enough for nixos-rebuild.
  programs.git = {
    enable = true;
    config.safe.directory = repoPath;
  };

  systemd.services.nixos-config-sync = {
    description = "Pull, validate and activate NixOS configuration from Git";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    # A successful switch reloads systemd while this service is still running.
    # Do not restart or stop this updater underneath itself.
    restartIfChanged = false;
    unitConfig.X-StopOnRemoval = false;

    environment = config.nix.envVars // {
      HOME = "/root";
    };

    path = with pkgs; [
      coreutils
      gitMinimal
      util-linux
      curl
      dnsutils
      gnugrep
      config.systemd.package
      config.nix.package
      config.programs.ssh.package
    ];

    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "nixos-config-sync";
      RuntimeDirectory = "nixos-config-sync";
      WorkingDirectory = stateDir;
      UMask = "0077";
      ExecStart = "${updateScript} ${repoPath} ${flakeHost} ${branchName} ${stateDir} ${runtimeDir} ${nixosRebuild} /run/current-system";
    };
  };

  systemd.timers.nixos-config-sync = {
    description = "Periodically check Git for NixOS configuration updates";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitInactiveSec = "15min";
      AccuracySec = "1min";
      RandomizedDelaySec = "30s";
      Unit = "nixos-config-sync.service";
    };
  };
}
