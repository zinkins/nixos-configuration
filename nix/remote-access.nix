{ lib, pkgs, ... }:

let
  state = "/etc/remote-access";
  credentials = [ "relay.conf" "relay_known_hosts" "tunnel_key" ];
in
{
  # The reverse SSH forward reaches this socket from loopback only. Keep the
  # existing LAN policy, but never offer passwords or root through the relay.
  services.openssh.extraConfig = lib.mkAfter ''
    Match Address 127.0.0.1 LocalAddress 127.0.0.1
      AuthenticationMethods publickey
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      PermitRootLogin no
  '';

  systemd.services.remote-access-tunnel = {
    description = "Reverse SSH access through the remote relay";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" "sshd.service" ];
    unitConfig.ConditionPathExists = map (name: "${state}/${name}") credentials;
    serviceConfig = {
      Type = "exec";
      DynamicUser = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      NoNewPrivileges = true;
      LoadCredential = map (name: "${name}:${state}/${name}") credentials;
      Restart = "always";
      RestartSec = "20s";
      ExecStart = lib.concatStringsSep " " [
        "${pkgs.openssh}/bin/ssh -NT -F %d/relay.conf -i %d/tunnel_key"
        "-o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none -o ForwardAgent=no"
        "-o HostKeyAlias=remote-access-relay -o UserKnownHostsFile=%d/relay_known_hosts"
        "-o GlobalKnownHostsFile=/dev/null -o StrictHostKeyChecking=yes -o UpdateHostKeys=no"
        "-o ExitOnForwardFailure=yes -o ConnectTimeout=8 -o ServerAliveInterval=20 -o ServerAliveCountMax=3"
        "-R 127.0.0.1:12222:127.0.0.1:22"
        "-R 127.0.0.1:13000:127.0.0.1:3000"
        "-R 127.0.0.1:19696:127.0.0.1:9696"
        "-R 127.0.0.1:18080:127.0.0.1:8080"
        "remote-access-tunnel@remote-access-relay"
      ];
    };
  };
}
