{ lib, pkgs, ... }:

let
  ipv4 = [ "94.140.14.15" "94.140.15.16" ];
  ipv6 = [ "2a10:50c0::bad1:ff" "2a10:50c0::bad2:ff" ];
  # Match only local HTTPS. Table 51820 is populated by amnezia.nix.
  rules = action:
    let
      guard = family: addr: "ip ${family} rule ${action} priority 10021 iif lo to ${addr} ipproto tcp dport 443 prohibit";
      route = addr: "ip -4 rule ${action} priority 10020 iif lo to ${addr} ipproto tcp dport 443 table 51820";
    in map (guard "-4") ipv4 ++ map (guard "-6") ipv6 ++ map route ipv4;
in
{
  # Keep the guards installed independently of awg0, including during VPN
  # restarts. AdGuard Home uses static bootstrap addresses for both checkers
  # (internal/home/home.go, safeBrowsingResolvers), independent of upstream_dns.
  systemd.services.adguard-cloud-routing = {
    description = "Route AdGuard cloud checks through the split tunnel";
    wantedBy = [ "multi-user.target" ];
    before = [ "adguardhome.service" ];
    requiredBy = [ "adguardhome.service" ];
    path = [ pkgs.iproute2 ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      RestrictAddressFamilies = [ "AF_NETLINK" "AF_INET" "AF_INET6" ];
    };
    script = lib.concatStringsSep "\n" (rules "add");
    postStop = lib.concatMapStringsSep "\n" (rule: "${rule} 2>/dev/null || true") (lib.reverseList (rules "del"));
  };
}
