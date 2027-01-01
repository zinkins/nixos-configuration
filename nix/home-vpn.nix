{ pkgs, ... }:

let
  timewebPublicKey = "RicqeDa+QbDBYXzEaYRIIdIlhzdFH5YbL1a+mecRaxQ=";
  directEndpoint = "45.139.76.234:51822";
  ip = "${pkgs.iproute2}/bin/ip";
  # Only wg-home outer packets carry this mark. AmneziaWG owns table 51820.
  homeVpnMark = "0xca6e";
  amneziaTable = "51820";
  # Decide marked traffic before the generic Amnezia source rule at 10000.
  routePriority = "9990";
  guardPriority = "9991";
  clearHomeVpnPolicy = ''
    ${ip} -4 rule del priority ${routePriority} fwmark ${homeVpnMark} table ${amneziaTable} 2>/dev/null || true
    ${ip} -4 rule del priority ${guardPriority} fwmark ${homeVpnMark} prohibit 2>/dev/null || true
    ${ip} -6 rule del priority ${guardPriority} fwmark ${homeVpnMark} prohibit 2>/dev/null || true
  '';
in
{
  systemd.services.wg-quick-wg-home = {
    after = [ "amneziawg.service" ];
    serviceConfig.EnvironmentFile = "-/etc/wireguard/wg-home-endpoint.env";
  };

  networking.wg-quick.interfaces.wg-home = {
    autostart = true;
    address = [ "10.77.77.2/30" ];
    privateKeyFile = "/etc/wireguard/wg-home.key";
    generatePrivateKeyFile = true;
    # Fit the 1400-byte Express WAN link including WireGuard encapsulation.
    mtu = 1320;

    # Set the transport before setting a peer endpoint or sending keepalives.
    postUp = ''
      set -eu
      wg_options=()
      case "''${WG_HOME_TRANSPORT:-udp}" in
        udp)
          endpoint="''${WG_HOME_ENDPOINT:-${directEndpoint}}"
          ;;
        amnezia)
          endpoint="''${WG_HOME_ENDPOINT:-}"
          if [[ ! "$endpoint" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]{1,5}$ ]]; then
            echo 'wg-home: Amnezia transport requires an IPv4 endpoint with a port' >&2
            exit 1
          fi
          clear_policy() {
            ${clearHomeVpnPolicy}
          }
          clear_policy
          trap clear_policy EXIT
          ${ip} -4 rule add priority ${guardPriority} fwmark ${homeVpnMark} prohibit
          ${ip} -6 rule add priority ${guardPriority} fwmark ${homeVpnMark} prohibit
          ${ip} -4 rule add priority ${routePriority} fwmark ${homeVpnMark} \
            to "''${endpoint%:*}/32" table ${amneziaTable}
          ${ip} link set wg-home mtu 1240
          wg_options=(fwmark ${homeVpnMark})
          ;;
        *) echo 'wg-home: unsupported transport' >&2; exit 1 ;;
      esac
      ${pkgs.wireguard-tools}/bin/wg set wg-home "''${wg_options[@]}" \
        peer ${timewebPublicKey} endpoint "$endpoint"
      trap - EXIT
    '';
    postDown = clearHomeVpnPolicy;

    peers = [
      {
        publicKey = timewebPublicKey;
        allowedIPs = [
          "10.77.77.1/32"
          "172.29.172.2/32"
        ];
        persistentKeepalive = 25;
      }
    ];
  };

  systemd.tmpfiles.rules = [ "d /etc/wireguard 0700 root root -" ];
}
