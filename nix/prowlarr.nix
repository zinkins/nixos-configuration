{ config, lib, pkgs, ... }:
let
  cfg = config.services.prowlarr;
  reconcile = pkgs.writeShellScript "prowlarr-configure" ''
    exec ${pkgs.python3}/bin/python3 ${./scripts/prowlarr-configure.py} \
      --config ${lib.escapeShellArg (cfg.dataDir + "/config.xml")} \
      --port ${toString cfg.settings.server.port}
  '';
in {
  services.prowlarr = {
    enable = true;
    openFirewall = false;
    # Upstream reads ../package_info only when the assembly directory is
    # named bin. Reuse the stock build and its .NET/SQLite launcher.
    package = pkgs.runCommand "prowlarr-managed-${pkgs.prowlarr.version}" {
      inherit (pkgs.prowlarr) version meta;
    } ''
      mkdir -p "$out/bin" "$out/lib"
      cp -a ${pkgs.prowlarr}/lib/prowlarr "$out/lib/bin"
      substitute ${pkgs.prowlarr}/bin/Prowlarr "$out/bin/Prowlarr" \
        --replace-fail "${pkgs.prowlarr}/lib/prowlarr/Prowlarr" "$out/lib/bin/Prowlarr"
      chmod +x "$out/bin/Prowlarr"
      test -x "$out/lib/bin/Prowlarr"
      printf '%s\n' 'UpdateMethod=External' 'UpdateMethodMessage=Managed by NixOS' > "$out/lib/package_info"
    '';
    settings = {
      server.bindaddress = "*";
      server.allowedHosts = "prowlarr.home,localhost,127.0.0.1,nixos";
      log.analyticsEnabled = false;
      update = {
        mechanism = "external";
        automatically = false;
      };
    };
  };

  # Upstream Enum.TryParse is case-sensitive for the environment override.
  systemd.services.prowlarr.environment.PROWLARR__UPDATE__MECHANISM = lib.mkForce "External";

  # Reconcile only the global proxy via the supported API. A timer makes the
  # configuration converge after first-time setup or an application restart,
  # without coupling host activation or the local UI to VPN availability.
  systemd.services.prowlarr-configure = {
    description = "Reconcile Prowlarr global SOCKS5 configuration";
    after = [ "prowlarr.service" ];
    unitConfig.ConditionPathExists = "!/run/nixos-config-sync/hold-optional";
    serviceConfig = {
      Type = "oneshot";
      ExecCondition = "${pkgs.systemd}/bin/systemctl is-active --quiet prowlarr.service";
      ExecStart = reconcile;
      TimeoutStartSec = "90s";
      UMask = "0077";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
    };
  };
  systemd.timers.prowlarr-configure = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "30s";
      OnUnitInactiveSec = "5min";
      AccuracySec = "15s";
    };
  };
}
