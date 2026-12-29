{ config, pkgs, ... }:

let
  repoPath = "/etc/nixos";
  flakeHost = "nixos";
  branchName = "master";
  stateDir = "/var/lib/nixos-config-sync";
  runtimeDir = "/run/nixos-config-sync";
  nixosRebuild = "${config.system.build.nixos-rebuild}/bin/nixos-rebuild";

  telegramFile = "/etc/nixos-telegram.conf";
  emailFile = "/etc/nixos-email.conf";
  alertService = test: {
    description = "Notify Telegram about local NixOS configuration failures";
    # The updater stops the media proxy before switch. Use the existing
    # VPN-only network namespace for both automatic and test deliveries.
    after = [ "ai-vpn-namespace.service" "amneziawg.service" "firewall.service" ];
    unitConfig.ConditionPathExists = [ telegramFile "/run/netns/ai-vpn" ];
    path = [ pkgs.systemd ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3}/bin/python3 ${./scripts/nixos-config-alert.py}${if test then " --test" else " --deliver"}";
      NetworkNamespacePath = "/run/netns/ai-vpn";
      # Unlike ip netns exec, systemd does not substitute the namespace DNS file.
      BindReadOnlyPaths = [ "/etc/netns/ai-vpn/resolv.conf:/etc/resolv.conf" ];
      InaccessiblePaths = [ "-/run/nscd" ];
      LoadCredential = "telegram:${telegramFile}";
      StateDirectory = "nixos-config-alert";
      StateDirectoryMode = "0700";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      TimeoutStartSec = "60s";
    };
  };

  # SMTP deliberately stays on the host network, outside the VPN namespace.
  # A Wants (not Requires) dependency lets the fallback run even if Telegram
  # was skipped or failed due to a missing/unavailable VPN.
  emailService = test: {
    description = "Notify by email when Telegram delivery is unavailable";
    unitConfig.ConditionPathExists = emailFile;
    wants = if test then [ ] else [ "nixos-config-alert.service" ];
    after = if test then [ ] else [ "nixos-config-alert.service" ];
    environment.SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3}/bin/python3 ${./scripts/nixos-config-alert.py}${if test then " --email-test" else " --email"}";
      LoadCredential = "email:${emailFile}";
      StateDirectory = "nixos-config-alert";
      StateDirectoryMode = "0700";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      TimeoutStartSec = "60s";
    };
  };

  updateScript = pkgs.writeShellScript "nixos-config-sync" ''
    repo=${repoPath}
    branch=${branchName}
    flake_host=${flakeHost}
    state_dir=${stateDir}
    runtime_dir=${runtimeDir}
    nixos_rebuild=${nixosRebuild}
    current_system=/run/current-system
    system_profile=/nix/var/nix/profiles/system
    previous_root=/nix/var/nix/gcroots/nixos-config-sync-previous
    build_retry_delay=15
    health_attempts=12
    health_delay=''${NIXOS_SYNC_HEALTH_DELAY:-5}
    ${builtins.readFile ./scripts/nixos-config-sync.sh}
  '';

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
    description = "Safely pull, validate and activate NixOS configuration from Git";
    onFailure = [ "nixos-config-alert-record.service" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    # A successful switch reloads systemd while this service is still running.
    # Do not restart or stop this updater underneath itself.
    restartIfChanged = false;
    unitConfig = {
      X-StopOnRemoval = false;
      ConditionPathExists = "!${stateDir}/blocked";
    };

    environment = config.nix.envVars // {
      HOME = "/root";
    };

    path = with pkgs; [
      coreutils
      gitMinimal
      util-linux
      systemd
      curl
      dnsutils
      config.nix.package
      config.programs.ssh.package
    ];

    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "nixos-config-sync";
      StateDirectoryMode = "0700";
      RuntimeDirectory = "nixos-config-sync";
      RuntimeDirectoryMode = "0700";
      WorkingDirectory = stateDir;
      ExecStart = updateScript;
    };
  };

  # Persist independently of VPN availability (including a missing namespace).
  systemd.services.nixos-config-alert-record = {
    description = "Record local NixOS update incidents for later delivery";
    unitConfig.OnSuccess = [ "nixos-config-alert.service" "nixos-config-alert-email.service" ];
    path = [ pkgs.systemd ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3}/bin/python3 ${./scripts/nixos-config-alert.py}";
      StateDirectory = "nixos-config-alert";
      StateDirectoryMode = "0700";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      RestrictAddressFamilies = [ "AF_UNIX" ];
    };
  };
  systemd.services.nixos-config-alert = alertService false;
  systemd.services.nixos-config-alert-test = alertService true;
  systemd.services.nixos-config-alert-email = emailService false;
  systemd.services.nixos-config-alert-email-test = emailService true;

  # Capture current incidents and retry queued delivery after boot or VPN recovery.
  systemd.timers.nixos-config-alert = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnCalendar = "*:0/5";
      Unit = "nixos-config-alert-record.service";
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
